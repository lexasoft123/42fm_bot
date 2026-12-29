require_relative 'telegram_job_status'

class BackgroundTask < ActiveRecord::Base
  # A terminal task result is known, but its parent failure + notification
  # record could not be committed atomically. TaskRunner must retry this state
  # transition without consuming the provider/poll attempt budget or notifying
  # the chat with a generic infrastructure error.
  NotificationTransitionPending = Class.new(StandardError)

  # Project only fixed reasons, never provider text or result payloads.
  IMAGE_FAILURE_REASON = Arel.sql(<<~SQL.squish)
    CASE WHEN task_type = 'image_generate' AND status = 'failed' AND json_valid(result)
      THEN CASE json_extract(result, '$.failure_reason')
        WHEN 'payment_required' THEN 'payment_required'
        WHEN 'moderation' THEN 'moderation'
      END END AS image_failure_reason
  SQL

  LIFECYCLE_PHASES = %w[queued processing retrying delivering persisting_delivery completed failed cancelled].freeze
  DELIVERY_STATUSES = %w[unknown pending delivered failed].freeze
  AGENT_MEDIA_TYPES = %w[image_generate video_generate suno_generate suno_add_vocals suno_cover_audio
                         suno_cover_art suno_wav_convert suno_separate_vocals].freeze

  scope :pending, -> { where(status: 'pending') }

  def self.enqueue_agent_media!(context, task_type:, max_attempts:, params:, song_request_key: nil, image_reference_key: nil, video_request_key: nil)
    origin = context[:message_id]
    if context[:user_initiated] && origin.is_a?(Integer) && origin.positive?
      params = params.merge(origin_message_id: origin)
    end
    keys = { song_request_key: song_request_key, image_reference_key: image_reference_key, video_request_key: video_request_key }.compact
    attributes = { task_type: task_type, max_attempts: max_attempts }
    if (queue = context[:media_queue])
      return queue.enqueue(context, task_type, params) do |extra|
        insert_agent_media!(context, params, attributes.merge(extra), keys)
      end
    end
    insert_agent_media!(context, params, attributes, keys)
  end

  def self.insert_agent_media!(context, params, attributes, keys)
    attributes[:params] = params.to_json
    if context[:telegram_job_status] && params[:origin_message_id]
      attributes[:telegram_job_status_id] = context[:telegram_job_status].call.id
    elsif attributes[:task_type] == 'image_generate' && params[:origin_message_id]
      attributes[:telegram_status_message_id] = 0
    end
    if keys.any?
      return find_or_create_by!(chat_id: context[:chat_id], **keys) do |row|
        row.assign_attributes(attributes)
      end
    end
    create!(**attributes, chat_id: context[:chat_id])
  end

  def self.agent_media_for_message(chat_id, message_id)
    where(chat_id: chat_id, task_type: AGENT_MEDIA_TYPES)
      .where("CASE WHEN json_valid(params) THEN json_extract(params, '$.origin_message_id') END = ?", message_id)
      .order(:id)
  end

  def params_hash
    @params_hash ||= JSON.parse(params || '{}')
  end

  def result_hash
    @result_hash ||= JSON.parse(result || '{}')
  end

  def mark_done!(result_data = nil, delivery_status: nil, **result_keywords)
    result_data = result_keywords if result_data.nil?
    result_data = result_data.merge(result_keywords) if result_data.is_a?(Hash) && !result_keywords.empty?
    result_data ||= {}
    delivery_status ||= self.delivery_status == 'delivered' ? 'delivered' : 'unknown'
    attrs = {
      status: 'done', lifecycle_phase: 'completed',
      delivery_status: normalized_delivery(delivery_status), result: result_data.to_json
    }
    update!(attrs)
  end

  def mark_failed!(reason = nil, delivery_status: nil)
    delivery_status ||= self.delivery_status == 'delivered' ? 'delivered' : 'unknown'
    attrs = {
      status: 'failed', lifecycle_phase: 'failed',
      delivery_status: normalized_delivery(delivery_status), result: { error: reason }.to_json
    }
    attrs[:params] = params_hash.except('reference_images').to_json if image_reference_key
    update!(attrs)
  end

  def increment_attempts!
    update!(attempts: attempts + 1)
  end

  def mark_processing!(delivery_status: nil)
    update_lifecycle!('processing', delivery_status: delivery_status)
  end

  # The only transition that races with user cancellation. A stale row loaded
  # by TaskRunner cannot claim a task after cancellation has won.
  def claim_start!
    now = Time.now
    self.class.where(id: id, status: 'pending', lifecycle_phase: 'queued')
      .update_all(lifecycle_phase: 'processing', updated_at: now).positive?
  end

  def cancel_before_start!
    now = Time.now
    attrs = { status: 'cancelled', lifecycle_phase: 'cancelled', updated_at: now }
    attrs[:params] = params_hash.except('reference_images').to_json if image_reference_key
    self.class.where(id: id, task_type: 'image_generate', status: 'pending', lifecycle_phase: 'queued')
      .update_all(attrs).positive?
  end

  def mark_delivering!
    update_lifecycle!('delivering', delivery_status: 'pending')
  end

  def mark_persisting_delivery!
    update_lifecycle!('persisting_delivery', delivery_status: 'delivered')
  end

  def mark_retrying!(delivery_status: nil, **attributes)
    attributes[:lifecycle_phase] = 'retrying'
    attributes[:retry_count] = retry_count.to_i + 1
    attributes[:delivery_status] = normalized_delivery(delivery_status) if delivery_status
    update!(attributes)
  end

  def update_lifecycle!(phase, delivery_status: nil, **attributes)
    phase = phase.to_s
    raise ArgumentError, "invalid lifecycle phase: #{phase}" unless LIFECYCLE_PHASES.include?(phase)

    attributes[:lifecycle_phase] = phase
    attributes[:delivery_status] = normalized_delivery(delivery_status) if delivery_status
    update!(attributes)
  end

  def timed_out?
    attempts >= max_attempts
  end

  private

  def normalized_delivery(value)
    value = value.to_s
    raise ArgumentError, "invalid delivery status: #{value}" unless DELIVERY_STATUSES.include?(value)
    value
  end
end
