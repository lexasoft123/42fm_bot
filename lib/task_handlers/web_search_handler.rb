require_relative '../web_search'
require_relative '../web_search/provider'
require_relative '../web_search/public_fetch'
require_relative '../web_search/research'

class WebSearchHandler
  WORK_SECONDS = 16
  MEDIA_SECONDS_IN_MIXED_REQUEST = 5
  MAX_MEDIA = 4
  MAX_REPLY_LENGTH = 4000
  MEDIA_TOOL = Agent::Tools::GoogleSearch

  def call(task, api)
    params = task.params_hash
    return persist_reply(task, params) if params['reply_receipt']
    if params['reply_started']
      task.mark_failed!('search_reply_unconfirmed', delivery_status: 'unknown')
      return :failed
    end

    text = answer(task, params, api)
    params['reply_started'] = true
    task.update!(params: params.to_json, lifecycle_phase: 'delivering', delivery_status: 'pending')
    receipt = send_reply(task, params, api, text)
    return :failed unless receipt

    # Store only the receipt and routing metadata. Source excerpts and URLs
    # belong to this execution and are not written to the queue or GPT dump.
    received = params.merge('reply_receipt' => receipt)
    return :pending unless checkpoint_reply(task, received)

    persist_reply(task, received)
  end

  private

  def checkpoint_reply(task, params)
    task.update!(params: params.to_json, lifecycle_phase: 'persisting_delivery', delivery_status: 'delivered')
    true
  rescue ActiveRecord::ActiveRecordError
    task.mark_retrying!(params: params.to_json, delivery_status: 'delivered')
    false
  end

  def answer(task, params, api)
    return 'Веб-поиск сейчас недоступен.' unless WebSearch.enabled?

    provider = WebSearch::Provider.new(api_key: WebSearch.api_key)
    fetcher = WebSearch::PublicFetch.new
    kind = params['kind']
    query = kind == 'web' ? params['query'] : params['web_query']
    answer_seconds = WebSearch.answer_timeout_seconds
    extra_seconds = query.present? ? 2 * (answer_seconds - WebSearch::DEFAULT_ANSWER_TIMEOUT_SECONDS) : 0
    deadline = WebSearch.now + WORK_SECONDS + extra_seconds
    parts = if kind == 'web'
      []
    else
      media_deadline = query.present? ? [deadline, WebSearch.now + MEDIA_SECONDS_IN_MIXED_REQUEST].min : deadline
      media_answer(task, params, api, provider, fetcher, media_deadline)
    end
    if query.present?
      reply = WebSearch::Research.new(provider: provider, fetcher: fetcher, answer_seconds: answer_seconds)
                                 .answer(query: query, question: params['web_question'] || params['question'], chat_id: task.chat_id,
                                         user_uid: params['user_uid'], deadline: deadline)
      parts.unshift(reply)
    end
    parts.reject(&:blank?).join("\n\n").presence || 'Не удалось подготовить результат поиска.'
  end

  def media_answer(task, params, api, provider, fetcher, deadline)
    return ['Не могу подтвердить доставку медиа из поиска.'] if params['media_started']

    kind = params['kind']
    rows = if kind == 'gif'
      Gogolmogol.new(params['query'], media_type: 'gif').search_results(limit: MAX_MEDIA, deadline: deadline)
                  .map { |item| { url: item[:link] } }
    else
      result = provider.search(params['query'], kind: :photo, deadline: deadline)
      status = result.status
      return [media_search_failure(status)] unless status == :ok
      result.sources
    end
    return ['Подходящих медиа в поиске не нашлось.'] if rows.empty?

    downloads = []
    rows.each do |row|
      break if downloads.size >= MAX_MEDIA || WebSearch.now >= deadline
      download = fetcher.image(row[:url], deadline: deadline)
      if kind == 'gif' && download && download[:mime] != 'image/gif'
        MEDIA_TOOL.cleanup_downloads([download])
        next
      end
      downloads << download if download
    end
    return ['Не удалось скачать найденные медиа.'] if downloads.empty?

    send_media(task, params, api, kind, downloads)
  rescue Gogolmogol::SearchError
    ['Поиск GIF сейчас недоступен.']
  end

  def send_media(task, params, api, kind, downloads)
    params['media_started'] = true
    begin
      task.update!(params: params.to_json)
    rescue StandardError
      MEDIA_TOOL.cleanup_downloads(downloads)
      raise
    end
    links = []
    ctx = { chat_id: task.chat_id, forum_thread_id: params['forum_thread_id'], api: api,
            persist_search_url: false, single_photo: true,
            record_search_fallback_links: ->(urls) { links.concat(urls) } }
    envelope = MEDIA_TOOL.send_media(downloads, kind: kind.to_sym, ctx: ctx)
    summary = case envelope[/\bstatus=(\w+)/, 1]
              when 'sent' then 'Медиа найдено и отправлено.'
              when 'partial' then 'Telegram принял только часть найденных медиа.'
              when 'sent_untracked' then 'Не могу подтвердить доставку всех найденных медиа.'
              else 'Telegram отклонил найденные медиа.'
              end
    if kind == 'photo' && params['question'].to_s.match?(/(?:и|затем|then|and)\s+(?:дорис|перерис|добав|убер|измен|передел|отредакт|edit|draw|change|add)/i)
      summary += ' Если фото пришло, ответь на нужное фото и попроси правку. Иначе пришли его.'
    end
    [summary, *(links.empty? ? [] : ['Ссылки на медиа, которые Telegram отклонил:', *links.uniq])]
  end

  def media_search_failure(status)
    case status
    when :empty then 'Подходящих изображений в поиске не нашлось.'
    when :quota then 'Лимит поиска изображений исчерпан.'
    when :timeout then 'Поиск изображений не успел завершиться.'
    else 'Поиск изображений сейчас недоступен.'
    end
  end

  def telegram_reply(body)
    text = +''
    entities = []
    body.lines.each do |line|
      citation = line.strip.match(/\A(?:(\[\d+\])\s+)?(https?:\/\/\S+)(?:\s+(.+))?\z/i)
      url = citation && citation[2]
      if url && WebSearch::PublicFetch.public_url?(url)
        destination = [citation[1], URI.parse(url).hostname].compact.join(' ')
        label = [destination, citation[3].presence].compact.join(' — ')
        break if text.length + label.length + 1 > MAX_REPLY_LENGTH
        entities << { type: 'text_link', url: url, offset: utf16_length(text), length: utf16_length(label) }
        text << label << "\n"
      else
        text << line.slice(0, MAX_REPLY_LENGTH - text.length)
      end
      break if text.length >= MAX_REPLY_LENGTH
    end
    [text.rstrip, entities]
  end

  def utf16_length(text)
    text.encode(Encoding::UTF_16LE).bytesize / 2
  end

  def send_reply(task, params, api, text)
    text, entities = telegram_reply(text)
    send_params = { chat_id: task.chat_id, text: text,
                    link_preview_options: { is_disabled: true }.to_json }
    send_params[:entities] = entities unless entities.empty?
    send_params[:message_thread_id] = params['forum_thread_id'] if params['forum_thread_id']
    if params['message_id']
      send_params[:reply_parameters] = { message_id: params['message_id'], allow_sending_without_reply: true }.to_json
    end
    response = TaskDeliveryErrors.with_connection_retry { api.sendMessage(**send_params) }
    message_id = MEDIA_TOOL.telegram_message_id(response)
    return { 'message_id' => message_id, 'message_thread_id' => params['forum_thread_id'] } if message_id

    task.mark_failed!('search_reply_unconfirmed', delivery_status: 'unknown')
    nil
  rescue StandardError => e
    status = TaskDeliveryErrors.definitive_telegram_rejection?(e) ? 'failed' : 'unknown'
    LOGGER.warn "[chat=#{task.chat_id}] WebSearchHandler[#{task.id}]: reply delivery=#{status} error_class=#{e.class}"
    reason = status == 'failed' ? 'search_reply_rejected' : 'search_reply_unconfirmed'
    task.mark_failed!(reason, delivery_status: status)
    nil
  end

  def persist_reply(task, params)
    receipt = params.fetch('reply_receipt')
    persisted = Message.exists?(chat_id: task.chat_id, role: 'bot', message_id: receipt['message_id']) ||
      Message.persist_bot_reply(chat_id: task.chat_id, body: '[Ответ веб-поиска]',
                                response: { 'result' => receipt }, message_thread_id: params['forum_thread_id'],
                                reply_to: params['message_id'])&.persisted?
    unless persisted
      if task.attempts + 1 < task.max_attempts
        task.mark_retrying!(delivery_status: 'delivered')
        return :pending
      end
      task.mark_failed!('search_reply_persistence_failed', delivery_status: 'delivered')
      return :failed
    end

    task.mark_done!({ message_id: receipt['message_id'] }, delivery_status: 'delivered')
    :done
  end
end

TaskRunner.register(WebSearch::TASK_TYPE, WebSearchHandler)
