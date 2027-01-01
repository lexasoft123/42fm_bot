require 'json'

module WebSearch
  # Read document fields only. Hydration payloads can also contain user
  # records, credentials, recommendations and unrelated cached requests.
  module EmbeddedContent
    module_function

    def extract(scripts)
      hydration, other = scripts.partition { |s| %w[__NEXT_DATA__ __NUXT_DATA__].include?(s['id']) }
      (hydration + other).each do |script|
        next if script['src']
        source = script.content.strip
        case script['id']
        when '__NEXT_DATA__'
          data = JSON.parse(source)
          next unless data.is_a?(Hash) && data['props'].is_a?(Hash)
          props = data['props']['pageProps']
          next unless props.is_a?(Hash)
          text = article(props, page: true) || apollo(props['apolloState'] || props['__APOLLO_STATE__'])
        when '__NUXT_DATA__'
          text = nuxt(JSON.parse(source))
        else
          next unless [nil, '', 'module', 'application/javascript', 'text/javascript', 'application/json'].include?(script['type'])
          json = script['type'] == 'application/json'
          data = json ? JSON.parse(source) : assignment(source)
          text = article(data) || apollo(data) || (!json && entries(data))
        end
        return text if text
      rescue JSON::ParserError, TypeError
        next
      end
      nil
    end

    # Find a literal declaration at a statement boundary, also inside a
    # callback. Skip quoted code and stop at ambiguous JS syntax. Only
    # JSON.parse consumes the value, never a JS interpreter.
    def assignment(source)
      statement = 0
      quote = start = nil
      escaped = false
      source.each_byte.with_index do |byte, i|
        if escaped
          escaped = false
        elsif quote
          escaped = byte == '\\'.ord
          quote = nil if byte == quote
        elsif byte == '"'.ord || byte == "'".ord || byte == '`'.ord
          quote = byte
        elsif byte == '/'.ord
          return # comments, division and regexp literals require a JS parser
        elsif start
          return JSON.parse(source.byteslice(start...i)) if byte == ';'.ord
        elsif byte == '{'.ord || byte == ';'.ord || byte == 10
          statement = i + 1
        elsif byte == '='.ord && statement
          name = source.byteslice(statement...i).strip
          if %w[window.__APOLLO_STATE__ window.__INITIAL_STATE__].include?(name) ||
             [%w[var data], %w[let data], %w[const data]].include?(name.split)
            start = i + 1
          end
          statement = nil
        end
      end
      JSON.parse(source.byteslice(start..)) if start
    end

    def article(data, page: false)
      return unless data.is_a?(Hash)
      record = data['article'] || data['post'] || data
      return unless record.is_a?(Hash)
      body = record['articleBody']
      if !record.equal?(data) || (page && record['title'].is_a?(String)) || %w[Post Article BlogPost].include?(record['__typename'])
        body ||= record['body'] || record['content'] || record['text']
      end
      return unless body.is_a?(String)
      return if serialized?(body.strip)
      Page.plain_text(body)
    end

    def serialized?(text)
      return true if text.start_with?('{') && text.end_with?('}')
      return false unless text.start_with?('[') && text.end_with?(']')
      JSON.parse(text).is_a?(Array)
    rescue JSON::NestingError
      true
    rescue JSON::ParserError
      false
    end

    def apollo(cache)
      return unless cache.is_a?(Hash) && cache['ROOT_QUERY'].is_a?(Hash)
      posts = cache['ROOT_QUERY'].select { |key, _| %w[article post].include?(key.partition('(').first) }
      return unless posts.one?
      value = posts.values.first
      return unless value.is_a?(Hash)
      article({ 'article' => (value['__ref'] ? cache[value['__ref']] : value) })
    end

    def entries(data)
      return unless data.is_a?(Array) && !data.empty?
      data.map do |row|
        return unless row.is_a?(Hash) && row['tags'].is_a?(Array) && row['text'].is_a?(String) && row['author'].is_a?(Hash)
        author = row['author']['name']
        return unless author.is_a?(String)
        "#{row['text']} — #{author}"
      end.join("\n")
    end

    # Nuxt's devalue table uses integer references. Follow only the data
    # branch and direct article fields, without expanding an untrusted graph.
    def nuxt(table)
      return article(table) if table.is_a?(Hash)
      return unless table.is_a?(Array) && table.first.is_a?(Hash)
      lookup = ->(index) { table[index] if index.is_a?(Integer) && index.between?(0, table.length - 1) }
      data = lookup.call(table.first['data'])
      data = lookup.call(data[1]) if data.is_a?(Array) && %w[Reactive ShallowReactive].include?(data.first)
      return unless data.is_a?(Hash)
      record = lookup.call(data['article'] || data['post'])
      return unless record.is_a?(Hash)
      article({ 'article' => record.slice('articleBody', 'body', 'content', 'text').transform_values(&lookup) })
    end
  end
end
