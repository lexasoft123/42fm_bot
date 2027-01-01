require 'concurrent-ruby'
require 'timeout'

# One retry allowance per interactive turn. Each provider attempt gets a
# fresh deadline, which ends before any tool handler can run.
class GptFirstAnswer
  class Expired < Timeout::Error; end
  # Transport and Telegram callbacks can rescue StandardError mid-request.
  class Interrupt < Exception; end
  private_constant :Interrupt

  def initialize(&on_retry)
    @seconds = Settings.chat_gpt.fetch('first_answer_timeout_seconds', 45)
    @on_retry = on_retry
  end

  def action!
    @on_retry = nil
  end

  def retry!
    callback = @on_retry
    @on_retry = nil
    callback && callback.call
  end

  def measure(tag, retrying:)
    @start = now
    @stats = { retry: retrying, fragments: 0 }
    @stream = nil
    gate = Mutex.new
    armed = @seconds.positive?
    @disarm = -> { gate.synchronize { armed = false } }
    owner = Thread.current
    Thread.handle_interrupt(Interrupt => :never) do
      timer = Concurrent::ScheduledTask.execute(@seconds) do
        gate.synchronize { owner.raise Interrupt if armed }
      end if armed
      Thread.handle_interrupt(Interrupt => :immediate) do
        result = yield
        finish_waiting unless @stats[:first_output_ms]
        @stats[:outcome] = :returned
        result
      end
    ensure
      @disarm.call
      timer&.cancel
    end
  rescue Interrupt
    @stats[:outcome] = :first_answer_timeout
    raise Expired, 'first answer timeout'
  ensure
    @stats[:outcome] ||= :interrupted
    @stats[:elapsed_ms] = elapsed
    @stats[:reasoning_chars] = @stream&.reasoning_chars || 0
    LOGGER.info "#{tag} STREAM #{@stats.to_json}"
    @stream = @disarm = nil
  end

  def fragment(stream)
    @stream = stream
    @stats[:fragments] += 1
    @stats[:first_fragment_ms] ||= elapsed
    @stats[:last_fragment_ms] = elapsed
    return if @stats[:first_output_ms] || !stream.output_kind

    finish_waiting
    @stats[:first_output_ms] = elapsed
    @stats[:output] = stream.output_kind
  end

  private

  def finish_waiting
    @disarm.call
    raise Interrupt if @seconds.positive? && now - @start >= @seconds
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def elapsed = ((now - @start) * 1000).round
end
