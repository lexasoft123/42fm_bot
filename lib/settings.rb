require 'yaml'

module Settings
  extend self

  REQUIRED_KEYS = %w[telegram auth proxy chat_gpt voice_messages aws translator logging].freeze

  @_settings = {}
  attr_reader :_settings

  def load!(filename)
    common_file = filename.sub(/\.yml$/, '.common.yml')
    common = File.exist?(common_file) ? YAML.load_file(common_file) || {} : {}
    override = File.exist?(filename) ? YAML.load_file(filename) || {} : {}

    data = deep_merge(common, override)

    missing = REQUIRED_KEYS - data.keys
    raise "Missing required settings keys: #{missing.join(', ')}" unless missing.empty?
    budget = data['chat_gpt'].fetch('agent_v2_history_chars', 3200)
    raise 'chat_gpt.agent_v2_history_chars must be a nonnegative integer' unless budget.is_a?(Integer) && budget >= 0
    data['chat_gpt']['agent_v2_history_chars'] = budget
    seconds = data['chat_gpt'].fetch('first_answer_timeout_seconds', 45)
    unless seconds.is_a?(Numeric) && seconds.finite? && seconds.between?(0, 300)
      raise 'chat_gpt.first_answer_timeout_seconds must be a number from 0 to 300'
    end
    personality = data['chat_gpt']['harness_personality']
    raise 'chat_gpt.harness_personality must be a string' unless personality.nil? || personality.is_a?(String)

    provider = data.dig('chat_gpt', 'providers', 'refuseless')
    if provider
      key = ENV['REFUSELESS_API_KEY'].to_s.strip
      key = local_refuseless_key(filename) if key.empty?
      provider['api_key'] = key unless key.empty?
    end
    @_settings = OpenStruct.new(data)
  end

  def method_missing(name, *args, &block)
    @_settings.send(name) ||
    fail(NoMethodError, "unknown configuration #{name}", caller)
  end

  def respond_to_missing?(name, include_private = false)
    @_settings.respond_to?(name) || super
  end

  private

  # Compose injects this key. For standalone Ruby entry points read only the
  # literal assignment, without sourcing the rest of the developer's .env.
  def local_refuseless_key(filename)
    path = File.expand_path('../.env', File.dirname(filename))
    return '' unless File.file?(path)

    File.foreach(path) do |line|
      match = line.match(/\A\s*(?:export\s+)?REFUSELESS_API_KEY\s*=\s*(["']?)([^\s"'#]+)\1\s*(?:#.*)?\z/)
      return match[2] if match
    end
    ''
  end

  def deep_merge(base, override)
    base.merge(override) do |_key, old_val, new_val|
      if old_val.is_a?(Hash) && new_val.is_a?(Hash)
        deep_merge(old_val, new_val)
      else
        new_val
      end
    end
  end
end
