require_relative '../hindsight_memory'

module AgentV2
  # The current worker indexes a whole chat. Never expand a topic to that scope.
  class Memory
    def initialize(chat_id)
      @chat_id = chat_id
      @queries = []
      @sources = {}
    end

    def search(query)
      key = query.strip.downcase
      return { status: 'refine_query' } if @queries.include?(key)
      return { status: 'limit' } if @queries.size >= 2
      @queries << key

      rows = HindsightMemory.search_facts(query, chat_id: @chat_id, top_k: 5)
      return { status: 'unavailable' } unless rows
      return { status: 'no_match' } if rows.empty?

      facts = rows.map do |row|
        digest = Digest::SHA256.hexdigest(row.topic + "\0" + row.content)
        @sources[[row.id, digest]] = true
        { id: row.id, topic: row.topic[0, 120], fact: row.content[0, 900] }
      end
      { status: 'ok', facts: facts }
    end

    def current?
      @sources.empty? || (HindsightMemory.fact_search?(@chat_id) &&
        !!HindsightMemory.live_source_rows(@chat_id, @sources.keys))
    end
  end
end
