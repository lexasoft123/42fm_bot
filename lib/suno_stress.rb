require 'json'
require 'sqlite3'
require 'zlib'

module SunoStress
  DATABASE = File.expand_path('../config/ruaccent/stress.sqlite3', __dir__)
  ACUTE = "\u0301"
  WORD = /\b[а-яёА-ЯЁ\u0301]+\b/

  # Only repair marked words. RUAccent homographs are omitted at build time.
  def self.correct(lyrics, chorus: nil)
    return lyrics unless lyrics.include?(ACUTE)

    pattern = Regexp.union([chorus.presence, /\[[^\]\n]*\]|\([^)\n]*\)/, WORD].compact)
    keys = lyrics.scan(WORD).filter_map { |word| word.delete(ACUTE).downcase if word.include?(ACUTE) }
    offsets = {}
    SQLite3::Database.open(DATABASE, readonly: true) do |db|
      keys.uniq.group_by { |key| key[0, 4] }.each do |prefix, words|
        data = db.get_first_value('SELECT forms FROM stress WHERE prefix = ?', [prefix])
        next unless data

        forms = JSON.parse(Zlib::Inflate.inflate(data))
        words.each { |key| offsets[key] = forms[key.delete_prefix(prefix)] }
      end
    end

    lyrics.gsub(pattern) do |word|
      next word if word == chorus || !word.include?(ACUTE) || word.start_with?('[', '(')

      base = word.delete(ACUTE)
      offset = offsets[base.downcase]
      offset ? base.insert(offset, ACUTE) : word
    end
  end
end
