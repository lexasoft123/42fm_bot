require 'rss'
require 'yaml'
require 'fileutils'
require 'unicode_utils'

require './lib/message_sender'
require_relative 'telegram_reply_receipts'
require_relative 'telegram_reply_controls'
require_relative 'telegram_group_mentions'
require_relative 'telegram_quiet_hours'
require_relative 'image_job_status'
require './lib/telegram_file'
require './lib/reply_master'
require './lib/gogolmogol'
require './lib/weather'
require './lib/dice'
require './lib/horoscope'
require './lib/gpt_master'
require './lib/embedding_service'
require './lib/knowledge_base'
require './lib/pending_audio_request'
require './lib/agent/tool_registry'
require './lib/agent/runner'
Dir['./lib/agent/tools/*.rb'].each { |f| require f }
require './lib/suno_client'
require './lib/image_gen'
require './lib/polly'
require './lib/tts_service'
require './lib/rate_limiter'
require './lib/command_context'
require './lib/command_result'
require './lib/commands/base'
require './lib/commands/gpt_helpers'
require './lib/commands/tts_voice'
require './lib/commands/bober_voice'
require './lib/commands/order_block'
require './lib/commands/order_request'
require './lib/commands/radio_search'
require './lib/commands/radio_track'
require './lib/commands/stats'
require './lib/commands/radio_queue'
require './lib/commands/weather'
require './lib/commands/listeners'
require './lib/commands/remove_track'
require './lib/commands/remaining'
require './lib/commands/history'
require './lib/commands/radio_top'
require './lib/commands/meta'
require './lib/commands/help'
require './lib/commands/task_queue'
require './lib/commands/task_cancel'
require './lib/commands/cost_report'
require './lib/commands/gpt_chat'
require './lib/commands/news'
require './lib/commands/rules'
require './lib/commands/quote'
require './lib/commands/wrapped'
require './lib/commands/dice'
require './lib/commands/phrase_top'
require './lib/commands/knowledge_add'
require './lib/commands/knowledge_list'
require './lib/commands/knowledge_delete'
require './lib/commands/knowledge_review'
require './lib/commands/knowledge_restore'
require './lib/commands/admin_menu_open'
require './lib/commands/fallback_reply'
require './lib/commands/registry'

class MessageResponder
  attr_reader :message, :bot, :user, :reply_master, :radio

  # Anchor for the "skip stale message" check below. Set once at class load
  # so each new responder compares against the process-startup time, not a
  # rolling now()-30s window.
  PROCESS_START          = Time.now
  STALE_GUARD_WINDOW_SEC = 60   # filter only fires during this initial window
  STALE_THRESHOLD_SEC    = 30   # drop messages older than this when filtering

  def initialize(options)
    @bot = options[:bot]
    @message = options[:message]
    @chat_id = @message.chat.id
    @user = find_or_build_user
    update_user_data
    @reply_master = ReplyMaster.new
    @radio = options[:radio]
    @async_ai = options[:async_ai]
  end

  def respond
    pending = TelegramReplyReceipts.pending?(@chat_id, message.message_id)
    return if pending && !message.edit_date

    @bot_mention = TelegramGroupMentions.prompt(message, bot&.api)
    already_saved = previously_saved?
    save_message unless already_saved

    return if message.edit_date && (!@dispatch_mention_edit || pending)
    return if stale_after_restart?
    return if TelegramReplyProgress.delivering?(@chat_id, message.message_id)
    return if (already_saved || message.edit_date) && already_answered?
    return if acknowledge_replayed_media
    ctx = CommandContext.new(
      bot: @bot, message: message, user: @user, chat_id: @chat_id, radio: @radio,
      reply_master: @reply_master, bot_mention: @bot_mention, agent_engine: Agent.engine_for(@chat_id)
    )
    direct = !ctx.harness? || ctx.direct_request?
    if direct && !message.edit_date
      return if maybe_handle_admin_input
      process_voice_message if message.voice && !super_admin_awaiting_input?
    end

    text = message.text || message.caption
    if text.nil? && TelegramVisualAttachment.present?(message) && Commands::GptChat.addressed?(message)
      text = TelegramVisualAttachment::DEFAULT_PROMPT
    end
    return direct && run_pending_audio_followup(ctx) unless text

    ctx.cmd = UnicodeUtils.downcase(text)
    deliver_response(dispatch(ctx))
  rescue => e
    report_response_error(e)
  end

  private

  def deliver_response(result, ordered: false)
    return unless result

    progress = result.meta[:reply_progress]
    status = TelegramJobStatus.for_request(@chat_id, message.message_id)
    if progress.try(:job_status_handed_off) || status&.handoff(@bot.api, thread_id: TelegramReplyControls.topic(message))
      return if result.payload.to_s.strip.empty? || result.type == :none

      result = CommandResult.new(type: result.type, payload: result.payload, meta: result.meta.except(:reply_progress))
    end

    if @matched_command == Commands::GptChat && result&.type == :text
      jobs = BackgroundTask.agent_media_for_message(@chat_id, message.message_id)
                            .where(task_type: 'image_generate').where.not(telegram_status_message_id: nil)
      managed = publish_image_statuses(jobs)
      if managed.one? && result.payload == ImageJobStatus.queue_confirmation(managed.first.id)
        result.meta[:reply_progress]&.live_reply&.abandon
        return
      end
    end
    LOGGER.debug "[chat=#{@chat_id}] #{self.class.name}#respond: delivering #{result&.type}"
    ordered ? deliver(result, ordered: true) : deliver(result)
  end

  def report_response_error(e)
    notify = error_notice_wanted?
    LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#respond: #{e.class}: #{e.message} notice=#{notify ? 'sent' : 'suppressed'}\n\t#{e.backtrace&.first(5)&.join("\n\t")}"
    Agent::ErrorReporter.report(
      chat_id: @chat_id, source: 'message_responder.respond', error: e
    ) if defined?(Agent::ErrorReporter)
    return unless notify
    begin
      MessageSender.new(bot: @bot, chat: message.chat, text: "Мозги перегрелись, попробуй позже 🤖").send
    rescue => notify_err
      LOGGER.warn "[chat=#{@chat_id}] #{self.class.name}#respond: failed to send error notification: #{notify_err.class}: #{notify_err.message}"
    end
  end

  # The error notice is for someone who asked the bot for something. A crash
  # while handling ordinary chatter (FallbackReply, or a save failing before
  # dispatch) used to post "Мозги перегрелись" into the group in reply to
  # nobody — 27 times in three weeks of prod. Deliberate commands (`!трек`,
  # `/admin`, `жзяцля правила`, …) still get it.
  def error_notice_wanted?
    return @matched_command != Commands::FallbackReply if @matched_command
    !!@bot_mention || Commands::GptChat.addressed?(message)
  rescue => e
    LOGGER.warn "[chat=#{@chat_id}] #{self.class.name}#error_notice_wanted?: #{e.class}: #{e.message}"
    false
  end

  # Replay guard. ListenSupervisor keeps the getUpdates offset across in-process
  # crash-retries, but a process restart (deploy, OOM, container restart)
  # loses it and Telegram re-delivers the last unacknowledged batch. A
  # re-delivered message already has its user row: don't store it twice.
  # Checked before save_message, which would otherwise find the row it just
  # inserted. Edits legitimately reuse the message_id.
  def previously_saved?
    return false if message.edit_date || message.message_id.nil?
    Message.where(chat_id: @chat_id, message_id: message.message_id, role: 'user').exists?
  rescue ActiveRecord::StatementInvalid => e
    raise unless db_locked?(e)
    LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#previously_saved? db_locked, treating as new: #{e.message}"
    false
  end

  # A re-delivered message with an existing bot reply is skipped.
  # A turn killed mid-flight by the restart has its user row but no reply —
  # it can be dispatched again (stale_after_restart? still drops old ones).
  # A committed paid media task has its own recovery path.
  # Replies without reply_to_message_id (plain command output) can't be
  # matched, so such a command may answer twice after a restart.
  def already_answered?
    answered = Message.where(chat_id: @chat_id, role: 'bot', reply_to_message_id: message.message_id).exists? ||
      BackgroundTask.pending.where(chat_id: @chat_id, task_type: 'failure_notice')
                    .where("CASE WHEN json_valid(params) THEN json_extract(params, '$.reply_origin') END = ?", message.message_id).exists?
    LOGGER.info "[chat=#{@chat_id}] replay guard: #{answered ? 'skipped' : 're-dispatching unanswered'} msg=#{message.message_id}"
    answered
  rescue ActiveRecord::StatementInvalid => e
    raise unless db_locked?(e)
    LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#already_answered? db_locked, dispatching: #{e.message}"
    false
  end

  def acknowledge_replayed_media
    return false unless message.message_id.is_a?(Integer) && message.message_id.positive?

    shared = TelegramJobStatus.for_request(@chat_id, message.message_id)
    return true if shared&.handoff(@bot.api)

    since = Time.at(message.date.to_i) - 60
    tasks = BackgroundTask.agent_media_for_message(@chat_id, message.message_id)
                          .where('created_at >= ?', since).to_a
    return false if tasks.empty?

    legacy = tasks - publish_image_statuses(tasks)
    if legacy.any?
      receipt = legacy.map { |task| "##{task.id}" }.join(', ')
      deliver(CommandResult.text("Для этого запроса уже созданы задачи #{receipt}.",
                                 reply_to_message_id: message.message_id))
    end
    true
  end

  def publish_image_statuses(tasks)
    tasks.select do |task|
      task.task_type == 'image_generate' &&
        ImageJobStatus.publish(task, @bot.api, thread_id: message.message_thread_id)
    end
  end

  # SQLite "database is locked". The sqlite3 adapter raises it as a plain
  # ActiveRecord::StatementInvalid — the same class as schema errors (no such
  # column/table), which must keep failing loudly.
  def db_locked?(error)
    error.cause.is_a?(SQLite3::BusyException) || error.message.include?('database is locked')
  end

  # A locked DB must not cost the user their request: fall back to an
  # existing row, or an unsaved User built from the message.
  def find_or_build_user
    User.create_with(
      name: message.from.username,
      first_name: message.from.first_name,
      last_name: message.from.last_name,
      role: 'new'
    ).find_or_create_by(uid: message.from.id)
  rescue ActiveRecord::StatementInvalid => e
    raise unless db_locked?(e)
    LOGGER.error "[chat=#{@chat_id}] #{self.class.name}: user lookup db_locked, continuing: #{e.message}"
    (User.find_by(uid: message.from.id) rescue nil) ||
      User.new(uid: message.from.id, name: message.from.username, first_name: message.from.first_name,
               last_name: message.from.last_name, role: 'new')
  end

  # DM only: a Suno tool asked for the missing audio (PendingAudioRequest) and
  # this captionless audio / audio-document is it — replay the stored request
  # through GptChat with this message's file as the source. Voice notes don't
  # count (process_voice_message owns them); anything else keeps the
  # "no text → no reply" behavior.
  def run_pending_audio_followup(ctx)
    return unless message.chat&.type == 'private' && @user
    return unless message.audio || message.document&.mime_type&.start_with?('audio/')
    if @async_ai
      return unless PendingAudioRequest.pending?(@chat_id, @user.uid)

      @matched_command = Commands::GptChat
      result = enqueue_answer { |turn| pending_audio_command(ctx)&.execute(turn: turn) }
      return deliver_response(result)
    end

    deliver_response(pending_audio_command(ctx)&.execute)
  end

  def pending_audio_command(ctx)
    entry = PendingAudioRequest.take(@chat_id, @user.uid)
    return unless entry
    if ctx.harness?
      # PendingAudioRequest is keyed by chat and user. Verify the origin in
      # storage before replaying it with an attachment from this DM topic.
      return unless entry[:message_id].to_i.positive? && entry[:message_id] < message.message_id
      return unless Message.exists?(chat_id: @chat_id, role: 'user', user_uid: @user.uid,
                                    message_id: entry[:message_id], message_thread_id: message.message_thread_id,
                                    forwarded: [nil, false], edited_at: nil)
    end

    LOGGER.info "[chat=#{@chat_id}] #{self.class.name}#respond: audio follow-up for pending #{entry[:tool]} request"
    ctx.cmd = entry[:text]
    Commands::GptChat.new(ctx)
  end

  def dispatch(ctx)
    registry = @dispatch_mention_edit ? [Commands::GptChat] : Commands.registry_for(ctx)
    registry.each do |klass|
      command = klass.new(ctx)
      if command.match?
        return if [Commands::GptChat, Commands::FallbackReply].include?(klass) && TelegramQuietHours.quiet?(message)

        LOGGER.info "[chat=#{@chat_id}] #{self.class.name}#dispatch: matched #{klass.name}"
        @matched_command = klass
        if ctx.harness? && AudioAttachment.forum?(message) && Commands::CHAT_WIDE.include?(klass)
          return CommandResult.text('Эта команда работает со всем чатом и недоступна в темах.',
                                    reply_to_message_id: message.message_id)
        end
        if @async_ai && klass == Commands::GptChat
          return enqueue_answer { |turn| command.execute(turn: turn) }
        end

        return command.execute
      end
    end
    nil
  end

  def enqueue_answer(&answer)
    status = TelegramReplyControls.start(message) { |turn| run_answer(turn, &answer) }
    case status
    when :full
      CommandResult.text('Очередь ответов заполнена. Запрос не принят.', reply_to_message_id: message.message_id)
    when :unavailable
      CommandResult.text('Не удалось принять запрос.', reply_to_message_id: message.message_id)
    end
  end

  def run_answer(turn)
    catch(:telegram_answer_stopped) do
      turn.checkpoint!
      return if TelegramQuietHours.quiet?(message)

      result = yield(turn)
      return deliver_response(result, ordered: true) if turn.complete!

      return if turn.interrupted?

      result&.meta&.dig(:reply_progress)&.live_reply&.abandon
    end
    return if turn.interrupted?

    deliver(CommandResult.text('⏹ Ответ остановлен.', reply_to_message_id: message.message_id))
  rescue => e
    report_response_error(e)
  end

  # Every successfully-sent bot output is persisted as a `role: 'bot'`
  # messages row so (a) it appears in chat history/context and (b) a later
  # user reply can resolve its message_id back to a known row. Text uses a
  # direct create (MessageSender#send returns the bare message_id); media
  # types reuse Message.persist_bot_reply, which extracts id + thread_id
  # from the raw Telegram response.
  def deliver(result, frames: nil, ordered: false)
    return unless result
    case result.type
    when :text
      progress = result.meta[:reply_progress]
      live = progress.live_reply if progress.respond_to?(:live_reply)
      if result.payload.to_s.strip.empty?
        live&.abandon
        return
      end
      if progress && !frames
        delivery = ->(prefixes) { deliver(result, frames: prefixes) }
        return if ordered ? progress.deliver_in_order(result.payload, &delivery) : progress.enqueue(result.payload, &delivery)

        frames = [] if live&.published?
      end

      sender = MessageSender.new(
        bot: @bot, chat: message.chat, text: result.payload,
        reply_to_message_id: result.meta[:reply_to_message_id],
        message_thread_id: @message.message_thread_id
      )
      sent_id = frames ? sender.send_animated(progress, frames) : sender.send
      if sent_id
        body = frames ? (sender.delivered_text || result.payload) : result.payload
        attrs = { chat_id: @chat_id, reply_to_message_id: result.meta[:reply_to_message_id],
                  message_thread_id: @message.message_thread_id, role: 'bot' }
        if sender.delivery_error.is_a?(TelegramRichClient::RateLimited)
          TelegramReplyReceipts.defer_final_edit(@chat_id, message.message_id,
                                                 attrs.merge(message_id: sent_id, body: result.payload),
                                                 retry_after: sender.delivery_error.retry_after)
          return
        end
        if (frames && sender.preview_receipt) || live&.message_id
          receipts = [sender.preview_receipt, [sent_id, body]].compact.map do |id, content|
            attrs.merge(message_id: id, body: content)
          end
          TelegramReplyReceipts.record(@chat_id, message.message_id, receipts, replace_body: !!live&.message_id)
        else
          ActiveRecord::Base.connection_pool.with_connection { Message.create(**attrs, message_id: sent_id, body: body) }
        end
      end
      raise sender.delivery_error if sender.delivery_error
    when :sticker
      resp = MessageSender.new(
        bot: @bot, chat: message.chat, text: result.payload,
        message_thread_id: @message.message_thread_id
      ).send_sticker
      Message.persist_bot_reply(chat_id: @chat_id, body: '[стикер]', response: resp)
    when :image
      resp = MessageSender.new(
        bot: @bot, chat: message.chat, text: result.payload,
        message_thread_id: @message.message_thread_id
      ).send_image
      # send_image returns nil when the send failed and a fallback text was
      # sent instead — don't mislabel that as an image row.
      Message.persist_bot_reply(chat_id: @chat_id, body: '[картинка]', response: resp) if resp
    when :voice
      path = result.payload
      voice_params = { chat_id: @chat_id, voice: Faraday::UploadIO.new(path, 'audio/ogg') }
      voice_params[:message_thread_id] = @message.message_thread_id if @message.message_thread_id
      resp = @bot.api.sendVoice(**voice_params)
      Message.persist_bot_reply(chat_id: @chat_id, body: '[голос]', response: resp)
      FileUtils.rm_f(path)
    when :audio
      # No command currently produces CommandResult.audio (dead path); a
      # future :audio producer should add a persist_bot_reply call here for
      # parity with the other media types.
      @bot.api.sendAudio(
        chat_id: @chat_id, audio: result.payload,
        title: result.meta[:title], performer: result.meta[:performer])
    when :none    then nil
    end
  rescue => e
    error_message = Agent::ErrorReporter.sanitize(e.message)
    LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#deliver(#{result.type}): #{e.class}: #{error_message}\n\t#{e.backtrace&.first(5)&.join("\n\t")}"
    stage = sent_id ? 'persist' : 'deliver'
    Agent::ErrorReporter.report(
      chat_id: @chat_id, source: "message_responder.#{stage}.#{result.type}", error: e,
      forum_thread_id: @message.message_thread_id
    )
  end

  def save_message
    body = message.text || message.caption
    audio_src = message.audio || message.voice ||
                (message.document if message.document&.mime_type&.start_with?('audio/'))
    photo_file_id = photo_attachment_file_id
    video_src = Message.video_attachment(message)
    body ||= TelegramVisualAttachment.history_label(message)
    # Persist media-only messages too (no caption) so `Commands::GptChat`
    # can walk back through recent rows to find an earlier audio upload, and
    # the agent's `view_image` tool can fetch an earlier photo. Body for a
    # media-only row uses a stable marker so the agent's chat context shows
    # "[аудио]" / "[фото]" rather than empty.
    return unless body || audio_src || photo_file_id || video_src
    body ||= if audio_src
      '[аудио]'
    elsif video_src
      '[видео]'
    else
      '[фото]'
    end

    begin
      if message.edit_date && update_edited_message(body)
        return
      end

      Message.create(
        user_uid: @user.uid, chat_id: @chat_id, body: body,
        message_id: message.message_id,
        reply_to_message_id: message.reply_to_message&.message_id,
        message_thread_id: message.message_thread_id,
        forwarded: !message.forward_origin.nil?,
        edited_at: (message.edit_date ? Time.at(message.edit_date) : nil),
        telegram_mention_seen: !!@bot_mention,
        attachment_file_id:   audio_src&.file_id,
        attachment_mime_type: (audio_src.respond_to?(:mime_type) ? audio_src.mime_type : nil),
        attachment_title:     attachment_title_from(audio_src),
        attachment_performer: (audio_src.respond_to?(:performer) ? audio_src.performer : nil),
        attachment_duration:  (audio_src.respond_to?(:duration)  ? audio_src.duration  : nil),
        attachment_photo_file_id: photo_file_id,
        attachment_video_file_id: video_src&.file_id,
        attachment_video_file_size: (video_src.file_size if video_src.respond_to?(:file_size))
      )
    rescue ActiveRecord::StatementInvalid => e
      raise unless db_locked?(e)
      # History loses this row, but the request itself still gets dispatched.
      LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#save_message db_locked, row lost, dispatching anyway: #{e.message}"
      return
    end

    media_only = !message.text && !message.caption  # nothing to extract from
    # Media-only rows have a `[аудио]`/`[фото]` placeholder body — feeding
    # them to the knowledge extractor adds noise AND bumps
    # `count % extract_every` cadence so real-text extraction fires on the
    # wrong message. Skip.
    maybe_extract_knowledge unless message.edit_date || media_only
  end

  def update_edited_message(body)
    scope = Message.where(chat_id: @chat_id, message_id: message.message_id, role: 'user')
    existing = scope.first
    return false unless existing

    scope = scope.where(id: existing.id).where('edited_at IS NULL OR edited_at <= ?', Time.at(message.edit_date))
    attrs = { body: body, edited_at: Time.at(message.edit_date) }
    seen = existing.telegram_mention_seen
    if @bot_mention && !seen &&
       !(seen.nil? && TelegramGroupMentions.mentioned_in_legacy_text?(existing.body, bot&.api))
      # Claim against the same stored message and edit timestamp before dispatch.
      # The marker survives duplicate delivery, later edits, and bot restarts.
      @dispatch_mention_edit = scope.where(telegram_mention_seen: [false, nil])
                                    .update_all(**attrs, telegram_mention_seen: true).positive?
      return true if @dispatch_mention_edit
    end
    attrs[:telegram_mention_seen] = true if @bot_mention
    scope.update_all(attrs)
    true
  end

  # Pick the photo size whose file_id we persist for later `view_image`
  # fetches — see Message.pick_photo_file_id (shared with the bot-side
  # sendPhoto/sendMediaGroup persistence paths).
  def photo_attachment_file_id
    Message.pick_photo_file_id(message.photo)
  end

  def maybe_extract_knowledge
    return unless Settings._settings.respond_to?(:knowledge) && Settings.knowledge
    extract_every = Settings.knowledge['extract_every']
    count = begin
      Message.where(chat_id: @chat_id, role: 'user').count
    rescue ActiveRecord::StatementInvalid => e
      raise unless db_locked?(e)
      LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#maybe_extract_knowledge db_locked, skipping cadence check: #{e.message}"
      return
    end
    return unless count % extract_every == 0

    chat_id = @chat_id
    Thread.new do
      recent = ActiveRecord::Base.connection_pool.with_connection do
        Message.left_outer_joins(:user)
          .select(ChatContext::SELECT_COLS)
          .where(chat_id: chat_id, role: 'user')
          .order('messages.created_at DESC')
          .limit(extract_every)
          .reverse
          .to_a
      end
      KnowledgeBase.extract_and_store(recent, chat_id: chat_id)
    rescue => e
      LOGGER.error "[chat=#{chat_id}] #{self.class.name}#maybe_extract_knowledge: #{e.message}"
    end
  end

  def update_user_data
    if user.name != message.from.username || user.first_name != message.from.first_name
      user.name = message.from.username
      user.first_name = message.from.first_name
      user.last_name = message.from.last_name
      user.save
    end
  rescue ActiveRecord::StatementInvalid => e
    raise unless db_locked?(e)
    LOGGER.error "[chat=#{@chat_id}] #{self.class.name}#update_user_data db_locked, continuing: #{e.message}"
  end

  # Title fallback chain for the persisted column: Audio.title (ID3) →
  # Document.file_name minus extension. Mirrors the in-memory computation
  # in AudioAttachment.metadata_from so chat context and runtime
  # decision-making see the same value.
  def attachment_title_from(src)
    return nil unless src
    title = (src.respond_to?(:title) ? src.title : nil).to_s
    return title unless title.empty?
    return nil unless src.respond_to?(:file_name) && !src.file_name.to_s.empty?
    File.basename(src.file_name.to_s, '.*').strip.then { |s| s.empty? ? nil : s }
  end

  # On restart Telegram replays the last few hours of unread updates via
  # getUpdates — replying to all of them would spam the chat with stale
  # context. Filter messages older than STALE_THRESHOLD_SEC, but ONLY
  # during the first STALE_GUARD_WINDOW_SEC seconds after process start.
  # After the initial replay window, process all messages regardless of
  # age — under sustained load (slow agent turns queueing up), legitimate
  # user messages can routinely exceed 30s before we get to them, and
  # silently dropping them is worse than a delayed reply.
  def stale_after_restart?
    now = Time.now
    return false if (now - PROCESS_START) > STALE_GUARD_WINDOW_SEC

    timestamp = message.edit_date || message.date
    stale = timestamp + STALE_THRESHOLD_SEC < now.to_i
    LOGGER.debug "[chat=#{@chat_id}] stale_after_restart? skipping replay-window update timestamp=#{timestamp} now=#{now.to_i}" if stale
    stale
  end

  # Admin-menu free-text input intercept. Returns true when the message is
  # consumed by AdminMenu::TextInputHandler; false otherwise (so normal
  # dispatch continues). Only fires for super-admins in private chats with an
  # active awaiting_input session — TextInputHandler itself enforces TTL,
  # /cancel, and slash-/бот-prefix bypasses.
  def maybe_handle_admin_input
    return false unless message.text
    return false unless message.chat.type == 'private'
    return false unless @user.super_admin?
    return false unless AdminMenu::Session.awaiting_input?(@user.uid)
    AdminMenu::TextInputHandler.handle(@bot, @message, @user)
  end

  # If a super-admin is in awaiting_input mode, skip voice-message handling so
  # the file URL (which contains the bot token) isn't echoed back into the
  # private chat as a side effect of the audio passthrough.
  def super_admin_awaiting_input?
    message.chat.type == 'private' && @user.super_admin? && AdminMenu::Session.awaiting_input?(@user.uid)
  end

  # Audio passthrough for audio-enabled chats: post the voice file's direct
  # URL (token-bearing — deliberate, see TelegramFile.public_url) to the chat.
  # getFile goes through TelegramFile.public_url, which handles both the
  # gem-2.x typed Types::File and legacy Hash shapes — the old inline
  # `file['result']` access raised Dry::Struct::MissingAttributeError on
  # every voice message and aborted dispatch entirely.
  def process_voice_message
    return unless Chat.find_by(chat_id: @chat_id)&.audio
    return unless message.voice.mime_type == "audio/ogg"

    link = TelegramFile.public_url(bot.api, message.voice.file_id, chat_id: @chat_id)
    return unless link

    LOGGER.debug "[chat=#{@chat_id}] #{self.class.name}#process_voice_message: voice link resolved"
    MessageSender.new(bot: @bot, chat: message.chat, text: link).send
  end
end
