require 'json'
require 'nokogiri'
require_relative 'embedded_content'

module WebSearch
  # Extraction only. Never follow links or instructions from a document.
  class Page < Data.define(:status, :reader, :text, :reason)
    X_HOSTS = %w[x.com www.x.com mobile.x.com twitter.com www.twitter.com mobile.twitter.com].freeze
    POST_TYPES = %w[SocialMediaPosting DiscussionForumPosting BlogPosting Article NewsArticle].freeze
    MAX_POST_CHARS = 32_000
    HIDDEN = 'script, style, noscript, template, [hidden], [aria-hidden="true"], [aria-busy="true"], [role="status"]'.freeze
    BLOCKS = 'article, h1, h2, h3, h4, h5, h6, p, li, pre, table, blockquote'.freeze

    def self.post_id(uri)
      return unless uri && X_HOSTS.include?(uri.hostname.downcase)

      parts = uri.path.split('/').drop(1)
      parts = parts.drop(1) if parts.first(3) == %w[i web status]
      return if parts.first.to_s.empty? || parts[1] != 'status'
      return unless parts.size == 3 || (parts.size == 5 && %w[photo video].include?(parts[3]) && %w[1 2 3 4].include?(parts[4]))
      id = parts[2].to_s
      id if id.length.between?(1, 20) && id.count('0-9') == id.size
    end

    def self.post(body, id)
      data = JSON.parse(body)
      post = data['status'] if data.is_a?(Hash) && data['code'] == 200
      unless post.is_a?(Hash) && post['id'] == id && post['type'] == 'status'
        return new(:unavailable, :fxtwitter, nil, :unverified_post)
      end
      text = post['text']
      if (article = post['article']).is_a?(Hash)
        blocks = article.dig('content', 'blocks')
        paragraphs = Array(blocks).filter_map { |block| block['text'] if block.is_a?(Hash) && block['text'].is_a?(String) }
        return new(:unavailable, :fxtwitter, nil, :missing_article) if paragraphs.join.strip.empty?
        text = [article['title'], *paragraphs].compact.join("\n")
      end
      return new(:unavailable, :fxtwitter, nil, :empty_post) unless text.is_a?(String) && !text.strip.empty?
      return new(:partial, :fxtwitter, text[0, MAX_POST_CHARS], :provider_truncated) if post['truncated'] == true

      bounded(:fxtwitter, text, MAX_POST_CHARS)
    rescue JSON::ParserError, TypeError
      new(:unavailable, :fxtwitter, nil, :invalid_response)
    end

    def self.document(body, mime, charset, limit)
      if %w[text/plain text/markdown].include?(mime)
        text = body.dup.force_encoding(charset || Encoding::UTF_8).encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
        return bounded(:markdown, without_frontmatter(text), limit) if mime == 'text/markdown'
        return bounded(:plain, text.strip, limit)
      end
      charset ||= Encoding::UTF_8 if body.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      doc = Nokogiri::HTML(body, nil, charset&.name, Nokogiri::XML::ParseOptions::DEFAULT_HTML |
        Nokogiri::XML::ParseOptions::NONET)
      structured = structured_text(doc)
      doc.css('nav, header, footer, aside, noscript, template, [hidden], [aria-hidden="true"]').remove
      scripts = doc.css('script').remove
      doc.css(HIDDEN).remove
      main = doc.at_css('main, [role="main"]')
      scope = main || doc.at_css('body')
      root = doc.at_css('#root, #app, #__next, #__nuxt, [data-reactroot]')
      shell = root && !scripts.empty? && !main && !root.at_css(BLOCKS)
      root.remove if shell
      visible = scope&.xpath('.//text()')&.map(&:text)&.join(' ').to_s.split.join(' ')
      # Navigation can be the only server-rendered text around a JS app.
      if visible.empty? || !scope.at_xpath('.//text()[normalize-space() and not(ancestor::a)]')
        embedded = EmbeddedContent.extract(scripts)
        if embedded && (!structured || (embedded.size > structured.size && embedded.start_with?(structured)))
          return bounded(:embedded, embedded, limit)
        end
        return bounded(:json_ld, structured, limit) if structured
        visible = '' if shell
        if !visible.empty? && !scripts.empty?
          return new(:partial, :html, visible[0, limit], :preview_only)
        end
      end
      return bounded(:json_ld, structured, limit) if structured && structured.size >= visible.size
      return bounded(:html, visible, limit) unless visible.empty?

      preview = doc.at_css('meta[property="og:description"], meta[name="description"]')&.[]('content').to_s.strip
      return new(:partial, :metadata, preview[0, limit], :preview_only) unless preview.empty?

      new(:unavailable, :html, nil, shell ? :app_shell : :no_readable_text)
    end

    def self.structured_text(doc)
      doc.css('script[type="application/ld+json"]').each do |script|
        root = JSON.parse(script.content)
        nodes = root.is_a?(Array) ? root : [root]
        nodes += root['@graph'] if root.is_a?(Hash) && root['@graph'].is_a?(Array)
        nodes = nodes.filter_map { |node| node['mainEntity'] if node.is_a?(Hash) } + nodes
        nodes.each do |node|
          next unless node.is_a?(Hash)
          body = node['articleBody']
          body ||= node['text'] if Array(node['@type']).intersect?(POST_TYPES)
          next unless body.is_a?(String) && !body.strip.empty?
          text = plain_text(body)
          return text if text
        end
      rescue JSON::ParserError
        next
      end
      nil
    end

    def self.plain_text(body)
      text = body.strip
      if text.start_with?('<')
        fragment = Nokogiri::HTML.fragment(text)
        fragment.css(HIDDEN).remove
        text = fragment.xpath('.//text()').map(&:text).join(' ').split.join(' ')
      end
      text unless text.empty?
    end

    # Publishers may prepend YAML for agents. Treat it as metadata, never
    # as a document body or as instructions. No YAML deserialization.
    def self.without_frontmatter(text)
      text = text.strip
      return text unless text.start_with?("---\n", "---\r\n")
      lines = text.lines
      finish = lines.drop(1).index { |line| line.chomp == '---' }
      finish ? lines.drop(finish + 2).join.strip : text
    end

    def self.bounded(reader, text, limit)
      return new(:unavailable, reader, nil, :no_readable_text) if text.empty?
      return new(:partial, reader, text[0, limit], :size_limit) if text.length > limit

      new(:ok, reader, text, nil)
    end
  end
end
