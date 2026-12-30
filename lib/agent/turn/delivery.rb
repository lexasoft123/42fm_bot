require_relative '../telegram_delivery'

module Agent
  class Turn
    private

    def queued_job_acknowledgement?(clause, job_ids)
      text = clause.strip.gsub(/\A[*_`]+|[*_`]+\z/, '')
      id = explicit_task_id(text)
      return false if id && !job_ids.include?(id)

      text.match?(/\A(?:задач|картинк|изображени|видео|трек|генераци|песн|кав[её]р|поиск|ревизи)\p{L}*(?:\s+[^,;]+)?\s+в очеред\p{L}*[.!?]*\z/i) ||
        text.match?(/\A(?:поставил[аи]? в очередь|пришлю ответ отдельно)(?:\s*\(задача #\d+\))?[.!?]*\z/i)
    end

    include TelegramDelivery
  end
end
