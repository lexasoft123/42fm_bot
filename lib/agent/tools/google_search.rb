require 'uri'
require 'base64'
require 'digest'
require 'set'
require_relative '../../web_search'
require_relative '../../web_search/provider'
require_relative '../../web_search/public_fetch'
require_relative '../error_reporter'

module Agent; module Tools; end; end
module Agent::Tools::GoogleSearch
  def self.format_text_results(results)
    results.each_with_index.map { |r, i|
      snippet = r[:snippet].to_s.gsub(/\s+/, ' ').strip
      [
        "#{i + 1}. #{r[:title]}",
        snippet.empty? ? nil : "   #{snippet}",
        "   #{r[:link]}"
      ].compact.join("\n")
    }.join("\n\n")
  end

  def self.photo_candidate_links(query, deadline:)
    if WebSearch.enabled?
      response = WebSearch::Provider.new(api_key: WebSearch.api_key).search(query, kind: :photo, deadline: deadline)
      response.sources.map { |row| row[:url] } if %i[ok empty].include?(response.status)
    else
      Gogolmogol.new(query, media_type: 'photo').search_results(limit: WebSearch::MAX_IMAGE_REFERENCES, deadline: deadline)
        .map { |row| row[:link] }
    end
  end

  def self.find_references(query, count:, ctx:)
    record = ctx[:record_image_references]
    return 'Поиск референсов доступен только в текущем диалоге.' unless record
    unless count.is_a?(Integer) && count.between?(1, ctx.fetch(:reference_slots, WebSearch::MAX_IMAGE_REFERENCES))
      return 'Укажи допустимое количество референсов для этой задачи.'
    end

    deadline = ctx.fetch(:reference_deadline)
    links = photo_candidate_links(query, deadline: deadline)
    return 'Поиск референсов сейчас недоступен.' unless links

    fetcher = WebSearch::PublicFetch.new
    images = []
    remaining = ctx.fetch(:reference_bytes, WebSearch::PublicFetch::MAX_IMAGE_BYTES)
    seen = Array(ctx[:reference_digests]).to_set
    links.first(WebSearch::MAX_IMAGE_REFERENCES).each do |url|
      break if WebSearch.now >= deadline
      download = fetcher.image(url, deadline: deadline)
      next unless download

      begin
        file = download.fetch(:tmp)
        next if download[:mime] == 'image/gif' || !file.size.between?(1, remaining)

        bytes = File.binread(file.path)
        digest = Digest::SHA256.hexdigest(bytes)
        next unless seen.add?(digest)

        remaining -= bytes.bytesize
        images << { data: Base64.strict_encode64(bytes), media_type: download[:mime], digest: digest,
                    byte_size: bytes.bytesize }
        break if images.size == count
      ensure
        cleanup_downloads([download])
      end
    end
    return 'Не удалось получить все запрошенные изображения для референса.' unless images.size == count

    ids = record.call(images)
    ids.empty? ? 'Не удалось сохранить референсы для текущего запроса.' : reference_result(ids)
  end

  def self.reference_result(ids)
    "Референсы: #{ids.join(', ')}. Передай эти ID в reference_ids при создании изображения."
  end

  def self.send_media(downloads, kind:, ctx:)
    return delivery_result(status: 'failed', kind: kind, requested: 0, accepted: 0, persisted: 0,
                           rejected: 0, ambiguous: 0,
                           detail: 'Не удалось скачать ни одного медиафайла') if downloads.empty?

    api = ctx[:api]
    if kind == :gif
      send_animations(downloads, api: api, ctx: ctx)
    else
      send_photo_group(downloads, api: api, ctx: ctx)
    end
  ensure
    cleanup_downloads(downloads)
  end

  def self.send_photo_group(downloads, api:, ctx:)
    response = send_photos(downloads, api: api, ctx: ctx)
    entries = media_group_entries(response, expected_count: downloads.size)
    if entries.empty?
      return delivery_result(
        status: 'sent_untracked', kind: :photo, requested: downloads.size,
        accepted: 0, persisted: 0, rejected: 0, ambiguous: downloads.size,
        detail: 'Telegram вернул неоднозначное подтверждение группы; доставка неизвестна, не отправляй медиа повторно'
      )
    end
    persisted = entries.count do |index, message|
      body = ctx[:persist_search_url] == false ? '[Поиск фото]' : "[Google фото: #{downloads[index][:link]}]"
      persist_media_reply(chat_id: ctx[:chat_id], body: body,
                          response: message, message_thread_id: ctx[:forum_thread_id])
    end
    accepted = entries.size
    status = delivery_status(requested: downloads.size, accepted: accepted, persisted: persisted)
    result = delivery_result(status: status, kind: :photo, requested: downloads.size, accepted: accepted,
                             persisted: persisted, rejected: 0, ambiguous: 0)
    if status == 'sent' && ctx[:record_search_photo_ids]
      ids = ctx[:record_search_photo_ids].call(entries.map { |_, message| telegram_message_id(message) })
      result = "#{result}\n#{reference_result(ids)}" if ids.present?
    end
    result
  rescue => e
    log_send_failure(e, ctx)
    if definite_telegram_rejection?(e)
      links = record_fallback_links(downloads.map { |d| d[:link] }, ctx)
      delivery_result(status: 'failed', kind: :photo, requested: downloads.size,
                      accepted: 0, persisted: 0,
                      rejected: downloads.size, ambiguous: 0,
                      detail: delivery_error_detail(e), links: links)
    else
      delivery_result(
        status: 'sent_untracked', kind: :photo, requested: downloads.size,
        accepted: 0, persisted: 0, rejected: 0, ambiguous: downloads.size,
        detail: "Неоднозначная ошибка транспорта после отправки запроса: #{delivery_error_detail(e)}; " \
                'доставка неизвестна, не отправляй медиа повторно автоматически'
      )
    end
  end

  def self.send_photos(downloads, api:, ctx:)
    params = { chat_id: ctx[:chat_id] }
    params[:message_thread_id] = ctx[:forum_thread_id] if ctx[:forum_thread_id]
    if ctx[:single_photo] && downloads.one?
      photo = downloads.first
      return [api.sendPhoto(**params, photo: Faraday::UploadIO.new(photo[:tmp].path, photo[:mime]))]
    end

    named = downloads.each_with_index.map { |d, i| d.merge(name: "photo#{i}") }
    params[:media] = named.map { |d| { type: 'photo', media: "attach://#{d[:name]}" } }.to_json
    named.each { |d| params[d[:name].to_sym] = Faraday::UploadIO.new(d[:tmp].path, d[:mime]) }
    api.sendMediaGroup(**params)
  end

  def self.send_animations(downloads, api:, ctx:)
    accepted = 0
    persisted = 0
    rejected = 0
    ambiguous = 0
    failed_links = []
    errors = []

    downloads.each do |download|
      params = { chat_id: ctx[:chat_id],
                 animation: Faraday::UploadIO.new(download[:tmp].path, download[:mime]) }
      params[:message_thread_id] = ctx[:forum_thread_id] if ctx[:forum_thread_id]
      begin
        response = api.sendAnimation(**params)
        if telegram_message?(response)
          accepted += 1
          body = ctx[:persist_search_url] == false ? '[Поиск GIF]' : "[Google GIF: #{download[:link]}]"
          persisted += 1 if persist_media_reply(chat_id: ctx[:chat_id],
                                                 body: body,
                                                 response: response,
                                                 message_thread_id: ctx[:forum_thread_id])
        else
          ambiguous += 1
          errors << 'Telegram вернул неоднозначное подтверждение GIF; не отправляй его повторно автоматически'
        end
      rescue => e
        log_send_failure(e, ctx)
        if definite_telegram_rejection?(e)
          rejected += 1
          failed_links << download[:link]
          errors << delivery_error_detail(e)
        else
          ambiguous += 1
          errors << "Неоднозначная ошибка транспорта GIF: #{delivery_error_detail(e)}; " \
                    'доставка неизвестна, не отправляй его повторно автоматически'
        end
      end
    end

    status = delivery_status(requested: downloads.size, accepted: accepted, persisted: persisted,
                             ambiguous: ambiguous)
    links = record_fallback_links(failed_links, ctx)
    delivery_result(status: status, kind: :gif, requested: downloads.size, accepted: accepted,
                    persisted: persisted, rejected: rejected, ambiguous: ambiguous,
                    detail: errors.uniq.join('; '), links: links)
  end

  def self.record_fallback_links(links, ctx)
    urls = links.filter_map do |link|
      uri = URI.parse(link.to_s)
      link if uri.is_a?(URI::HTTP) && uri.host && !uri.userinfo
    rescue URI::InvalidURIError
      nil
    end.uniq
    ctx[:record_search_fallback_links]&.call(urls) unless urls.empty?
    urls
  end

  # Telegram documents sendMediaGroup as an all-at-once operation. Treat its
  # acknowledgement as authoritative only when it contains exactly one valid,
  # distinct positive Integer message id per requested item. A short, sparse,
  # malformed, or duplicate response is ambiguous: persisting a subset or
  # exposing the remaining URLs as retryable could duplicate media that
  # Telegram actually accepted.
  def self.media_group_entries(response, expected_count:)
    result = if response.is_a?(Hash)
               response['result'] || response[:result]
             else
               response
             end
    messages = Array(result)
    return [] unless messages.size == expected_count

    ids = messages.map { |message| telegram_message_id(message) }
    return [] if ids.any?(&:nil?) || ids.uniq.size != expected_count

    messages.each_with_index.map { |message, index| [index, message] }
  end

  def self.telegram_message?(response)
    !telegram_message_id(response).nil?
  end

  def self.telegram_message_id(response)
    return nil unless response
    return positive_message_id(response.message_id) if response.respond_to?(:message_id)
    return nil unless response.is_a?(Hash)
    direct = response['message_id'] || response[:message_id]
    return positive_message_id(direct) unless direct.nil?

    nested = response['result'] || response[:result]
    return positive_message_id(nested.message_id) if nested.respond_to?(:message_id)
    return nil unless nested.is_a?(Hash)
    positive_message_id(nested['message_id'] || nested[:message_id])
  end

  def self.positive_message_id(value)
    value if value.is_a?(Integer) && value.positive?
  end

  # persist_bot_reply deliberately absorbs DB errors and returns nil. Reconcile
  # once by message id, then retry the DB write at most once. Telegram already
  # accepted the media, so this helper must never resend it.
  def self.persist_media_reply(chat_id:, body:, response:, message_thread_id: nil)
    persist_args = { chat_id: chat_id, body: body, response: response,
                     message_thread_id: message_thread_id }
    record = Message.persist_bot_reply(**persist_args)
    return true if record

    message_id = telegram_message_id(response)
    return false unless message_id
    return true if persisted_message?(chat_id, message_id)

    record = Message.persist_bot_reply(**persist_args)
    !!record || persisted_message?(chat_id, message_id)
  rescue => e
    safe = Agent::ErrorReporter.sanitize(e.message)
    LOGGER.warn "[chat=#{chat_id}] google_search persistence reconciliation failed: #{e.class}: #{safe}"
    false
  end

  def self.persisted_message?(chat_id, message_id)
    Message.where(chat_id: chat_id, role: 'bot', message_id: message_id).exists?
  end

  def self.delivery_status(requested:, accepted:, persisted:, ambiguous: 0)
    return 'sent_untracked' if ambiguous.positive?
    return 'failed' if accepted.zero?
    return 'sent_untracked' if persisted < accepted
    accepted == requested ? 'sent' : 'partial'
  end

  def self.delivery_result(status:, kind:, requested:, accepted:, persisted:, rejected: 0, ambiguous: 0,
                           detail: nil, links: [])
    label = kind == :gif ? 'GIF' : 'фото'
    summary = case status
              when 'sent' then "Доставлено и сохранено #{accepted} #{label}"
              when 'sent_untracked'
                if accepted.zero?
                  "Подтверждение Telegram неоднозначно для #{ambiguous} из #{requested} #{label}; доставка неизвестна, не отправляй их повторно"
                else
                  "Telegram подтвердил #{accepted}, локально сохранено #{persisted}, " \
                  "неоднозначно #{ambiguous}, отклонено #{rejected} из #{requested} #{label}; " \
                  'не отправляй их повторно, если они подтверждены или неоднозначны'
                end
              when 'partial' then "Частичная доставка: Telegram принял #{accepted} из #{requested} #{label}"
              else "Медиа НЕ ОТПРАВЛЕНО (0 из #{requested} #{label})"
              end
    parts = ["[media_delivery status=#{status} kind=#{kind} sent_count=#{accepted} accepted_count=#{accepted} " \
             "persisted_count=#{persisted} rejected_count=#{rejected} ambiguous_count=#{ambiguous} " \
             "requested_count=#{requested}]",
             summary]
    parts << detail unless detail.to_s.empty?
    unless links.empty?
      parts << 'Резервные URL (это ссылки на медиа, которые НЕ были отправлены в чат):'
      parts.concat(links)
    end
    parts.join("\n")
  end

  def self.cleanup_downloads(downloads)
    Array(downloads).each do |download|
      tmp = download[:tmp]
      begin
        tmp.close
      rescue => e
        LOGGER.warn "google_search tempfile close failed: #{e.class}: #{Agent::ErrorReporter.sanitize(e.message)}"
      end
      begin
        tmp.unlink
      rescue => e
        LOGGER.warn "google_search tempfile unlink failed: #{e.class}: #{Agent::ErrorReporter.sanitize(e.message)}"
      end
    end
  end

  def self.delivery_error_detail(error)
    if error.message.include?('IMAGE_PROCESS_FAILED')
      'Telegram отклонил медиа с ошибкой IMAGE_PROCESS_FAILED; оно не было отправлено'
    else
      "Ошибка доставки в Telegram: #{Agent::ErrorReporter.sanitize(error.message)}"
    end
  end

  # A media-group transport exception can happen after Telegram accepted the
  # request, so unknown/timeout/reset/EOF failures are ambiguous by default.
  # Only an explicit Telegram client rejection is safe to call not-delivered
  # and to accompany with retryable source URLs.
  def self.definite_telegram_rejection?(error)
    message = error.message.to_s
    return true if message.match?(/IMAGE_PROCESS_FAILED|\bBad Request\b/i)
    return false unless error.respond_to?(:error_code)

    code = error.error_code.to_i
    code.between?(400, 499) && ![408, 409, 425, 429].include?(code)
  end

  def self.log_send_failure(error, ctx)
    level = error.message.include?('IMAGE_PROCESS_FAILED') ? :warn : :error
    safe = Agent::ErrorReporter.sanitize(error.message)
    LOGGER.public_send(level, "[chat=#{ctx[:chat_id]}] google_search send failed: #{safe}")
  end
end

Agent::ToolRegistry.register(
  name: 'google_search', effect: :external_read,
  parallel_key: ->(args) { args['query'].to_s.strip.downcase.presence if args['media_type'] == 'text' },
  description: 'Ищет в интернете. Для текстовых запросов возвращает несколько результатов с заголовком, сниппетом и ссылкой. Для изображений — находит и отправляет их прямо в чат. Используй для поиска существующих изображений, мемов и фото. При поиске фото сохраняй все имена и отличительные признаки объекта на языке запроса пользователя, без перевода и подмены.',
  parameters: {
    'query'      => { type: 'string', description: 'Поисковый запрос (без слов "найди", "картинка" — пиши только суть)' },
    'news' => { type: 'boolean', optional: true, description: 'Для текущих событий укажи true: искать отдельные статьи в новостном индексе.' },
    'freshness' => { type: 'string', optional: true, enum: %w[pd pw pm py], description: 'Для актуальных текстовых запросов ограничь возраст страниц: день pd, неделя pw, месяц pm, год py.' },
    'reference_count' => { type: 'integer', optional: true, description: 'Количество нужных референсов (по умолчанию 1, максимум 4).' },
    'media_type' => { type: 'string', enum: %w[text photo gif reference],
                      description: 'text: текстовые результаты со ссылками. photo: найти и отправить картинки/мемы/фото в чат. gif: найти и отправить гифки/анимации в чат. reference: найти картинки для генерации или правки, вернуть ID для generate_image, без отправки фото в чат. Для поиска и использования в одном запросе предпочитай reference, если пользователь не попросил показать сами найденные фото.' }
  },
  handler: ->(args, ctx) {
    query      = args['query']
    media_type = args['media_type']

    case media_type
    when 'text'
      results = if WebSearch.enabled?
        provider = WebSearch::Provider.new(api_key: WebSearch.api_key)
        options = args['freshness'] ? { freshness: args['freshness'] } : {}
        deadline = WebSearch.now + WebSearch::Provider::MAX_SECONDS
        kind = args['news'] == true ? :news : :web
        response = provider.search(query, kind: kind, deadline: deadline, **options)
        if kind == :news && %i[invalid empty].include?(response.status)
          response = provider.search(query, kind: :web, deadline: deadline, **options)
        end
        next 'Веб-поиск сейчас недоступен.' unless %i[ok empty].include?(response.status)
        response.sources.map { |r| { title: r[:title], snippet: r[:excerpt], link: r[:url] } }
      else
        Gogolmogol.new(query, media_type: 'text').search_results(limit: 3)
      end
      next 'Ничего не найдено' if results.empty?
      if ctx[:record_text_search]
        ctx[:record_text_search].call(query, results)
      end
      Agent::Tools::GoogleSearch.format_text_results(results)
    when 'reference'
      Agent::Tools::GoogleSearch.find_references(query, count: args.fetch('reference_count', 1), ctx: ctx)
    when 'photo'
      posting_references = ctx[:record_search_photo_ids].present?
      if WebSearch.enabled? || posting_references
        deadline = WebSearch.now + WebSearch::Provider::MAX_SECONDS
        links = Agent::Tools::GoogleSearch.photo_candidate_links(query, deadline: deadline)
        next 'Поиск фото сейчас недоступен.' unless links
        count = args.fetch('reference_count', 1) if posting_references
        if posting_references && !(count.is_a?(Integer) && count.between?(1, WebSearch::MAX_IMAGE_REFERENCES))
          next 'Укажи допустимое количество референсов.'
        end
        fetcher = WebSearch::PublicFetch.new
        downloads = []
        links.first(WebSearch::MAX_IMAGE_REFERENCES).each do |url|
          download = fetcher.image(url, deadline: deadline)
          next unless download

          downloads << download
          break if count && downloads.size == count
        end
        if posting_references && downloads.size != count
          Agent::Tools::GoogleSearch.cleanup_downloads(downloads)
          next 'Не удалось получить все фото, которые нужны для этой генерации.'
        end
        ctx = ctx.merge(single_photo: true, persist_search_url: false)
      else
        downloads = Gogolmogol.new(query, media_type: 'photo').download_results(limit: 4)
      end
      Agent::Tools::GoogleSearch.send_media(downloads, kind: :photo, ctx: ctx)
    when 'gif'
      if WebSearch.enabled?
        deadline = WebSearch.now + 16
        sources = Gogolmogol.new(query, media_type: 'gif').search_results(limit: 4, deadline: deadline)
        fetcher = WebSearch::PublicFetch.new
        downloads = sources.filter_map do |source|
          next if WebSearch.now >= deadline
          image = fetcher.image(source[:link], deadline: deadline)
          next unless image
          next image if image[:mime] == 'image/gif'
          Agent::Tools::GoogleSearch.cleanup_downloads([image])
          nil
        end
        ctx = ctx.merge(persist_search_url: false)
      else
        downloads = Gogolmogol.new(query, media_type: 'gif').download_results(limit: 4)
      end
      Agent::Tools::GoogleSearch.send_media(downloads, kind: :gif, ctx: ctx)
    else
      "Ошибка: неизвестный media_type=#{media_type.inspect}, допустимы text|photo|gif|reference"
    end
  }
)
