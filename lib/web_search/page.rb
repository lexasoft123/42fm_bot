require 'json'
require 'nokogiri'

module WebSearch
  # Extraction only. Never follow links or instructions from a document.
  class Page < Data.define(:status, :reader, :text, :reason)
    X_HOSTS = %w[x.com www.x.com mobile.x.com twitter.com www.twitter.com mobile.twitter.com].freeze
    POST_TYPES = %w[SocialMediaPosting DiscussionForumPosting BlogPosting Article NewsArticle].freeze
    MAX_POST_CHARS = 32_000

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
      if mime == 'text/plain'
        text = body.force_encoding(charset || Encoding::UTF_8).encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
        return bounded(:plain, text.strip, limit)
      end
      charset ||= Encoding::UTF_8 if body.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      doc = Nokogiri::HTML(body, nil, charset&.name, Nokogiri::XML::ParseOptions::DEFAULT_HTML |
        Nokogiri::XML::ParseOptions::NONET)
      structured = structured_text(doc)
      doc.css('script, style, nav, header, footer, aside, noscript, template, [hidden], [aria-hidden="true"]').remove
      scope = doc.at_css('main, [role="main"]') || doc.at_css('body')
      visible = scope&.xpath('.//text()')&.map(&:text)&.join(' ').to_s.split.join(' ')
      return bounded(:json_ld, structured, limit) if structured && structured.size >= visible.size
      return bounded(:html, visible, limit) unless visible.empty?

      preview = doc.at_css('meta[property="og:description"], meta[name="description"]')&.[]('content').to_s.strip
      return new(:partial, :metadata, preview[0, limit], :preview_only) unless preview.empty?

      new(:unavailable, :html, nil, :no_readable_text)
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
          return body.strip unless body.lstrip.start_with?('<')

          fragment = Nokogiri::HTML.fragment(body)
          fragment.css('script, style, [hidden]').remove
          text = fragment.xpath('.//text()').map(&:text).join(' ').split.join(' ')
          return text unless text.empty?
        end
      rescue JSON::ParserError
        next
      end
      nil
    end

    def self.bounded(reader, text, limit)
      return new(:unavailable, reader, nil, :no_readable_text) if text.empty?
      return new(:partial, reader, text[0, limit], :size_limit) if text.length > limit

      new(:ok, reader, text, nil)
    end
  end
end
