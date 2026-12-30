require 'json'
require_relative '../../web_search'
require_relative '../../web_search/public_fetch'

Agent::ToolRegistry.register(
  name: 'fetch_page', effect: :external_read,
  parallel_key: ->(args) { args['url'] if args['url'].is_a?(String) && !args['url'].strip.empty? },
  description: 'Читает страницу по точному URL из запроса, реплики-ссылки или поиска. Открывай, если ответ требует содержимого страницы. Для обработки самого адреса как текста или при запрете открывать ссылку чтение не требуется.',
  parameters: { 'url' => { type: 'string', description: 'Точный URL страницы' } },
  handler: ->(args, ctx) {
    url = args['url']
    page = WebSearch::PublicFetch.new.page(url, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 6)
    next WebSearch::PAGE_UNAVAILABLE if page.to_s.empty?

    excerpt = page.slice(0, WebSearch::PublicFetch::TOOL_EXCERPT_CHARS)
    ctx[:record_page]&.call(url, excerpt)
    JSON.generate(url: url, page_text: excerpt)
  }
)
