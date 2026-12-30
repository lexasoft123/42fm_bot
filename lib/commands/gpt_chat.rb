require 'base64'
require 'unicode_utils'
require_relative '../telegram_file'
require_relative '../telegram_visual_attachment'
require_relative '../audio_attachment'
require_relative '../pending_audio_request'
require_relative '../chat_history_window'
require_relative '../hindsight_memory'
require_relative '../chat_context/local_lookup'
require_relative '../agent/engine'
require_relative '../agent_v2/telegram'

module Commands
  class GptChat < Base
    include GptHelpers

    PATTERN = /\A[[:blank:]]*(?:!?бот(?:[,:]\s*|\s+)|[.]\s+|(?:балаболь|жпт)\s+)(?<text>\S.*)/im
    SUMMON = /\A[[:blank:]]*!?бот[[:blank:]]*[?!….,:]*[[:blank:]]*\z/i

    # Is this message addressed to the bot (prefix, DM, or reply to a bot
    # message)? Same rules as #match?, usable without a CommandContext —
    # MessageResponder asks it when an error fires before dispatch.
    def self.addressed?(message)
      text = message.text || message.caption
      text ||= TelegramVisualAttachment::DEFAULT_PROMPT if TelegramVisualAttachment.present?(message)
      addressed_cmd?(message, text && UnicodeUtils.downcase(text))
    end

    # Single source of the addressing rule — #match? calls it with the
    # context's cmd, addressed? with one derived from the message.
    def self.addressed_cmd?(message, cmd)
      (cmd && (cmd.match?(PATTERN) || cmd.match?(SUMMON))) || private_no_prefix?(message, cmd) || reply_to_bot?(message, cmd)
    end

    # In a 1-on-1 chat every plain text is addressed to the bot — no prefix
    # needed. Slash commands are excluded: an unknown /command should fall
    # through to FallbackReply, not burn an LLM call.
    def self.private_no_prefix?(message, cmd)
      message.chat.type == 'private' && !cmd.to_s.start_with?('/')
    end

    def self.reply_to_bot?(message, cmd)
      return false unless cmd && message.reply_to_message
      bot_id = Settings.telegram['token'].split(':').first.to_i
      sender = message.reply_to_message.from
      return false unless sender&.id == bot_id

      # A reply can point at the bot as an example while addressing a moderator.
      addressee = cmd[/\A\s*@([a-z0-9_]+)(?=[\s,:!?]|\z)/i, 1]
      !addressee || sender.username.to_s.casecmp?(addressee)
    end

    def match?
      !@ctx.bot_mention.nil? || self.class.addressed_cmd?(message, cmd)
    end

    def execute(turn: nil)
      engine = @ctx.agent_engine || Agent.engine_for(chat_id)
      harness = @ctx.harness?(engine)
      # A forwarded message cannot cancel or complete an earlier request.
      PendingAudioRequest.clear(chat_id, user.uid) if user && (!harness || @ctx.direct_request?)

      original = message.text || message.caption || cmd
      addressed_text = @ctx.bot_mention || original
      if addressed_text == '' && (TelegramVisualAttachment.present?(message) || message.photo.present?)
        addressed_text = TelegramVisualAttachment::DEFAULT_PROMPT
      end
      if cmd&.match?(SUMMON) || addressed_text == ''
        return CommandResult.text('Я здесь. Чем помочь?', reply_to_message_id: message.message_id)
      end

      original_match = addressed_text&.match(PATTERN)
      text = original_match ? original_match[:text] : addressed_text

      return execute_harness(text, original, turn) if harness

      # Phrase harvesting stays gated on explicit addressing (prefix or
      # reply-to-bot) — bare DM small talk («ты молодец») must not feed
      # the Phrase collection.
      explicitly_addressed = !original_match.nil? || !@ctx.bot_mention.nil? || reply_to_bot?
      phrase = explicitly_addressed ? maybe_save_phrase(text) : nil
      forum_chat = AudioAttachment.forum?(message)
      thread_id = message.message_thread_id if forum_chat
      archived = ChatHistoryWindow.answer(text: text, chat_id: chat_id, origin: message.message_id,
          forum_chat: forum_chat, thread_id: thread_id, reply_id: message.reply_to_message&.message_id)
      return CommandResult.text(archived, reply_to_message_id: message.message_id) if archived

      media = media_options(thread_id, forum_chat: forum_chat)
      return media if media.is_a?(CommandResult)
      visual = media[:photo_source_present] || media[:visual_preview]
      reply_source = live_reply_context(thread_id, forum_chat: forum_chat)
      history = context_with_live_reply(get_chat_context, reply_source)
      if HindsightMemory.fact_search?(chat_id) || !visual
        history = context_with_reply_chain(history, reply_source, thread_id, forum_chat: forum_chat,
                                           link_photo: !visual)
      end
      v2 = engine != Agent::Runner
      audio = attached_audio
      local_lookup = ChatContext::LocalLookup.resolve(text, history: history, chat_id: chat_id,
                                                       message_id: message.message_id, topic_only: v2 && forum_chat)
      if local_lookup&.clarify
        return CommandResult.text('Раздели запрос на то, что искать в истории и фактах чата, и отдельный запрос для интернета.',
                                  reply_to_message_id: message.message_id)
      end
      lookup = knowledge_query(text, reply_source) unless local_lookup || v2 || HindsightMemory.fact_search?(chat_id)

      with_reply_progress(forum_chat: forum_chat, turn: turn) do |progress|
        if v2
          result = AgentV2::Telegram.cancel(@ctx, progress)
          return result if result
        end
        runner = engine.new(
          text: text, original_request_text: original, memory_question: text, context: history,
          knowledge: local_lookup ? local_lookup.facts.to_json : (lookup ? get_relevant_knowledge(lookup) : ''),
          excluded_tools: v2 ? AgentV2::Telegram.excluded_tools(@ctx) : [],
          local_chat_lookup: !local_lookup.nil?,
          public_nickname_search: local_lookup&.public_search,
          radio: radio, chat_id: chat_id, user: user, requester_uid: requester_uid, api: bot&.api,
          **media, phrase: phrase, audio: audio,
          reply_to_message_id: message.reply_to_message&.message_id,
          message_id: message.message_id,
          forum_thread_id: thread_id, forum_chat: forum_chat,
          private_chat: message.chat&.type == 'private', progress: progress, telegram_job_status: { thread_id: TelegramReplyControls.topic(message) }
        )
        reply = runner.run
        reply = runner.telegram_answer(reply) if runner.respond_to?(:telegram_answer)
        return CommandResult.none if runner.deferred_recall_receipt && reply == runner.deferred_recall_receipt

        CommandResult.text(reply, reply_to_message_id: message.message_id, reply_progress: progress)
      end
    end

    private

    # Resolve authority before consulting history or downloading files.
    # A reply is a reference in the current chat/topic, never a new grant.
    def execute_harness(text, original, turn)
      forum = AudioAttachment.forum?(message)
      topic = TelegramReplyControls.topic(message)
      scoped = forum || message.chat.type == 'private'
      direct = @ctx.direct_request?
      verified = AgentV2::Telegram.verified_sender?(@ctx)
      excluded = AgentV2::Telegram.excluded_tools(@ctx)
      with_reply_progress(forum_chat: forum, turn: turn) do |progress|
        if direct
          result = AgentV2::Telegram.cancel(@ctx, progress)
          return result if result
          reply = message.reply_to_message
          reply = nil if reply && (reply.chat&.id != chat_id || (scoped && reply.message_thread_id != topic))
          media = media_options(topic, forum_chat: scoped, reply: reply)
          return media if media.is_a?(CommandResult)

          source = live_reply_context(topic, forum_chat: scoped, target: reply)
          if source
            history = context_with_live_reply(get_chat_context(topic_scoped: scoped), source)
            history = context_with_reply_chain(history, source, topic, forum_chat: scoped, link_photo: false,
                                               full_chain: true)
          end
          audio = AudioAttachment.from_message(message, source: :message)
          audio ||= AudioAttachment.from_message(reply, source: :reply) if reply
        end
        runner = AgentV2::Harness.new(
          text: text, original_request_text: original, memory_question: text, context: history || '[]',
          excluded_tools: excluded, forwarded: !!message.try(:forward_origin),
          radio: radio, chat_id: chat_id, user: user, requester_uid: (requester_uid if verified), api: bot&.api,
          **(media || { video_references: {} }), audio: audio,
          reply_to_message_id: reply&.message_id, message_id: message.message_id,
          forum_thread_id: topic, forum_chat: forum, private_chat: message.chat.type == 'private',
          progress: progress, telegram_job_status: { thread_id: topic }
        )
        CommandResult.text(runner.run, reply_to_message_id: message.message_id, reply_progress: progress)
      end
    end

    def media_options(thread_id, forum_chat:, reply: message.reply_to_message)
      photo_message, file_id = photo_source(thread_id, forum_chat: forum_chat, reply: reply)
      replied_image = download_photo(file_id) if file_id
      visual_message = visual_source(forum_chat: forum_chat, reply: reply) unless photo_message
      if visual_message
        visual_preview = TelegramVisualAttachment.preview(bot&.api, visual_message, chat_id: chat_id)
        unless visual_preview
          return CommandResult.text(TelegramVisualAttachment::UNAVAILABLE_REPLY, reply_to_message_id: message.message_id)
        end
      end
      {
        image: replied_image, visual_preview: visual_preview,
        photo_source_present: !photo_message.nil?, photo_source_message_id: photo_message&.message_id,
        video_references: video_references(photo_message, file_id, forum_chat: forum_chat, reply: reply)
      }
    end

    def live_reply_context(thread_id, forum_chat:, target: message.reply_to_message)
      return unless target&.message_id.is_a?(Integer) && target.message_id.positive?
      return if target.chat && target.chat.id != chat_id
      return if forum_chat && target.message_thread_id != thread_id

      from = target.from
      role = from&.id == Settings.telegram['token'].split(':').first.to_i ? 'bot' : 'user'
      author = if role == 'bot'
        { 'name' => 'Жзяцля' }
      elsif from
        { 'uid' => from.id, 'username' => from.username, 'first_name' => from.first_name, 'last_name' => from.last_name }.compact
      else
        { 'unknown' => true }
      end
      parent = target.reply_to_message if target.respond_to?(:reply_to_message)
      quoted = message.quote if message.respond_to?(:quote)
      quote_text = quoted&.text.presence
      quote_text ||= flatten_rich_quote(quoted.rich_texts).presence if quoted.respond_to?(:rich_texts)
      forward = target.forward_origin if target.respond_to?(:forward_origin)
      edited = target.edit_date if target.respond_to?(:edit_date)
      body = target.text.presence || target.caption.presence
      if role == 'bot' && target.caption.blank?
        scope = Message.where(chat_id: chat_id, role: 'bot', message_id: target.message_id)
        scope = scope.where(message_thread_id: message.message_thread_id) if forum_chat || message.chat.type == 'private'
        saved_body, saved_parent = scope.pick(:body, :reply_to_message_id)
        body = saved_body.presence || body
      end
      { 'id' => target.message_id, 'thread' => thread_id, 'role' => role, 'who' => author,
        'msg' => body,
        'quote' => quote_text, 'reply_to' => parent&.message_id || saved_parent,
        'fwd' => (true if forward), 'edited' => (true if edited) }.compact
    end

    def flatten_rich_quote(node)
      case node
      when String then node
      when Array then node.map { |child| flatten_rich_quote(child) }.join
      when Telegram::Bot::Types::RichTextCustomEmoji then node.alternative_text
      when Telegram::Bot::Types::RichTextMathematicalExpression then node.expression
      else
        flatten_rich_quote(node.text) if node.respond_to?(:text)
      end
    end

    def context_with_live_reply(context, reply_source)
      return context unless reply_source

      rows = context.is_a?(Array) ? context : JSON.parse(context.to_s.presence || '[]')
      rows = [] unless rows.is_a?(Array)
      index = rows.index { |row| row.is_a?(Hash) && row['id'] == reply_source['id'] }
      if index
        stored = rows[index]
        merged = stored.merge(reply_source)
        live_body = reply_source['msg']
        stored_body = stored['msg'].to_s
        # A partial live representation must not shrink a stored source.
        # An edited live message can intentionally remove the old suffix.
        if !reply_source['edited'] && live_body && stored_body.start_with?(live_body)
          merged['msg'] = stored_body
        end
        rows[index] = merged
      else
        rows << reply_source
      end
      JSON.generate(rows)
    rescue JSON::ParserError
      JSON.generate([reply_source])
    end

    # Telegram's embedded reply may omit its own parent. Reconstruct the
    # actual chain from persisted links so a correction can still refer to
    # the original image, even after several text-only replies.
    def context_with_reply_chain(context, reply_source, thread_id, forum_chat:, link_photo:, full_chain: false)
      return context unless reply_source
      native = full_chain || HindsightMemory.fact_search?(chat_id)
      bot_reply = reply_source['role'] == 'bot'
      return context unless native || bot_reply

      rows = JSON.parse(context)
      scope = Message.where(chat_id: chat_id)
      scope = scope.where(message_thread_id: thread_id) if forum_chat
      scope = scope.left_outer_joins(:user).select(ChatContext::SELECT_COLS)
      indexed = rows.index_by { |row| row['id'] }
      id = reply_source.fetch('id')
      reply = indexed.fetch(id)
      parent = reply['reply_to'] || scope.find_by(message_id: id)&.reply_to_message_id
      reply['reply_to'] ||= parent if native && parent
      missing = []
      5.times do
        break unless parent.is_a?(Integer) && parent.positive? && parent < id
        id = parent
        ancestor = indexed[id]
        unless ancestor
          record = scope.find_by(message_id: id)
          break unless record
          ancestor = ChatContext.serialize_msg(record).stringify_keys
          missing << ancestor
        end
        if link_photo && bot_reply && ancestor['photo']
          reply['linked_photo_id'] ||= id
          break unless native
        end
        parent = ancestor['reply_to']
      end
      return context unless native || reply['linked_photo_id']

      JSON.generate(missing.reverse + rows)
    end

    def knowledge_query(text, reply_source)
      return if text.to_s.match?(ChatContext::PROOF_FOLLOWUP) ||
                text.to_s.match?(/\A\s*(?:(?:пожалуйста|please),?\s+)?(?:пруфани|проверь|подтверди|поищи|погугли|загугли|search|verify|look up)\b/i) ||
                text.to_s.match?(/\A\s*(?:переведи|перескажи|суммируй|translate|summarize)\b/i) ||
                text.to_s.match?(ChatContext::EXPLICIT_SOURCE_REQUEST) ||
                (reply_source && text.to_s.length >= 240)

      if text.to_s.match?(/\A\s*(?:а\s+)?(?:он|она|они|это|тот|та)[?!\s]*\z/i)
        return reply_source&.values_at('quote', 'msg')&.find(&:present?)
      end

      text
    end

    def visual_source(forum_chat:, reply: message.reply_to_message)
      topic_scoped = forum_chat || message.chat&.type == 'private'
      [message, reply].compact.find do |candidate|
        next if candidate.chat && candidate.chat.id != chat_id
        next if topic_scoped && candidate.message_thread_id != message.message_thread_id

        TelegramVisualAttachment.present?(candidate)
      end
    end

    def photo_source(thread_id, forum_chat: false, reply: message.reply_to_message)
      return if TelegramVisualAttachment.present?(message)

      [message, reply].compact.each do |candidate|
        next if forum_chat && candidate.message_thread_id != thread_id

        photos = candidate.photo
        return [candidate, photos.last.file_id] if photos.is_a?(Array) && !photos.empty?
      end

      return unless reply&.respond_to?(:document) && reply.document && reply_to_bot?
      return if forum_chat && reply.message_thread_id != thread_id

      scope = Message.where(chat_id: chat_id, message_id: reply.message_id, role: 'bot')
      scope = scope.where(message_thread_id: thread_id) if forum_chat
      file_id = scope.pick(:attachment_photo_file_id)
      [reply, file_id] if file_id && file_id == reply.document.file_id
    end

    def video_references(photo_message, photo_id, forum_chat:, reply: message.reply_to_message)
      refs = {}
      if photo_id && (!photo_message.chat || photo_message.chat.id == chat_id)
        refs[photo_message.message_id] = { image_file_id: photo_id }
      end
      [message, reply].compact.each do |source|
        next if source.chat && source.chat.id != chat_id
        next if forum_chat && source.message_thread_id != message.message_thread_id

        video = Message.video_attachment(source)
        next unless video&.file_id

        refs[source.message_id] ||= {}
        refs[source.message_id][:video_file_id] = video.file_id
        refs[source.message_id][:video_file_size] = video.file_size if video.respond_to?(:file_size)
      end
      refs
    end

    def private_no_prefix?
      self.class.private_no_prefix?(message, cmd)
    end

    def reply_to_bot?
      self.class.reply_to_bot?(message, cmd)
    end

    def maybe_save_phrase(text)
      return nil unless text =~ /^(а\s+)?(т|в)ы\s+(?<phrase>.+)/i
      content = Regexp.last_match(:phrase)
      Phrase.create(user: user, content: content)
      random = Phrase.order("random()").first
      random&.content
    end

    def extract_image
      photos = message.photo
      return nil unless photos.is_a?(Array) && !photos.empty?
      download_photo(photos.last.file_id)
    end

    def extract_replied_image
      return nil unless message.reply_to_message
      photos = message.reply_to_message.photo
      return nil unless photos.is_a?(Array) && !photos.empty?
      download_photo(photos.last.file_id)
    end

    # Which audio (if any) this request refers to — current message, reply
    # target, or a fresh (≤30 min) lookback row. See AudioAttachment.
    def attached_audio
      AudioAttachment.resolve(message, chat_id: chat_id)
    end

    # Thin wrapper around the shared helper so extract_image /
    # extract_replied_image stay unchanged. The view_image agent tool calls
    # TelegramFile.download_image directly for historical photos.
    def download_photo(file_id)
      TelegramFile.download_image(bot.api, file_id, chat_id: chat_id)
    end
  end
end
