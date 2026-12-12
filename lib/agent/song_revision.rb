module Agent
  module SongRevision
    module_function

    SAME_LYRICS = /(?:\b(?:тот\s+же|прежний|исходный)\s+текст\b|\b(?:те(?:ми)?\s+же|прежни(?:е|ми))\s+слов(?:а|ами)\b|\bтекст\s+(?:тот\s+же|без\s+изменений)\b|\bsame\s+lyrics\b)/i
    REVISION = /\A(?:бот[,!]?\s+)?(?:(?:давай|пожалуйста)[, ]+)?(?:сделай|запиши|сгенерируй|создай|спой|перепой|переделай)\s+(?:(?:ещ[её]|одну|более|новую|другую|эту|новый|другой)\s+){0,4}(?:версию|вариант|песню|трек)\b/i
    CONFIRM = /\A(?:бот[,!]?\s+)?(?:да[, ]+)?(?:запускай|подтверждаю)[.!\s]*\z/i
    OFFER = 'Сгенерировать новую версию с теми же словами и указанными изменениями музыки? Ответь «запускай».'.freeze
    MUSICAL_CHANGE = /(?:мажор|минор|тональност|тональн|темп|быстрее|медленнее|веселее|грустнее|бодрее)/i
    OPT_OUT = /(?:не\s+(?:надо|нужно|запускай|генерируй|создавай|делай)|ничего\s+не|do not|don't)/i

    def lookup(ctx, text, offer_only: false)
      return unless ctx[:reply_to_message_id] && ctx[:user]&.uid
      request = text.to_s.strip
      return if request.match?(OPT_OUT)
      confirmation = request.match?(CONFIRM)
      return unless (offer_only && request.match?(MUSICAL_CHANGE)) || confirmation || (request.match?(REVISION) && request.match?(SAME_LYRICS))

      rows = Message.where(chat_id: ctx[:chat_id])
      scoped = ctx[:forum_chat] || !ctx[:forum_thread_id].nil?
      rows = rows.where(message_thread_id: ctx[:forum_thread_id]) if scoped
      target = rows.find_by(message_id: ctx[:reply_to_message_id], role: 'bot')
      return unless target
      if confirmation
        return unless target.body.to_s == OFFER
        offer_id = target.message_id
        brief = rows.find_by(message_id: target.reply_to_message_id, role: 'user', user_uid: ctx[:user].uid)
        return unless brief && brief.body.to_s.match?(MUSICAL_CHANGE) && !brief.body.to_s.match?(OPT_OUT)
        request = brief.body
        target = rows.find_by(message_id: brief.reply_to_message_id, role: 'bot')
        return unless target
      end

      songs = BackgroundTask.where(chat_id: ctx[:chat_id], task_type: 'suno_generate', status: 'done')
      source = songs.find_by(external_id: target.bg_task_external_id) if target.bg_task_external_id.present?
      if !source && target.reply_to_message_id
        audio = rows.find_by(role: 'bot', message_id: target.reply_to_message_id)
        source = songs.find_by(external_id: audio.bg_task_external_id) if audio&.bg_task_external_id.present?
        # Generation receipts reply to the user request that created the job.
        if !source && rows.exists?(role: 'user', message_id: target.reply_to_message_id)
          candidates = BackgroundTask.agent_media_for_message(ctx[:chat_id], target.reply_to_message_id)
                                     .merge(songs).limit(2).to_a
          source = candidates.first if candidates.one?
        end
      end
      return unless source && (!scoped || source.params_hash['forum_thread_id'] == ctx[:forum_thread_id])
      lyrics = source.params_hash['lyrics'].presence
      { request: request, lyrics: lyrics, offer_id: offer_id } if lyrics
    end
  end
end
