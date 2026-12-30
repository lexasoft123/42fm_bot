require_relative '../../suno_arrangement'

module SunoSongBrief
  HARNESS_STYLE_DESCRIPTION = 'Готовый стиль для Suno до 1000 знаков, без имён артистов и служебных параметров. Передай все приёмы, жанр, темп, ноты и инструменты. Явный блок Style сохрани дословно. Если пропустить, стиль напишет композитор.'.freeze

  # The proposal owns creative choices. Only provider compatibility and
  # references to existing media are resolved here.
  def self.harness_brief(args, ctx)
    instrumental = args['instrumental'] == true
    timing = args.fetch('vocal_timing')
    keep_take = timing == 'fixed_backing'
    score = !keep_take && timing != 'standard'
    feedback = args['revision_feedback'].presence
    revision = feedback || args['performance_only'] || keep_take || args['revision_source_message_id']
    if revision
      reply_id = ctx[:reply_to_message_id]
      supplied_id = args['revision_source_message_id']
      if reply_id && supplied_id && reply_id != supplied_id
        return 'Указанный исходник не совпадает с сообщением, на которое ответил пользователь.'
      end
      source_id = reply_id || supplied_id
      source = source_song(ctx, source_id) if source_id
      return 'Ответь на нужную песню бота или укажи её сообщение.' unless source
      return 'Ответь на конкретный дубль для сохранения фонограммы.' if keep_take && !source['cover_source']
      return 'Передай замечания без нового текста в lyrics.' if args['lyrics'].present?
      feedback ||= ctx[:request_text]
    end

    if instrumental && (revision || score || args['vocal_gender'] || args['lyrics'].present? || args['chorus'].present?)
      return 'Для инструментала укажи standard без вокальных параметров и слов.'
    end
    return 'Для правки вокала по записи не передавай variety.' if keep_take && args['variety']
    return 'Укажи score_bars только для вокальной партитуры.' if !score && args['score_bars']
    if timing != 'standard' && (args['midi_bars'] || args['midi_bpm'])
      return 'MIDI-референс доступен только при vocal_timing=standard.'
    end
    return 'Сократи название до 80 символов.' if args['title'].to_s.length > 80
    if args['music_requirements'].to_s.length > SunoArrangement::MAX_STYLE_LENGTH || args['negative_tags'].to_s.length > 1000
      return 'Стиль и исключения должны быть не длиннее 1000 символов каждый.'
    end

    controls = args.slice(*SunoArrangement::CONTROLS, 'midi_bars', 'midi_bpm', 'max_mode')
    controls['score_cover'] = true if score
    arrangement = SunoArrangement.options(controls, instrumental: instrumental)
    requested = args['model'] || (source['submit_model'] || source['model'] if keep_take)
    requested ||= Settings.suno['model'] || SunoClient::DEFAULT_MODEL
    model, error = SunoToolModel.resolve(requested, max_mode: args['max_mode'] == true)
    return error if error
    if arrangement['midi'] && !SunoMidi::MODELS.include?(model)
      return 'MIDI поддерживают только V6_1, V6_1_WILD и V6_WILD.'
    end

    brief = args.slice('genre', 'artist', 'negative_tags', 'max_mode', 'with_cover_art', 'short_form',
                       'performance_only', 'revision_language_change', 'score_bars', 'vocal_timing').symbolize_keys
    brief.merge!(arrangement.symbolize_keys)
    brief.merge!(harness: true, model: model, instrumental: instrumental, title: args['title'].presence || source&.dig('title'),
                 topic: args['theme'], lyrics: args['lyrics'].presence, chorus: args['chorus'].presence,
                 music_requirements: args['music_requirements'].presence, explicit_style: args['music_requirements'].present?,
                 request: ctx[:request_text], prior_lyrics: source&.dig('lyrics'), revision_feedback: feedback,
                 source_style: source&.dig('tags'), cover_source: (source.fetch('cover_source') if keep_take))
    brief.compact
  rescue ArgumentError => error
    error.message
  end
end
