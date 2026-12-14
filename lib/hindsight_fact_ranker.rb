require 'set'

# Reorder only live, fingerprint-checked Hindsight hits. No extra DB or model call.
module HindsightFactRanker
  module_function

  def words(text)
    text.downcase.tr('ё', 'е').scan(/[[:alnum:]_]+/)
  end

  def handles(text)
    text.downcase.scan(/(?<![[:alnum:]_])@([a-z0-9_]{3,})/).flatten.uniq
  end

  def rank(query, rows)
    return rows if rows.length < 2

    terms = words(query).select { |word| word.length >= 3 || word.match?(/\d/) }.uniq
    targets = handles(query)
    hits = rows.map { |row| words("#{row.topic} #{row.content}") & terms }
    frequency = hits.flatten.tally
    # Inverse document frequency within this candidate set discounts names
    # shared by nearly every hit. Explicit handles need a whole-token match.
    weights = frequency.transform_values { |n| Math.log(rows.size.fdiv(n)) }
    rows.each_index.sort_by do |index|
      lexical = hits[index].sum { |term| weights.fetch(term) }
      row = rows[index]
      entity = targets.any? && (handles("#{row.topic} #{row.content}") & targets).any? ? 3 : 0
      prior = 6.0 / (1 + index / 3.0)
      [-(prior + lexical + entity), index]
    end.map { |index| rows[index] }
  end

  # Observable reuse only. Paraphrases and causal attribution cannot be inferred.
  def visible(rows, limit)
    remaining = limit
    rows.each_with_object({}) do |row, excerpts|
      remaining -= "[#{row.topic}] ".length
      break excerpts unless remaining.positive?

      excerpts[row.id] = row.content.first(remaining)
      remaining -= row.content.length + 1
    end
  end

  def overlap(answer, known_text, excerpts)
    spans = words(answer).each_cons(3).to_set
    spans.subtract(words(known_text).each_cons(3))
    return [] if spans.empty?

    excerpts.filter_map do |id, text|
      id if words(text).each_cons(3).any? { |phrase| spans.include?(phrase) }
    end
  end
end
