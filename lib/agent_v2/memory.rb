module AgentV2
  class Memory
    LOOKUPS = %w[knowledge_search hindsight_recall hindsight_reflect].freeze
    STALE = 'Сведения в памяти изменились. Спроси ещё раз.'.freeze

    def initialize(chat_id, sources)
      @chat_id = chat_id
      @sources = sources
    end

    def restricted?(context)
      # A bank currently covers a whole chat, including the General topic.
      (context[:forum_chat] && !(context[:harness] && context[:private_chat])) || !context[:forum_thread_id].nil?
    end

    def current?
      refs = @sources.values.flatten(1).uniq
      refs.empty? || (HindsightMemory.fact_search?(@chat_id) && !!HindsightMemory.live_source_rows(@chat_id, refs))
    end
  end
end
