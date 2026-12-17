module SunoSongBrief
  module_function

  def rename?(request)
    request.to_s.match?(/\b(?:переименуй|назови|(?:новое|другое)\s+название|(?:придумай|измени|поменяй|смени|выбери)\s+название|rename|retitle|(?:new|different)\s+title)\b/i)
  end

  # A "record it" follow-up can carry the draft's words but omit its title.
  def draft_title(ctx, args, prompt_context)
    return unless ctx[:user_initiated] && ctx[:user]&.uid && args['lyrics'].present?
    return if rename?(ctx[:original_request_text] || ctx[:request_text])

    rows = JSON.parse(prompt_context)
    draft = rows.reverse.find do |row|
      row['role'] == 'bot' && (!ctx[:reply_to_message_id] || row['id'] == ctx[:reply_to_message_id])
    end
    return unless draft && draft['id']

    opening = SunoGuide.sung_lines(args['lyrics'].to_s).first(2)
    return if opening.empty?

    rows.reverse_each do |row|
      next unless row['id'].to_i < draft['id'].to_i && row['role'] == 'user' && row.dig('who', 'uid') == ctx[:user].uid && !row['fwd']

      title = row['msg'].to_s[/\b(?:песню|трек|назови|под названием|song|track|titled)\s+[«“"]([^»”"\n]{1,80})[»”"]/i, 1]
      next unless title

      _, heading, words = draft['msg'].to_s.partition(/^\*\*[«“"]?#{Regexp.escape(title)}[»”"]?\*\*[ \t]*$/)
      return title if heading.present? && SunoGuide.sung_lines(words).first(2) == opening
    end
    nil
  end
end
