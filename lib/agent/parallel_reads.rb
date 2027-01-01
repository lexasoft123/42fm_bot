require 'concurrent-ruby'
require 'json'
require 'timeout'

module Agent
  # Only audited, context-independent reads enter this executor. Workers return
  # data to their owning turn and never mutate its messages, UI or evidence.
  module ParallelReads
    PER_TURN = 2
    BATCH_SECONDS = 12
    POOL = Concurrent::ThreadPoolExecutor.new(
      min_threads: 0, max_threads: 4, max_queue: 0, synchronous: true, fallback_policy: :abort
    )
    Outcome = Data.define(:text, :evidence, :failed)
    Job = Data.define(:id, :name, :args, :handler) do
      def perform(deadline)
        evidence = nil
        context = { record_text_search: ->(query, rows) { evidence = [query, rows] }, record_page: ->(url, text) { evidence = [url, text] },
                    record_fact_search: ->(refs) { evidence = refs } }.freeze
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        remaining = [remaining, BATCH_SECONDS].min unless name == 'hindsight_recall'
        raise Timeout::Error, 'read deadline exceeded' unless remaining.positive?
        text = Timeout.timeout(remaining) { handler.call(args, context) }
        raise TypeError, 'parallel read must return text' unless text.is_a?(String)
        Outcome.new(text, evidence, ParallelReads.failed?(name, text))
      rescue StandardError => e
        Outcome.new(ErrorReporter.tool_result(source: "tool.#{name}", error: e), nil, true)
      end
    end

    module_function

    def failed?(name, text)
      (name == 'knowledge_search' && text == HindsightMemory::OFFLINE) ||
        (name == 'google_search' && ['Ничего не найдено', 'Веб-поиск сейчас недоступен.'].include?(text)) ||
        (name == 'fetch_page' && page_failed?(text)) || ErrorReporter.tool_error_result?(text)
    end

    def page_failed?(text)
      return true if text == WebSearch::PAGE_UNAVAILABLE
      result = JSON.parse(text)
      result.is_a?(Hash) && (result['status'] == 'unavailable' || %w[preview_only provider_truncated].include?(result['reason']))
    rescue JSON::ParserError, TypeError
      false
    end

    # Admission is nonblocking. Under contention the turn admits fewer reads,
    # checking Stop while waiting. Late results belong only to this private queue.
    def run(jobs, progress:, pool: POOL, seconds: BATCH_SECONDS)
      pending = jobs.dup
      active = {}
      results = {}
      completed = Queue.new
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      until pending.empty? && active.empty?
        progress.checkpoint! if progress.respond_to?(:checkpoint!)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break unless remaining.positive?
        while active.size < PER_TURN && (job = pending.first)
          begin
            pool.post(job) { |work| completed << [work.id, work.perform(deadline)] }
          rescue Concurrent::RejectedExecutionError
            break
          end
          pending.shift
          active[job.id] = job
          progress.tool_started(job.name, id: job.id) if progress.respond_to?(:tool_started)
        end
        event = completed.pop(timeout: [remaining, 0.1].min)
        next unless event
        id, result = event
        finished = active.delete(id)
        results[id] = result
        progress.tool_finished(finished.name, id: id, outcome: result.failed ? :failed : :finished) if progress.respond_to?(:tool_finished)
      end
      (pending + active.values).each do |job|
        results[job.id] = Outcome.new(ErrorReporter.tool_result(source: "tool.#{job.name}", error: Timeout::Error.new('read deadline exceeded')), nil, true)
      end
      expired = true
      results
    ensure
      active&.each_value do |job|
        progress.tool_finished(job.name, id: job.id, outcome: expired ? :failed : :cancelled) if progress.respond_to?(:tool_finished)
      end
    end
  end
end
