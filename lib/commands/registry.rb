module Commands
  # Order matters — first match wins
  REGISTRY = [
    AdminMenuOpen,
    TtsVoice,
    BoberVoice,
    OrderBlock,
    OrderRequest,
    RadioSearch,
    RadioTrack,
    Stats,
    RadioQueue,
    Weather,
    Listeners,
    RemoveTrack,
    Remaining,
    History,
    RadioTop,
    Meta,
    Help,
    KnowledgeAdd,
    KnowledgeList,
    KnowledgeDelete,
    KnowledgeReview,
    KnowledgeRestore,
    News,
    Rules,
    Quote,
    Wrapped,
    Dice,
    PhraseTop,
    TaskCancel,
    TaskQueue,
    CostReport,
    GptChat,
    FallbackReply,
  ].freeze

  CHAT_WIDE = [KnowledgeAdd, KnowledgeList, KnowledgeDelete, KnowledgeReview,
               KnowledgeRestore, Quote, Wrapped, PhraseTop].freeze

  # Most legacy matchers also accept prefixes and individual lines. An
  # explicit command must consume the whole message before it can take
  # priority over the agent. Preserve the radio block before radio orders.
  EXPLICIT_PATTERNS = {
    Stats => Stats::PATTERNS.values,
    TtsVoice => [TtsVoice::EXPLICIT],
    Dice => [/\A(?:!|бот,?\s+)кости\z/i],
    News => [/\A(?:(?:бот|жзяцля),?\s+(?:новости|чо\s+(?:там|нового))|!(?:новости|news))\z/i],
    OrderBlock => [OrderRequest::PATTERN],
    TaskCancel => [] # GptChat uses the authenticated Telegram cancellation control.
  }.freeze

  def self.registry_for(ctx)
    return REGISTRY unless ctx.harness?
    return [GptChat] unless ctx.direct_request?

    candidates = REGISTRY.take_while { |klass| klass != GptChat }.select do |klass|
      patterns = EXPLICIT_PATTERNS.fetch(klass) { [klass::PATTERN] }
      patterns.any? { |pattern| pattern.match(ctx.cmd)&.to_s == ctx.cmd }
    end
    candidates << GptChat
  end
end
