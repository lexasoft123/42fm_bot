# Canonical Russian wording of the genre-language rule shared by every
# Suno-bound agent tool (compose_song, add_vocals, cover_audio).
#
# Shared so that a rewording in one place can't quietly drift from the
# other call sites — agents that consult multiple tool descriptions
# should see consistent advice.
#
# Filename has a leading underscore so the Dir glob in
# lib/message_responder.rb auto-loads this file before any tool that
# references the constant (Ruby string-sorts `_` < `a`).
#
# The lyrics_prompt template in config/settings.common.yml carries the
# same rule but in the YAML world — kept word-for-word in sync with this
# constant by test/suno_language_policy_test.rb regression greps.
require_relative '../../suno_client' # SunoToolModel / SUNO_MODEL_PARAM below
require_relative '../../suno_voice'

SUNO_VOCAL_GENDER_PARAM = {
  type: 'string', optional: true, enum: %w[m f],
  description: 'Если пользователь явно задал один голос, обязательно передай m для мужского или f для женского, даже если голос уже описан в стиле. Не угадывай по жанру. Для инструментала, дуэта и смены голосов пропусти поле.'
}.freeze

SUNO_LANGUAGE_RULE_RU = <<~RULE.freeze
  ЯЗЫК ТЕКСТА — по жанру, а не по языку запроса: русско-говорящие жанры (частушка, шансон, бардовская, советский рок/панк/эстрада) → русский; остальные (rock, metal, pop, surf rock, blues, jazz, hip-hop, country, electronic, punk, folk и т.д.) → английский по умолчанию, даже если запрос пользователя на русском. Section markers ([Verse], [Chorus] и т.д.) и короткие указания исполнения ВСЕГДА на английском в квадратных скобках. В круглых скобках только слова для подпевки. Если пользователь явно требует другой язык ("сделай рэп НА РУССКОМ") — слушайся override'а.
RULE

# Shared description for the `negative_tags` parameter on every Suno-bound
# agent tool (compose_song, add_vocals, cover_audio). Centralised for the
# same reason as the language rule above — three tool files used to
# carry near-duplicate wording with drift. Suno's `negativeTags` field is
# applied AFTER positives, so use it instead of inline "no X / without Y"
# inside `tags`/`style` (which Suno parses as positive descriptors).
SUNO_NEGATIVE_TAGS_DESC = 'Опционально: чего НЕ хотим в стиле/вокале, через запятую на английском (e.g. "female vocals, acoustic guitar, slow tempo"). Поле Suno `negativeTags` — обрабатывается ПОСЛЕ позитивных тегов. Пустая строка если не нужно. Не дублируй в `tags`/`style`.'.freeze

# Shared `model` parameter for the Suno generation tools (compose_song,
# add_vocals, cover_audio). Optional, so the model never has to pick one; the
# enum is read from settings at definition time (`suno.models` + default) —
# Settings isn't loaded when the tools are required. The rescue keeps a
# schema build from failing where settings carry no `suno` group (tests):
# build_properties then just omits the enum.
SUNO_MODEL_PARAM = {
  type: 'string', optional: true,
  enum_source: -> { (SunoClient.allowed_models rescue nil) },
  description: 'Модель Suno. Без явной просьбы оставь пустой. По умолчанию V6_1_WILD (6.1 Wild, больше различий между мелодиями). Для обычной 6.1 выбери V6_1. Прежние версии по запросу: 6 Wild — V6_WILD, обычная 6 — V6, 5.5 — V5_5.',
}.freeze

SUNO_MAX_MODE_PARAM = {
  type: 'boolean', optional: true,
  description: 'Только по явной просьбе включить Max Mode. Стабильнее вокал и стиль, цена вдвое выше. По умолчанию выключен. Для V5_5 недоступен.',
}.freeze

# Validates a tool call's `model` in the listen loop, before any task exists:
# returns [model_or_nil, error_or_nil]. The agent-supplied value must be
# checked HERE — SunoClient#resolve_model only falls back to the default at
# submit time, after the tool already told the agent "queued", so "на v5"
# (V5 isn't allowed) would silently run on the default. On a miss the error
# lists the allowed models so the agent can correct itself in the same turn.
# `inherited` is a model copied from an earlier task (retry_of_task_id): a
# value no longer allowed there just means the default, not an error.
module SunoToolModel
  module_function

  def resolve(requested, inherited: nil, max_mode: false)
    model, error = resolve_model(requested, inherited)
    return [model, error] if error || !max_mode

    effective = model || Settings.suno['model'] || SunoClient::DEFAULT_MODEL
    return [effective, nil] if SunoClient::MAX_MODE_MODELS.include?(effective)

    [nil, "Max Mode недоступен на #{effective}. Уточни у пользователя, сменить модель или отключить Max Mode."]
  end

  def resolve_model(requested, inherited)
    req = requested.to_s.strip
    if req.empty?
      return [nil, nil] if inherited.to_s.strip.empty?
      return [SunoClient.match_model(inherited), nil]
    end
    match = SunoClient.match_model(req)
    return [match, nil] if match
    [nil, "Модели Suno #{req.inspect} нет. Доступные: #{SunoClient.allowed_models.join(', ')}. " \
          'Вызови инструмент ещё раз с одной из них — или без model, тогда будет модель по умолчанию. ' \
          'Если пользователь просил недоступную версию — скажи ему об этом.']
  end

  # Suffix for a rate-limited deferred intent so the later (cron) call keeps
  # the model the user asked for.
  def intent_suffix(model, max_mode: false)
    return '' unless model

    max_mode ? " (model=#{model}, max_mode=true)" : " (model=#{model})"
  end
end
