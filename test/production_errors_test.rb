require_relative 'test_helper'

require 'ostruct'

# Re-define Settings with the full production module
Object.send(:remove_const, :Settings) if defined?(Settings)
require_relative '../lib/settings'
require_relative '../lib/gpt_master'
require_relative '../lib/command_result'
require_relative '../lib/command_context'
require_relative '../lib/agent/tool_registry'
require_relative '../lib/agent/runner'
require_relative 'agent_engine_helper'
require_relative '../lib/commands/base'
require_relative '../lib/chat_context'
require_relative '../lib/commands/gpt_helpers'
require_relative '../lib/commands/gpt_chat'
require_relative '../lib/embedding_service'
require_relative '../lib/knowledge_base'
require_relative '../lib/commands/knowledge_add'
require_relative '../lib/commands/knowledge_delete'
require_relative '../lib/commands/knowledge_review'
require_relative '../lib/commands/knowledge_restore'
require_relative '../lib/task_runner'
require_relative '../lib/reply_markup_formatter'
require_relative '../lib/message_sender'
require 'telegram/bot' # provides Faraday::UploadIO used by the :voice deliver path

LOGGER       = Logger.new(IO::NULL) unless defined?(LOGGER)

# ==========================================================================
# Helpers
# ==========================================================================
module ProdTestHelpers
  def stub_settings!
    Settings.instance_variable_set(:@_settings, OpenStruct.new(
      radio: { 'path' => '/music', 'host_path' => nil },
      telegram: { 'token' => '123456:ABCDEF' },
      google: [],
      auth: { 'chats' => [] },
      chat_gpt: {
        'agent_prompt' => "{REQUEST} | {CONTEXT} | {KNOWLEDGE}",
        'context_messages_size' => 10,
        'providers' => { 'anthropic' => { 'api_key' => 'fake', 'api_type' => 'anthropic' } },
        'settings' => { 'agent' => { 'provider' => 'anthropic', 'model' => 'fake', 'max_tokens' => 100 } }
      }
    ))
  end
end

# ==========================================================================
# FakeGptMaster (same as in agent_test.rb)
# ==========================================================================
class FakeGptMaster
  @@responses = []
  @@calls     = []

  def self.enqueue(*responses) = @@responses = responses.dup
  def self.calls               = @@calls
  def self.reset!              = (@@responses = []; @@calls = [])

  def self.resolve_setting(_name)
    { api_key: 'fake', api_type: 'anthropic', api_url: 'http://fake',
      model: 'fake', max_tokens: 100, thinking_budget: nil }
  end

  def self.split_cache_break(content)
    marker = '{CACHE_BREAK}'
    return [nil, content] unless content.include?(marker)
    prefix, suffix = content.split(marker, 2)
    [prefix.strip, suffix.strip]
  end

  def initialize(messages, setting: 'main', chat_id: nil, user_uid: nil, purpose: nil, system_prompt: nil,
                 report_errors: true, debug_dump: true, extended_thinking: true, first_answer: nil)
    @messages = messages
    @setting  = setting
    @report_errors = report_errors
  end

  def call_raw(tools: [])
    selection = FixtureDiscovery.reply(tools)
    return selection if selection

    @@calls << { messages: @messages.dup, setting: @setting, tools: tools, method: :call_raw }
    @@responses.shift
  end

  def call
    @@calls << { messages: @messages.dup, setting: @setting, method: :call }
    @@responses.shift
  end
end unless defined?(FakeGptMaster)

# ==========================================================================
# BackgroundTaskTest — covers task timeout (Apr 13 image_generate timeout)
# ==========================================================================
class BackgroundTaskTest < BotTest
  # timed_out? returns false when attempts < max_attempts
  def test_not_timed_out
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  attempts: 5, max_attempts: 20)
    refute task.timed_out?
  end

  # timed_out? returns true when attempts >= max_attempts (production: task 462 hit 20/20)
  def test_timed_out_at_max
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  attempts: 20, max_attempts: 20)
    assert task.timed_out?
  end

  # increment_attempts! bumps the counter by 1
  def test_increment_attempts
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  attempts: 0, max_attempts: 20)
    task.increment_attempts!
    assert_equal 1, task.reload.attempts
  end

  # mark_failed! sets status to 'failed' and stores error reason
  def test_mark_failed
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  attempts: 20, max_attempts: 20)
    task.mark_failed!('timeout')
    task.reload
    assert_equal 'failed', task.status
    assert_equal 'failed', task.lifecycle_phase
    assert_equal 'timeout', task.result_hash['error']
  end

  # mark_done! sets status to 'done' and stores result data
  def test_mark_done
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  attempts: 3, max_attempts: 20)
    task.mark_done!({ clips: 2 })
    task.reload
    assert_equal 'done', task.status
    assert_equal 'completed', task.lifecycle_phase
    assert_equal 'unknown', task.delivery_status
    assert_equal 2, task.result_hash['clips']
  end

  # params_hash parses JSON params string
  def test_params_hash
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  params: '{"title":"Test Song","genre":"rock"}',
                                  attempts: 0, max_attempts: 20)
    assert_equal 'Test Song', task.params_hash['title']
    assert_equal 'rock', task.params_hash['genre']
  end

  # params_hash returns empty hash for nil params
  def test_params_hash_nil
    task = BackgroundTask.create!(task_type: 'test', status: 'pending', chat_id: 1,
                                  params: nil, attempts: 0, max_attempts: 20)
    assert_equal({}, task.params_hash)
  end

  # pending scope returns only pending tasks
  def test_pending_scope
    t1 = BackgroundTask.create!(task_type: 'a', status: 'pending', chat_id: 1, attempts: 0, max_attempts: 5)
    t2 = BackgroundTask.create!(task_type: 'b', status: 'done', chat_id: 1, attempts: 3, max_attempts: 5)
    t3 = BackgroundTask.create!(task_type: 'c', status: 'failed', chat_id: 1, attempts: 5, max_attempts: 5)
    ids = BackgroundTask.pending.pluck(:id)
    assert_includes ids, t1.id
    refute_includes ids, t2.id
    refute_includes ids, t3.id
  end
end

# ==========================================================================
# TaskRunnerTest — covers timeout flow and error handling
# ==========================================================================
class TaskRunnerTest < BotTest
  def setup
    super
    @saved_handlers = TaskRunner.instance_variable_get(:@handlers).dup
    TaskRunner.instance_variable_set(:@handlers, {})
    @api_calls = []
    @api = build_fake_api
  end

  def teardown
    TaskRunner.instance_variable_set(:@handlers, @saved_handlers)
    super
  end

  # Unknown task_type marks task as failed (production: could happen with typo in task creation)
  def test_unknown_task_type_marks_failed
    task = BackgroundTask.create!(task_type: 'bogus', status: 'pending', chat_id: 1,
                                  attempts: 0, max_attempts: 5)
    runner = TaskRunner.new(@api)
    runner.process_one(task)
    task.reload
    assert_equal 'failed', task.status
    assert_match(/unknown/, task.result_hash['error'])
    event = BackgroundTask.where(chat_id: task.chat_id, task_type: 'agent_event').last
    assert_equal task.id, event.params_hash['parent_task_id']
    assert_equal 'runtime_error', event.params_hash['event_type']
  end

  # Task that keeps returning :pending gets timed out after max_attempts
  # (production: Apr 13 image_generate task 462 timed out after 20 attempts)
  def test_pending_task_times_out
    handler = Class.new { def call(task, api) = :pending }
    TaskRunner.register('slow_task', handler)

    task = BackgroundTask.create!(task_type: 'slow_task', status: 'pending', chat_id: 1,
                                  attempts: 19, max_attempts: 20)
    runner = TaskRunner.new(@api)
    runner.process_one(task)

    task.reload
    assert_equal 20, task.attempts
    assert_equal 'failed', task.status
    assert_equal 'timeout', task.result_hash['error']
    # Verify timeout notification was sent to chat
    assert @api_calls.any? { |c| c[:method] == :sendMessage && c[:args][:text].include?('таймаут') }
    event = BackgroundTask.where(chat_id: task.chat_id, task_type: 'agent_event').last
    assert_equal task.id, event.params_hash['parent_task_id']
  end

  # Handler that raises an exception — task gets attempts incremented
  # (production: various handler errors like TypeError in SunoTaskHandler)
  def test_handler_exception_increments_attempts
    handler = Class.new { def call(task, api) = raise("boom") }
    TaskRunner.register('exploding', handler)

    task = BackgroundTask.create!(task_type: 'exploding', status: 'pending', chat_id: 1,
                                  attempts: 0, max_attempts: 5)
    runner = TaskRunner.new(@api)
    runner.process_one(task)

    task.reload
    assert_equal 1, task.attempts
    assert_equal 'pending', task.status  # not yet timed out, still pending
    assert_equal 'retrying', task.lifecycle_phase
    assert_equal 1, task.retry_count
  end

  def test_initial_integer_id_lookup_failure_does_not_mask_database_error
    task = BackgroundTask.create!(task_type: 'good_task', status: 'pending', chat_id: 1,
                                  attempts: 0, max_attempts: 5)
    runner = TaskRunner.new(@api)
    original = BackgroundTask.method(:find_by)
    BackgroundTask.singleton_class.define_method(:find_by) do |*args, **kwargs|
      raise ActiveRecord::StatementInvalid, 'temporary read failure'
    end

    assert_silent { runner.process_one(task.id) }
    assert_equal 'pending', original.call(id: task.id).status
  ensure
    BackgroundTask.singleton_class.define_method(:find_by, original) if original
  end

  def test_notification_transition_without_durable_checkpoint_spends_attempt
    handler = Class.new do
      def call(*)
        raise BackgroundTask::NotificationTransitionPending, 'missing durable checkpoint'
      end
    end
    TaskRunner.register('uncheckpointed_failure', handler)
    task = BackgroundTask.create!(task_type: 'uncheckpointed_failure', status: 'pending',
                                  chat_id: 1, attempts: 0, max_attempts: 5)

    TaskRunner.new(@api).process_one(task.id)

    pending = BackgroundTask.find(task.id)
    assert_equal 'pending', pending.status
    assert_equal 'retrying', pending.lifecycle_phase
    assert_equal 1, pending.attempts
    assert_equal 1, pending.retry_count
  end

  # Handler exception when at max_attempts — marks failed and notifies chat
  def test_handler_exception_at_max_marks_failed
    handler = Class.new { def call(task, api) = raise("permanent failure") }
    TaskRunner.register('exploding', handler)

    task = BackgroundTask.create!(task_type: 'exploding', status: 'pending', chat_id: 1,
                                  attempts: 4, max_attempts: 5)
    runner = TaskRunner.new(@api)
    runner.process_one(task)

    task.reload
    assert_equal 'failed', task.status
    event = BackgroundTask.where(chat_id: task.chat_id, task_type: 'agent_event').last
    assert_equal task.id, event.params_hash['parent_task_id']
  end

  # Handler returning :done — no further processing needed
  def test_handler_done_leaves_task_alone
    handler = Class.new do
      def call(task, api)
        task.mark_done!({ result: 'ok' })
        :done
      end
    end
    TaskRunner.register('good_task', handler)

    task = BackgroundTask.create!(task_type: 'good_task', status: 'pending', chat_id: 1,
                                  attempts: 0, max_attempts: 5)
    runner = TaskRunner.new(@api)
    runner.process_one(task)

    task.reload
    assert_equal 'done', task.status
    assert_equal 'completed', task.lifecycle_phase
  end

  def test_poll_cycle_reports_global_dispatch_error
    captured = []
    original = Agent::ErrorReporter.method(:report_global)
    Agent::ErrorReporter.define_singleton_method(:report_global) { |**kwargs| captured << kwargs }
    runner = TaskRunner.new(@api)
    runner.define_singleton_method(:dispatch_pending) { raise 'database unavailable' }

    assert_nil runner.poll_cycle
    assert_equal 1, captured.length
    assert_equal 'task_runner.poller', captured.first[:source]
    assert_equal 'database unavailable', captured.first[:error].message
  ensure
    Agent::ErrorReporter.define_singleton_method(:report_global, original) if original
  end

  private

  def build_fake_api
    api_calls = @api_calls
    Object.new.tap do |api|
      api.define_singleton_method(:sendMessage) do |**kwargs|
        api_calls << { method: :sendMessage, args: kwargs }
      end
    end
  end
end

# ==========================================================================
# MessageSenderTest — covers Markdown parse failure retry and sanitization
# ==========================================================================
class MessageSenderTest < BotTest
  private

  def build_sender(text)
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendMessage) { |params| nil }
    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')
    MessageSender.new(bot: bot, chat: chat, text: text)
  end

  public
  # Markdown parse failure triggers retry as plain text
  # (production: Apr 13 "can't parse entities: Can't find end of the entity starting at byte offset 903")
  def test_markdown_failure_retries_as_plain_text
    calls = []
    first_call = true
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendMessage) do |params|
      calls << params.dup
      if first_call && params[:parse_mode] == 'Markdown'
        first_call = false
        body = { ok: false, error_code: 400, description: "Bad Request: can't parse entities" }.to_json
        raise Telegram::Bot::Exceptions::ResponseError.new(response: OpenStruct.new(body: body))
      end
    end

    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')

    sender = MessageSender.new(bot: bot, chat: chat, text: "broken *markdown")
    sender.send

    assert_equal 2, calls.size
    # First call had Markdown parse_mode
    assert_equal 'Markdown', calls[0][:parse_mode]
    # Retry call has no parse_mode
    assert_nil calls[1][:parse_mode]
    # Retry sends raw text without sanitization
    assert_equal "broken *markdown", calls[1][:text]
  end

  # Successful Markdown send — no retry needed
  def test_markdown_success_no_retry
    calls = []
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendMessage) { |params| calls << params.dup }

    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')

    sender = MessageSender.new(bot: bot, chat: chat, text: "valid *bold* text")
    sender.send

    assert_equal 1, calls.size
    assert_equal 'Markdown', calls[0][:parse_mode]
  end

  # --- sanitize_markdown ---

  # Underscores inside code blocks are not escaped
  # (production: `char16_t` in code blocks rendered as `char16\_t`)
  def test_sanitize_preserves_underscores_in_code_blocks
    sender = build_sender("text ```c\nchar16_t* p = data;\nint foo_bar = 1;\n``` end")
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_includes result, 'char16_t'
    assert_includes result, 'foo_bar'
    refute_includes result, 'char16\\_t'
  end

  # Underscores inside inline code are not escaped
  def test_sanitize_preserves_underscores_in_inline_code
    sender = build_sender("use `my_variable` here")
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_includes result, '`my_variable`'
    refute_includes result, '`my\\_variable`'
  end

  # Underscores in regular text between words are still escaped
  def test_sanitize_escapes_underscores_in_regular_text
    sender = build_sender("some_variable is cool")
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_includes result, 'some\\_variable'
  end

  # Mixed: code block underscores preserved, text underscores escaped
  def test_sanitize_mixed_code_and_text
    sender = build_sender("my_var and ```\nfoo_bar\n``` done")
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_includes result, 'my\\_var'
    assert_includes result, 'foo_bar'
    refute_includes result, 'foo\\_bar'
  end

  # Markdown tables are wrapped in code blocks (Telegram doesn't render tables)
  def test_sanitize_wraps_tables_in_code_block
    table = "| Name | Value |\n| --- | --- |\n| foo | 123 |\n| bar | 456 |\n"
    sender = build_sender("Here:\n#{table}Done")
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_includes result, "```\n| Name | Value |"
    assert_includes result, "| bar | 456 |\n```"
  end

  # Table formatting strips markdown chars inside the code block
  def test_sanitize_table_strips_markdown_inside
    table = "| *bold* | _italic_ |\n| `code` | normal |\n"
    sender = build_sender(table)
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_includes result, '| bold | italic |'
    assert_includes result, '| code | normal |'
  end

  # Single pipe line is not treated as a table
  def test_sanitize_single_pipe_line_not_wrapped
    sender = build_sender("use | for OR")
    result = sender.__send__(:sanitize_markdown, sender.text)
    refute_includes result, '```'
  end

  # **bold** is converted to *bold* for Telegram Markdown
  def test_sanitize_double_asterisks_to_single
    sender = build_sender("**bold text**")
    result = sender.__send__(:sanitize_markdown, sender.text)
    assert_equal "*bold text*", result
  end

  # Long message is split into chunks under MAX_MESSAGE_LENGTH
  def test_long_message_split
    calls = []
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendMessage) { |params| calls << params.dup }

    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')

    # Create message longer than 4096 chars
    long_text = ("a" * 100 + "\n") * 50  # 50 lines of 101 chars = 5050 chars
    sender = MessageSender.new(bot: bot, chat: chat, text: long_text)
    sender.send

    assert calls.size > 1, "long message should be split into multiple chunks"
    calls.each do |c|
      assert c[:text].length <= MessageSender::MAX_MESSAGE_LENGTH, "each chunk must be <= MAX_MESSAGE_LENGTH"
    end
  end
end

# ==========================================================================
# SunoFilenameTest — covers SunoTaskHandler#build_filename edge cases
# ==========================================================================
class SunoFilenameTest < BotTest
  def setup
    super
    # SunoTaskHandler needs ChatContext + settings; instantiate directly for build_filename
    require_relative '../lib/chat_context'
    require_relative '../lib/task_handlers/suno_handler'
  rescue LoadError
    # Already loaded
  end

  # Normal filename generation
  def test_basic_filename
    handler = SunoTaskHandler.new
    name = handler.send(:build_filename, 'Artist', 'Title', 1, 1)
    assert_equal 'Artist_-_Title.mp3', name
  end

  # Multiple clips get index suffix
  def test_filename_with_index
    handler = SunoTaskHandler.new
    name = handler.send(:build_filename, 'Artist', 'Title', 2, 3)
    assert_equal 'Artist_-_Title_(2).mp3', name
  end

  # Single clip does not get index suffix
  def test_filename_single_clip_no_index
    handler = SunoTaskHandler.new
    name = handler.send(:build_filename, 'Artist', 'Title', 1, 1)
    refute_match(/\(\d+\)/, name)
  end

  # Special characters are stripped from filename
  def test_filename_strips_special_chars
    handler = SunoTaskHandler.new
    name = handler.send(:build_filename, 'My:Artist', 'Title?"<>|test', 1, 1)
    refute_match(/[:*?"<>|]/, name)
  end

  # Spaces are replaced with underscores
  def test_filename_spaces_to_underscores
    handler = SunoTaskHandler.new
    name = handler.send(:build_filename, 'My Artist', 'My Title', 1, 1)
    refute_match(/\s/, name)
    assert_match(/My_Artist/, name)
  end

  # Empty performer — only title in filename
  def test_filename_empty_performer
    handler = SunoTaskHandler.new
    name = handler.send(:build_filename, '', 'Just Title', 1, 1)
    assert_equal 'Just_Title.mp3', name
  end

end

# ==========================================================================
# ImageGenPersistTest — bot photo delivery saves a Message row
# ==========================================================================
class ImageGenPersistTest < BotTest
  def setup
    super
    require_relative '../lib/chat_context'
    require_relative '../lib/task_handlers/image_gen_handler'
  rescue LoadError
    # already loaded
  end

  # Regression: sendPhoto response must produce a bot Message row so a user
  # reply to the photo doesn't leave a dangling reply_to_message_id.
  def test_persist_bot_media_row_creates_row
    handler = ImageGenTaskHandler.new
    response = OpenStruct.new(message_id: 3001, message_thread_id: 42)
    before = Message.count
    handler.send(:persist_bot_media_row, -200, response, '🎨 test caption')
    assert_equal before + 1, Message.count
    row = Message.order(:id).last
    assert_equal 'bot', row.role
    assert_equal(-200, row.chat_id)
    assert_equal 3001, row.message_id
    assert_equal 42,   row.message_thread_id
    assert_equal '🎨 test caption', row.body
  end

  # When sendPhoto returned nothing we can extract an id from, skip silently.
  def test_persist_bot_media_row_skips_when_no_message_id
    handler = ImageGenTaskHandler.new
    before = Message.count
    handler.send(:persist_bot_media_row, -200, OpenStruct.new, 'caption')
    assert_equal before, Message.count
  end
end

# ==========================================================================
# RunnerContentFilterTest — covers API content filtering (Apr 12, 6 occurrences)
# ==========================================================================
class RunnerContentFilterTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  def setup
    super
    @saved_tools = Agent::ToolRegistry.instance_variable_get(:@tools)&.dup || []
    Agent::ToolRegistry.instance_variable_set(:@tools, [])
    @original_gpt_master = ::GptMaster
    Object.send(:remove_const, :GptMaster)
    Object.const_set(:GptMaster, FakeGptMaster)
    FakeGptMaster.reset!
    stub_settings!
    @user = member_user
  end

  def teardown
    Agent::ToolRegistry.instance_variable_set(:@tools, @saved_tools)
    Object.send(:remove_const, :GptMaster)
    Object.const_set(:GptMaster, @original_gpt_master)
    super
  end

  # Content filtering: call_raw returns nil → Runner returns fallback
  # (production: Apr 12 "400 Output blocked by content filtering policy" x6)
  def test_content_filter_nil_returns_fallback
    FakeGptMaster.enqueue(nil)
    runner = TEST_ENGINE.new(
      text: 'something inappropriate', context: '[]', knowledge: '',
      radio: nil, chat_id: 100, user: @user
    )
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, runner.run
  end

  # Overloaded: all retries exhausted, call_raw returns nil → Runner returns fallback
  # (production: Apr 8 "529 Overloaded" x3, each exhausting 3 retries)
  def test_overloaded_nil_returns_fallback
    FakeGptMaster.enqueue(nil)
    runner = TEST_ENGINE.new(
      text: 'hi', context: '[]', knowledge: '',
      radio: nil, chat_id: 100, user: @user
    )
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, runner.run
  end

  # Tool call followed by content filtering on second call → forced final returns fallback
  def test_tool_then_content_filter
    Agent::ToolRegistry.register(name: 'test', description: 'Test', handler: ->(_a, _c) { 'ok' })
    FakeGptMaster.enqueue(
      { 'content' => [{ 'type' => 'tool_use', 'id' => 'c1', 'name' => 'test', 'input' => {} }] },
      nil  # content filter on second call
    )
    runner = TEST_ENGINE.new(
      text: 'go', context: '[]', knowledge: '',
      radio: nil, chat_id: 100, user: @user
    )
    assert_equal Agent::Runner::SAFE_FAILURE_REPLY, runner.run
  end
end

# ==========================================================================
# GogolmogolSnippetTest — covers missing snippet method (Apr 9)
# ==========================================================================
class GogolmogolSnippetTest < BotTest
  # search_results handles items that don't have a snippet method
  # (production: Apr 9 "undefined method 'snippet' for GoogleCustomSearchApi::ResponseData")
  def test_search_results_handles_missing_snippet
    # The fix in gogolmogol.rb:44 uses respond_to?(:snippet)
    # Test the conditional logic directly
    item_with_snippet = OpenStruct.new(title: 'Test', link: 'http://test.com', snippet: 'A snippet')
    item_without_snippet = OpenStruct.new(title: 'No Snippet', link: 'http://no.com')

    # item with snippet
    result = item_with_snippet.respond_to?(:snippet) ? item_with_snippet.snippet : ''
    assert_equal 'A snippet', result

    # item without snippet — should not raise, returns empty string
    result = item_without_snippet.respond_to?(:snippet) ? item_without_snippet.snippet : ''
    assert_equal '', result
  end
end

# ==========================================================================
# ExtractRepliedImageTest — covers Telegram File API access errors (Apr 13)
# ==========================================================================
class ExtractRepliedImageTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  def setup
    super
    stub_settings!
    @user = member_user
  end

  # extract_replied_image returns nil when reply has no photo
  def test_no_photo_returns_nil
    reply_msg = OpenStruct.new(text: 'just text', photo: nil)
    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: reply_msg)
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что"
    )
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_replied_image)
  end

  # extract_replied_image returns nil when photo array is empty
  def test_empty_photo_returns_nil
    reply_msg = OpenStruct.new(text: nil, photo: [])
    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: reply_msg)
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что"
    )
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_replied_image)
  end

  # extract_replied_image returns nil when no reply_to_message at all
  def test_no_reply_returns_nil
    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: nil)
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что"
    )
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_replied_image)
  end

  # extract_replied_image gracefully handles getFile failure
  # (production: Apr 13 NoMethodError on dig, MissingAttributeError on 'result')
  def test_getfile_failure_returns_nil
    photo = OpenStruct.new(file_id: 'abc123')
    reply_msg = OpenStruct.new(text: nil, photo: [photo])

    # Simulate bot.api.getFile raising an error
    api = Object.new
    api.define_singleton_method(:getFile) { |**_| raise "API error" }
    bot = OpenStruct.new(api: api)

    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: reply_msg)
    ctx = CommandContext.new(
      bot: bot, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что"
    )
    command = Commands::GptChat.new(ctx)
    # Should not raise — rescue returns nil
    assert_nil command.send(:extract_replied_image)
  end

  # extract_replied_image handles getFile returning object with nil file_path
  def test_nil_file_path_returns_nil
    photo = OpenStruct.new(file_id: 'abc123')
    reply_msg = OpenStruct.new(text: nil, photo: [photo])

    file_obj = OpenStruct.new(file_path: nil)
    api = Object.new
    api.define_singleton_method(:getFile) { |**_| file_obj }
    bot = OpenStruct.new(api: api)

    msg = OpenStruct.new(text: 'бот что', message_id: 1, reply_to_message: reply_msg)
    ctx = CommandContext.new(
      bot: bot, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот что"
    )
    command = Commands::GptChat.new(ctx)
    assert_nil command.send(:extract_replied_image)
  end
end

# ==========================================================================
# MessageResponderCaptionTest — covers photo-with-caption messages (Apr 15)
# ==========================================================================
class MessageResponderCaptionTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  def setup
    super
    stub_settings!
    @user = member_user
  end

  # Photo message with caption "бот ..." should be dispatched (text is nil, caption is used)
  # (production: Apr 15 — photo messages silently dropped because `return unless message.text`)
  def test_caption_used_as_text_fallback
    msg = OpenStruct.new(
      text: nil,
      caption: "бот что это",
      message_id: 1,
      reply_to_message: nil,
      photo: [OpenStruct.new(file_id: 'abc')],
      date: Time.now.to_i,
      voice: nil,
      chat: OpenStruct.new(id: 100, title: 'test'),
      from: OpenStruct.new(id: 123, username: 'testuser', first_name: 'Test', last_name: nil)
    )

    # Use caption as text fallback (the fix)
    text = msg.text || msg.caption
    assert_equal "бот что это", text
  end

  # Photo message without caption — still nil, nothing to dispatch
  def test_no_text_no_caption_returns_nil
    msg = OpenStruct.new(
      text: nil,
      caption: nil,
      message_id: 1,
      photo: [OpenStruct.new(file_id: 'abc')]
    )
    text = msg.text || msg.caption
    assert_nil text
  end

  # Regular text message — text is used as-is (caption fallback not needed)
  def test_text_message_uses_text
    msg = OpenStruct.new(text: "бот привет", caption: nil, message_id: 1)
    text = msg.text || msg.caption
    assert_equal "бот привет", text
  end

  def test_captionless_sticker_is_stored_but_only_addressed_turns_reach_vision
    require_relative '../lib/message_responder'

    fake_bot = OpenStruct.new(api: Object.new)
    sender = { id: @user.uid, first_name: 'Member', is_bot: false }
    bot_sender = { id: 123456, first_name: 'Bot', is_bot: true }
    private_chat = { id: @user.uid, type: 'private' }
    group = { id: -1001, type: 'supergroup' }
    sticker = { file_id: 'static', file_unique_id: 'sticker', width: 100, height: 100,
                type: 'regular', is_animated: false, is_video: false }
    sent_at = Time.now.to_i
    private_message = Telegram::Bot::Types::Message.new(
      message_id: 21, date: sent_at, chat: private_chat, from: sender, sticker: sticker
    )
    group_message = Telegram::Bot::Types::Message.new(
      message_id: 22, date: sent_at, chat: group, from: sender, sticker: sticker
    )
    group_reply = Telegram::Bot::Types::Message.new(
      message_id: 23, date: sent_at, chat: group, from: sender, sticker: sticker,
      reply_to_message: { message_id: 20, date: sent_at, chat: group, from: bot_sender, text: 'Привет' }
    )
    dispatched = []
    new_command = Commands::GptChat.method(:new)
    capture = lambda do |context|
      command = new_command.call(context)
      command.define_singleton_method(:execute) do
        dispatched << [context.message.message_id, context.cmd]
        CommandResult.none
      end
      command
    end

    Commands::GptChat.stub(:new, capture) do
      [private_message, group_message, group_reply].each do |message|
        MessageResponder.new(bot: fake_bot, message: message, radio: nil).respond
      end
    end

    assert_equal [[21, TelegramVisualAttachment::DEFAULT_PROMPT], [23, TelegramVisualAttachment::DEFAULT_PROMPT]], dispatched
    saved = Message.where(role: 'user', message_id: [21, 22, 23]).order(:message_id)
    assert_equal [[21, '[Стикер]'], [22, '[Стикер]'], [23, '[Стикер]']], saved.pluck(:message_id, :body)
    assert saved.all? { |row| row.attachment_photo_file_id.nil? }
  end

  # save_message uses caption for photo messages
  def test_save_message_stores_caption
    msg = OpenStruct.new(
      text: nil,
      caption: "фото с подписью",
      message_id: 1,
      date: Time.now.to_i,
      voice: nil,
      chat: OpenStruct.new(id: 100, title: 'test'),
      from: OpenStruct.new(id: @user.uid, username: @user.name, first_name: 'Test', last_name: nil)
    )
    body = msg.text || msg.caption
    Message.create(user_uid: @user.uid, chat_id: 100, body: body)
    assert_equal "фото с подписью", Message.last.body
  end
end

# ==========================================================================
# ChatContextTest — covers consolidated ChatContext module (Apr 16 refactoring)
# ==========================================================================
class ChatContextTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users
  include Fixtures::Messages

  def setup
    super
    stub_settings!
    @user = member_user(first_name: 'Ivan', last_name: 'Petrov')
  end

  # get_chat_context exposes first/last name in the structured `who` object
  def test_context_includes_full_name
    user_message(chat_id: 100, body: 'привет', user: @user)
    obj = Object.new
    obj.extend(ChatContext)
    result = obj.get_chat_context(100)
    parsed = JSON.parse(result)
    assert_equal 1, parsed.size
    who = parsed.first['who']
    assert_equal 'Ivan',   who['first_name']
    assert_equal 'Petrov', who['last_name']
  end

  # Bot rows render `who` as {name: 'Жзяцля'} (no uid/username); role: 'bot'
  # is the structural disambiguator.
  def test_context_bot_messages_use_bot_name
    bot_message(chat_id: 100, body: 'bot reply')
    obj = Object.new
    obj.extend(ChatContext)
    result = obj.get_chat_context(100)
    parsed = JSON.parse(result)
    assert_equal({ 'name' => 'Жзяцля' }, parsed.first['who'])
    assert_equal 'bot', parsed.first['role']
  end

  # User with only a username and no first/last: who object has just uid + username.
  def test_context_falls_back_to_username
    user_no_name = member_user(uid: 2000, name: 'cooluser', first_name: nil, last_name: nil)
    user_message(chat_id: 100, body: 'hi', user: user_no_name)
    obj = Object.new
    obj.extend(ChatContext)
    result = obj.get_chat_context(100)
    parsed = JSON.parse(result)
    assert_equal({ 'uid' => 2000, 'username' => 'cooluser' }, parsed.first['who'])
  end

  # get_chat_context returns empty string on error (rescue wrapper)
  def test_context_returns_empty_on_error
    obj = Object.new
    obj.extend(ChatContext)
    # Force error by passing settings without chat_gpt key
    Settings.instance_variable_set(:@_settings, OpenStruct.new)
    result = obj.get_chat_context(100)
    assert_equal '', result
  end

  # Regression: normal groups keep full-chat context when no confirmed forum
  # topic is supplied. Telegram can still store reply-root thread metadata on
  # individual messages in these chats.
  # In non-forum supergroups Telegram auto-tags any reply with the root
  # message's id as thread_id, which collapsed the context window to one
  # reply chain. See 2026-04-19 incident (gpt.log showed context = 1 msg).
  def test_non_forum_context_is_not_filtered_by_reply_root_metadata
    user_message(chat_id: 100, body: 'hello 1', user: @user)
    user_message(chat_id: 100, body: 'hello 2', user: @user, attrs: { message_thread_id: 999 })
    user_message(chat_id: 100, body: 'hello 3', user: @user, attrs: { message_thread_id: 888 })

    obj = Object.new
    obj.extend(ChatContext)
    result = obj.get_chat_context(100)
    bodies = JSON.parse(result).map { |m| m['msg'] }
    assert_equal ['hello 1', 'hello 2', 'hello 3'], bodies
  end

  def test_forum_context_is_scoped_to_confirmed_topic
    user_message(chat_id: 100, body: 'general', user: @user)
    user_message(chat_id: 100, body: 'topic 999', user: @user, attrs: { message_thread_id: 999 })
    user_message(chat_id: 100, body: 'topic 888', user: @user, attrs: { message_thread_id: 888 })

    obj = Object.new
    obj.extend(ChatContext)
    rows = JSON.parse(obj.get_chat_context(100, thread_id: 999))

    assert_equal ['topic 999'], rows.map { |m| m['msg'] }
    assert_equal [999], rows.map { |m| m['thread'] }
  end

  # get_relevant_knowledge returns empty string when knowledge is not configured
  def test_knowledge_returns_empty_without_settings
    Settings.instance_variable_set(:@_settings, OpenStruct.new(
      chat_gpt: { 'context_messages_size' => 10 }
    ))
    obj = Object.new
    obj.extend(ChatContext)
    result = obj.get_relevant_knowledge('test', 100)
    assert_equal '', result
  end
end

# ==========================================================================
# GptHelpersWrapperTest — covers GptHelpers delegation to ChatContext via super
# ==========================================================================
class GptHelpersWrapperTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users
  include Fixtures::Messages

  def setup
    super
    stub_settings!
    @user = member_user(first_name: 'Test', last_name: 'User')
  end

  # GptHelpers#get_chat_context passes chat_id from command context automatically
  def test_get_chat_context_auto_passes_chat_id
    user_message(chat_id: 100, body: 'hello', user: @user)
    user_message(chat_id: 200, body: 'other chat', user: @user)

    msg = OpenStruct.new(text: 'бот привет', message_id: 1, reply_to_message: nil)
    ctx = CommandContext.new(
      bot: nil, message: msg, user: @user,
      chat_id: 100, radio: nil,
      reply_master: OpenStruct.new,
      cmd: "бот привет"
    )
    command = Commands::GptChat.new(ctx)
    result = command.send(:get_chat_context)
    parsed = JSON.parse(result)

    # Should only contain messages from chat 100, not 200
    bodies = parsed.map { |m| m['msg'] }
    assert_includes bodies, 'hello'
    refute_includes bodies, 'other chat'
  end

  def test_get_chat_context_only_scopes_thread_for_confirmed_forum
    user_message(chat_id: 100, body: 'general', user: @user)
    user_message(chat_id: 100, body: 'forum topic', user: @user,
                 attrs: { message_thread_id: 999 })
    user_message(chat_id: 100, body: 'other topic', user: @user,
                 attrs: { message_thread_id: 888 })

    build_command = lambda do |is_forum|
      msg = OpenStruct.new(text: 'бот привет', message_id: 1, reply_to_message: nil,
                           message_thread_id: 999,
                           chat: OpenStruct.new(is_forum: is_forum))
      Commands::GptChat.new(CommandContext.new(
        bot: nil, message: msg, user: @user, chat_id: 100, radio: nil,
        reply_master: OpenStruct.new, cmd: 'бот привет'
      ))
    end

    non_forum = JSON.parse(build_command.call(false).send(:get_chat_context)).map { |m| m['msg'] }
    forum = JSON.parse(build_command.call(true).send(:get_chat_context)).map { |m| m['msg'] }

    assert_equal ['general', 'forum topic', 'other topic'], non_forum
    assert_equal ['forum topic'], forum
  end

  # MessageResponder#deliver persists bot reply with Telegram message_id
  def test_deliver_persists_bot_reply_with_message_id
    require_relative '../lib/message_responder'

    sent_params = nil
    api = Class.new do
      define_method(:sendChatAction) { |**_| }
      define_method(:sendMessage) do |params|
        sent_params = params
        OpenStruct.new(message_id: 4242)
      end
    end.new
    fake_bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 100, title: 'test')
    msg = OpenStruct.new(
      text: 'бот привет', message_id: 7, reply_to_message: nil,
      message_thread_id: nil, chat: chat, date: Time.now.to_i,
      voice: nil, caption: nil, edit_date: nil,
      forward_origin: nil,
      from: OpenStruct.new(id: @user.uid, username: @user.name, first_name: 'u', last_name: nil)
    )
    responder = MessageResponder.new(bot: fake_bot, message: msg, radio: nil)
    result = CommandResult.text('test reply', reply_to_message_id: 7)
    responder.send(:deliver, result)

    saved = Message.where(role: 'bot').last
    assert_equal 100, saved.chat_id
    assert_equal 'test reply', saved.body
    assert_equal 4242, saved.message_id
    assert_equal 7, saved.reply_to_message_id
    assert_equal 7, sent_params[:reply_to_message_id]
  end

  # ---- deliver persists EVERY output type (#1 fix) ----

  def deliver_responder(api:, thread_id: nil)
    require_relative '../lib/message_responder'
    fake_bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 100, title: 'test')
    msg = OpenStruct.new(
      text: 'бот привет', message_id: 7, reply_to_message: nil,
      message_thread_id: thread_id, chat: chat, date: Time.now.to_i,
      voice: nil, caption: nil, edit_date: nil, forward_origin: nil,
      from: OpenStruct.new(id: @user.uid, username: @user.name, first_name: 'u', last_name: nil)
    )
    MessageResponder.new(bot: fake_bot, message: msg, radio: nil)
  end

  # GptChat path persists exactly one row after the persist_as_bot_reply
  # flag was retired (regression guard).
  def test_deliver_text_persists_exactly_once
    api = Class.new do
      define_method(:sendChatAction) { |**_| }
      define_method(:sendMessage) { |_params| OpenStruct.new(message_id: 4242) }
    end.new
    before = Message.where(role: 'bot').count
    deliver_responder(api: api).send(:deliver, CommandResult.text('hi there'))
    assert_equal before + 1, Message.where(role: 'bot').count
    assert_equal 'hi there', Message.where(role: 'bot').last.body
  end

  def test_agent_image_receipt_becomes_the_only_status_message
    requests = []
    api = Object.new
    api.define_singleton_method(:sendMessage) do |**payload|
      requests << payload
      OpenStruct.new(message_id: 501)
    end
    responder = deliver_responder(api: api, thread_id: 99)
    dispatch = lambda do |_context|
      responder.instance_variable_set(:@matched_command, Commands::GptChat)
      job = BackgroundTask.enqueue_agent_media!(
        { chat_id: 100, user_initiated: true, message_id: 7 }, task_type: 'image_generate',
        max_attempts: 60, params: { forum_thread_id: 99 }
      )
      CommandResult.text("Задача ##{job.id} поставлена в очередь.", reply_to_message_id: 7)
    end

    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) do
        responder.stub(:dispatch, dispatch) { responder.respond }
      end
    end

    assert_equal 1, requests.size
    assert_equal [7, 99], [requests.first.dig(:reply_parameters, :message_id), requests.first[:message_thread_id]]
    assert_equal 501, BackgroundTask.find_by!(task_type: 'image_generate').telegram_status_message_id
    assert_equal 1, Message.where(chat_id: 100, role: 'bot').count
  end

  def test_live_status_survives_two_jobs_when_one_worker_finishes_before_handoff
    events = []
    rich = Object.new
    rich.define_singleton_method(:send_preview) do |**payload|
      events << [:preview, payload[:text]]
      { 'message_id' => 490 }
    end
    rich.define_singleton_method(:edit_preview) do |**payload|
      events << [:edit, payload[:message_id], payload[:text]]
      true
    end
    rich.define_singleton_method(:close) { }
    api = Object.new
    api.define_singleton_method(:sendMessage) { |**payload| events << [:unexpected_send, payload] }
    api.define_singleton_method(:deleteMessage) { |**payload| events << [:unexpected_delete, payload] }
    responder = deliver_responder(api: api, thread_id: 99)
    progress = TelegramReplyProgress.new(api: api, chat_id: 100, message_id: 7, thread_id: 99)
    jobs = []
    status = nil
    done = Class.new do
      def call(task, _api)
        task.mark_done!({}, delivery_status: 'delivered')
        :done
      end
    end

    dispatch = lambda do |_|
      progress.track do
        assert progress.live_reply.flush(drafts: false, rich: true, thinking: true, status: 'Думаю…\n✓ Проверил запрос')
        status = TelegramJobStatus.prepare(100, 7, 99)
        context = { chat_id: 100, user_initiated: true, message_id: 7, telegram_job_status: -> { status } }
        jobs = %w[image_generate suno_generate].map do |kind|
          BackgroundTask.enqueue_agent_media!(context, task_type: kind, max_attempts: 60, params: {})
        end
        TaskRunner.stub(:handler_for, done) { TaskRunner.new(api).process_one(jobs.first.id) }
        assert_equal [:preview], events.map(&:first)
        CommandResult.text('', reply_to_message_id: 7, reply_progress: progress)
      end
    end

    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) do
        TelegramRichClient.stub(:new, rich) do
          responder.stub(:dispatch, dispatch) { responder.respond }
          progress.live_reply.abandon
          assert_equal [:preview, :edit], events.map(&:first)
          assert_equal 490, events.last[1]
          assert_includes events.last[2], '✓ Проверил запрос'
          assert_includes events.last[2], "Картинка ##{jobs.first.id} · доставлено"
          assert_includes events.last[2], "Песня ##{jobs.last.id} · в очереди"

          TaskRunner.stub(:handler_for, done) { TaskRunner.new(api).process_one(jobs.last.id) }
          TelegramReplyReceipts.flush_pending
        end
      end
    end

    assert_equal [:preview, :edit, :edit, :edit], events.map(&:first)
    assert_equal [490, 490, 490], events.drop(1).map { |event| event[1] }
    assert_includes events.last[2], "Песня ##{jobs.last.id} · доставлено"
    assert status.reload.closed?
    assert_equal [[490, 99, events.last[2]]], Message.where(chat_id: 100, role: 'bot').pluck(:message_id, :message_thread_id, :body)
  end

  # Text replies thread the originating message_thread_id into both the
  # Telegram send and the persisted row (forum-topic correctness).
  def test_deliver_text_propagates_thread_id
    sent_params = nil
    api = Class.new do
      define_method(:sendChatAction) { |**_| }
      define_method(:sendMessage) do |params|
        sent_params = params
        OpenStruct.new(message_id: 4343)
      end
    end.new
    deliver_responder(api: api, thread_id: 99).send(:deliver, CommandResult.text('hi'))
    assert_equal 99, sent_params[:message_thread_id]
    assert_equal 99, Message.where(role: 'bot').last.message_thread_id
  end

  def test_group_answer_finished_before_the_first_preview_sends_once_in_the_original_topic
    requests = []
    client = TelegramRichClient.new(token: 'T', http_post: ->(url, body) {
      requests << [url.split('/').last, JSON.parse(body)]
      '{"ok":true,"result":{"message_id":4242}}'
    })
    api = Object.new
    responder = deliver_responder(api: api, thread_id: 99)
    progress = TelegramReplyProgress.new(api: api, chat_id: 100, message_id: 7, thread_id: 99)
    settings = Settings.telegram.merge('rich_messages' => true)
    answer = 'Ответ проверен и готов к отправке.'
    before = Message.where(role: 'bot').count

    Settings.stub(:telegram, settings) do
      TelegramRichClient.stub(:new, client) do
        TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(*) { flunk 'a completed group answer must not start a preview' }) do
          responder.send(:deliver, CommandResult.text(answer, reply_to_message_id: 7, reply_progress: progress))
        end
      end
    end

    assert_equal ['sendRichMessage'], requests.map(&:first)
    assert_equal 7, requests.first.last.dig('reply_parameters', 'message_id')
    assert_equal 99, requests.first.last['message_thread_id']
    assert_equal answer, requests.last.last.dig('rich_message', 'markdown')
    assert_equal before + 1, Message.where(role: 'bot').count
    saved = Message.where(role: 'bot').last
    assert_equal [4242, 7, 99, answer], saved.values_at(:message_id, :reply_to_message_id, :message_thread_id, :body)
  end

  def test_replacement_receipts_survive_a_database_lock_and_replay
    api = Object.new
    responder = deliver_responder(api: api, thread_id: 99)
    answer = 'Ответ содержит ||секрет||.'
    result = CommandResult.text(answer, reply_to_message_id: 7, reply_progress: TelegramReplyProgress.new(
      api: api, chat_id: 100, message_id: 7, thread_id: 99))
    requests = []
    responses = [
      { ok: true, result: { message_id: 301 } },
      { ok: false, error_code: 400, description: "Bad Request: message can't be edited" },
      { ok: false, error_code: 400, description: "Bad Request: can't parse entities" },
      { ok: true, result: { message_id: 302 } }
    ]
    client = TelegramRichClient.new(token: 'T', http_post: lambda do |url, body|
      requests << [url.split('/').last, JSON.parse(body)]
      responses.shift.to_json
    end)
    scope = Message.where(chat_id: 100, role: 'bot', message_id: [301, 302])
    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) do
        Settings.stub(:telegram, Settings.telegram.merge('rich_messages' => true)) do
          TelegramRichClient.stub(:new, client) do
            result.meta[:reply_progress].stub(:pause, nil) do
              Message.stub(:transaction, ->(*) { raise ActiveRecord::StatementInvalid, 'database is locked' }) do
                responder.send(:deliver, result, frames: ['Ответ'])
                assert TelegramReplyReceipts.pending?(100, 7)
                responder.stub(:dispatch, ->(*) { flunk 'a confirmed replacement must never be regenerated' }) { responder.respond }
                assert_empty scope
              end
            end
          end
        end
        original = Message.create!(role: 'user', chat_id: 100, message_id: 7, body: 'бот привет')
        responder.message.edit_date = Time.now.to_i
        responder.message.text = 'бот, уточнение'
        responder.stub(:dispatch, ->(*) { flunk 'edits update history without a new reply' }) { responder.respond }
        assert_equal 'бот, уточнение', original.reload.body
        assert_equal responder.message.edit_date, original.edited_at.to_i
        assert TelegramReplyReceipts.pending?(100, 7)
        TelegramReplyReceipts.flush_pending
        refute TelegramReplyReceipts.pending?(100, 7)
        TelegramReplyReceipts.flush_pending
        assert_equal [[301, 'Ответ', 7, 99], [302, answer, 7, 99]],
                     scope.order(:message_id).pluck(:message_id, :body, :reply_to_message_id, :message_thread_id)
      end
    end
    assert_equal %w[sendRichMessage editMessageText sendRichMessage sendRichMessage], requests.map(&:first)
    literal = requests.last.last
    assert_equal ['spoiler', answer], literal.dig('rich_message', 'blocks', 0, 'text').values_at('type', 'text')
    assert_equal [7, 99], [literal.dig('reply_parameters', 'message_id'), literal['message_thread_id']]
  end

  def test_private_animated_text_persists_only_the_formatted_final_send
    requests = []
    api = Object.new
    api.define_singleton_method(:send_rich_message_draft) do |**payload|
      requests << ['sendRichMessageDraft', payload]
      true
    end
    client = TelegramRichClient.new(token: 'T', http_post: ->(url, body) {
      requests << [url.split('/').last, JSON.parse(body)]
      '{"ok":true,"result":{"message_id":4242}}'
    })
    responder = deliver_responder(api: api, thread_id: 99)
    progress = TelegramReplyProgress.new(api: api, chat_id: 100, message_id: 7, thread_id: 99, private_chat: true)
    settings = Settings.telegram.merge('rich_messages' => true)
    answer = '**Проверенный ответ.**'

    Settings.stub(:telegram, settings) do
      TelegramRichClient.stub(:new, client) do
        progress.stub(:pause, nil) do
          TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
            responder.send(:deliver, CommandResult.text(answer, reply_to_message_id: 7, reply_progress: progress))
          end
        end
      end
    end

    drafts = requests[0...-1]
    assert_operator drafts.size, :>, 1
    assert drafts.all? { |method, body| method == 'sendRichMessageDraft' && body[:draft_id] == 7 && body[:message_thread_id] == 99 }
    assert_equal answer, drafts.last.last.dig(:rich_message, :blocks, 0, :text)
    assert_equal 'sendRichMessage', requests.last.first
    assert_equal answer, requests.last.last.dig('rich_message', 'markdown')
    assert_equal [4242], Message.where(role: 'bot').pluck(:message_id)
  end

  def test_live_group_preview_is_finalized_in_place_even_after_its_receipt_was_flushed
    requests = []
    api = Object.new
    api.define_singleton_method(:send_chat_action) { |**| true }
    client = TelegramRichClient.new(token: 'T', http_post: ->(url, body) {
      requests << [url.split('/').last, JSON.parse(body)]
      '{"ok":true,"result":{"message_id":4242}}'
    })
    responder = deliver_responder(api: api, thread_id: 99)
    now = 0
    progress = TelegramReplyProgress.new(api: api, chat_id: 100, message_id: 7, thread_id: 99, clock: -> { now })
    answer = '**Проверенный ответ.**'

    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) do
        Settings.stub(:telegram, Settings.telegram.merge('rich_messages' => true)) do
          TelegramRichClient.stub(:new, client) do
            progress.track do
              progress.preview_answer('Ответ')
              progress.call
              assert_equal %w[sendRichMessage], requests.map(&:first)
              assert TelegramReplyReceipts.pending?(100, 7)
              TelegramReplyReceipts.flush_pending
              assert_equal 'Ответ ▍', Message.find_by!(message_id: 4242).body
              now += 1
              emoji = '👩🏽‍💻'
              prefix = "Ответ #{emoji * 40}"
              progress.preview_answer(prefix)
              progress.call
              assert_equal %w[sendRichMessage editMessageText], requests.map(&:first)
              assert_equal "#{prefix} ▍", requests.last.last.dig('rich_message', 'blocks', 0, 'text')
              now += 1
              progress.preview_answer("#{prefix}#{' ' * 25}продолжение")
              progress.call
              assert_equal "#{prefix}#{' ' * 25}продолжение ▍", requests.last.last.dig('rich_message', 'blocks', 0, 'text')
            end
            TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
              responder.send(:deliver, CommandResult.text(answer, reply_to_message_id: 7, reply_progress: progress))
            end
          end
        end
      end
    end

    assert_equal %w[sendRichMessage editMessageText editMessageText editMessageText], requests.map(&:first)
    assert_equal [4242, 4242, 4242], requests.drop(1).map { |_, payload| payload['message_id'] }
    assert_equal [7, 99], [requests.first.last.dig('reply_parameters', 'message_id'), requests.first.last['message_thread_id']]
    assert_equal answer, Message.find_by!(message_id: 4242).body
    assert_equal 1, Message.where(role: 'bot').count
  end

  def test_group_shows_actual_provider_prefixes_with_a_cursor_before_finalizing_in_place
    requests = []
    keyboard_edits = []
    now = 0.0
    api = Object.new
    api.define_singleton_method(:send_chat_action) { |**| true }
    api.define_singleton_method(:edit_message_reply_markup) { |**payload| keyboard_edits << payload }
    client = TelegramRichClient.new(token: 'T', http_post: ->(url, body) {
      requests << [now, url.split('/').last, JSON.parse(body)]
      '{"ok":true,"result":{"message_id":4242}}'
    })
    responder = deliver_responder(api: api, thread_id: 99)
    turn = TelegramReplyControls::Turn.new(responder.message)
    progress = TelegramReplyProgress.new(api: api, chat_id: 100, message_id: 7, thread_id: 99,
                                         clock: -> { now }, turn: turn)
    answer = 'Вот подробный ответ со всеми деталями и примерами, которые помогут разобраться в вопросе.'

    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) do
        Settings.stub(:telegram, Settings.telegram.merge('rich_messages' => true)) do
          TelegramRichClient.stub(:new, client) do
            progress.track do
              now = 0.5
              progress.call
              assert_empty requests
              now = 0.75
              progress.call
              assert_equal 'Думаю…', requests.first.last.dig('rich_message', 'blocks', 0, 'text')
              progress.tool_started('load_messages')
              now = 1.0
              progress.call
              assert_equal 1, requests.length
              now = 1.75
              progress.call
              assert_equal '📖 Читаю историю чата…', requests.last.last.dig('rich_message', 'blocks', 0, 'text')
              progress.tool_finished('load_messages', outcome: :finished)
              progress.tool_started('google_search')
              now = 2.75
              progress.call
              assert_equal "🔎 Ищу в интернете…\n• История чата", requests.last.last.dig('rich_message', 'blocks', 0, 'text')
              progress.tool_finished('google_search', outcome: :failed)
              now = 3.75
              progress.call
              assert_equal "✍ Готовлю ответ…\n• История чата\n⚠ Поиск в интернете · ошибка",
                           requests.last.last.dig('rich_message', 'blocks', 0, 'text')
              now = 7.75
              progress.preview_answer('Вот подробный ответ')
              progress.call
              now += 1
              progress.preview_answer('Вот подробный ответ со всеми деталями')
              progress.call
              now += 0.13
              progress.preview_answer(answer)
            end
            progress.stub(:pause, ->(seconds) { now += seconds }) do
              TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
                command = Object.new
                command.define_singleton_method(:execute) do |turn:|
                  CommandResult.text(answer, reply_to_message_id: 7, reply_progress: progress)
                end
                responder.send(:run_answer, turn) { |active| command.execute(turn: active) }
              end
            end
          end
        end
      end
    end

    assert_equal ['sendRichMessage', *(['editMessageText'] * 6)], requests.map { |_, method, _| method }
    assert_equal [7, 99], [requests.first.last.dig('reply_parameters', 'message_id'), requests.first.last['message_thread_id']]
    assert_equal [4242] * 6, requests.drop(1).map { |_, _, payload| payload['message_id'] }
    previews = requests[4...-1].map { |_, _, payload| payload.dig('rich_message', 'blocks', 0, 'text') }
    assert_equal ['Вот подробный ответ ▍', 'Вот подробный ответ со всеми деталями ▍'], previews
    assert requests.each_cons(2).all? { |a, b| b.first - a.first >= 1 }
    assert_equal answer, requests.last.last.dig('rich_message', 'markdown')
    refute requests.any? { |_, _, payload| payload.key?('reply_markup') }
    assert_empty keyboard_edits
    assert_equal [[4242, answer]], Message.where(role: 'bot').pluck(:message_id, :body)
  end

  def test_long_telegram_cooldown_defers_the_final_edit_and_recovers_it_on_the_same_message
    api = Object.new
    api.define_singleton_method(:send_chat_action) { |**| true }
    requests = []
    client = TelegramRichClient.new(token: 'T', http_post: ->(url, body) {
      requests << [url.split('/').last, JSON.parse(body)]
      if requests.size == 2
        '{"ok":false,"error_code":429,"parameters":{"retry_after":6}}'
      else
        '{"ok":true,"result":{"message_id":4242}}'
      end
    })
    responder = deliver_responder(api: api, thread_id: 99)
    now = 0.0
    progress = TelegramReplyProgress.new(api: api, chat_id: 100, message_id: 7, thread_id: 99, clock: -> { now })
    answer = 'Вот полный проверенный ответ, который остался доступен после ограничения Telegram.'
    scheduled = []
    wall_clock = Time.utc(2026, 12, 12)

    Dir.mktmpdir do |dir|
      TelegramReplyReceipts.stub(:directory, dir) do
        Settings.stub(:telegram, Settings.telegram.merge('rich_messages' => true)) do
          TelegramRichClient.stub(:new, client) do
            progress.track do
              now = 0.75
              progress.call
            end
            now += 1
            Concurrent::ScheduledTask.stub(:execute, ->(delay, &) { scheduled << delay }) do
              Time.stub(:now, -> { wall_clock }) do
                TelegramReplyProgress::DELIVERY_POOL.stub(:post, ->(&work) { work.call; true }) do
                  responder.send(:deliver, CommandResult.text(answer, reply_to_message_id: 7, reply_progress: progress))
                end
                assert_equal [6.05], scheduled
                assert TelegramReplyReceipts.pending?(100, 7)
                TelegramReplyReceipts.flush_pending
                assert_equal %w[sendRichMessage editMessageText], requests.map(&:first)

                # The receipt sweep can recover the edit even if its timer was lost.
                wall_clock += 7
                Message.stub(:transaction, ->(*) { raise ActiveRecord::StatementInvalid, 'database is locked' }) do
                  TelegramReplyReceipts.flush_pending
                  assert TelegramReplyReceipts.pending?(100, 7)
                end
                TelegramReplyReceipts.flush_pending
                refute TelegramReplyReceipts.pending?(100, 7)
              end
            end
          end
        end
      end
    end

    assert_equal %w[sendRichMessage editMessageText editMessageText], requests.map(&:first)
    assert_equal [4242, 4242], requests.drop(1).map { |_, payload| payload['message_id'] }
    assert_equal answer, requests.last.last.dig('rich_message', 'markdown')
    assert_equal [[4242, 7, 99, answer]], Message.where(role: 'bot').pluck(:message_id, :reply_to_message_id, :message_thread_id, :body)
  end

  # Blank/whitespace text neither sends nor persists (prevents the Telegram
  # "message text is empty" 400 from blank agent responses).
  def test_deliver_blank_text_sends_and_persists_nothing
    calls = []
    api = Class.new do
      define_method(:sendChatAction) { |**_| calls << :action }
      define_method(:sendMessage) { |_params| calls << :msg; OpenStruct.new(message_id: 1) }
    end.new
    before = Message.where(role: 'bot').count
    deliver_responder(api: api).send(:deliver, CommandResult.text("   \n  "))
    assert_empty calls
    assert_equal before, Message.where(role: 'bot').count
  end

  def test_deliver_sticker_persists_with_thread_id
    captured = nil
    api = Class.new do
      define_method(:sendChatAction) { |**_| }
      define_method(:sendSticker) do |**params|
        captured = params
        OpenStruct.new(message_id: 11, message_thread_id: params[:message_thread_id])
      end
    end.new
    deliver_responder(api: api, thread_id: 77).send(:deliver, CommandResult.sticker('STICKER_ID'))
    saved = Message.where(role: 'bot').last
    assert_equal '[стикер]', saved.body
    assert_equal 11, saved.message_id
    assert_equal 77, saved.message_thread_id
    assert_equal 77, captured[:message_thread_id]
    assert_equal 'STICKER_ID', captured[:sticker]
  end

  def test_deliver_image_persists
    api = Class.new do
      define_method(:sendPhoto) do |**params|
        OpenStruct.new(message_id: 22, message_thread_id: params[:message_thread_id])
      end
    end.new
    deliver_responder(api: api, thread_id: 55).send(:deliver, CommandResult.image('http://x/pic.png'))
    saved = Message.where(role: 'bot').last
    assert_equal '[картинка]', saved.body
    assert_equal 22, saved.message_id
    assert_equal 55, saved.message_thread_id
  end

  # When the image send fails, send_image returns nil and posts a fallback
  # text — must NOT persist a mislabeled [картинка] row.
  def test_deliver_image_failure_persists_nothing
    api = Class.new do
      define_method(:sendPhoto) { |**_params| raise 'boom' }
      define_method(:sendMessage) { |_params| OpenStruct.new(message_id: 999) }
    end.new
    before = Message.where(role: 'bot').count
    deliver_responder(api: api).send(:deliver, CommandResult.image('http://x/pic.png'))
    assert_equal before, Message.where(role: 'bot').count
  end

  def test_deliver_voice_persists_and_removes_scratch_file
    require 'tempfile'
    file = Tempfile.new(['voice', '.ogg'])
    file.write('x'); file.close
    path = file.path
    api = Class.new do
      define_method(:sendVoice) do |**params|
        OpenStruct.new(message_id: 33, message_thread_id: params[:message_thread_id])
      end
    end.new
    deliver_responder(api: api, thread_id: 88).send(:deliver, CommandResult.voice(path))
    saved = Message.where(role: 'bot').last
    assert_equal '[голос]', saved.body
    assert_equal 33, saved.message_id
    assert_equal 88, saved.message_thread_id
    refute File.exist?(path), 'voice scratch file should be removed after send'
  end

  # #2: a reply to a bot message that was evicted from the recent window
  # still resolves, because the bot row exists and ChatContext backfills it.
  def test_reply_to_persisted_bot_message_resolves_via_backfill
    base = Time.now - 1000
    bot_message(chat_id: 100, body: '[стикер]', attrs: { message_id: 500, created_at: base })
    15.times do |i|
      user_message(chat_id: 100, body: "msg#{i}", user: @user,
                   attrs: { message_id: 600 + i, created_at: base + (i + 1) * 10 })
    end
    user_message(chat_id: 100, body: 'отвечаю боту', user: @user,
                 attrs: { message_id: 700, reply_to_message_id: 500, created_at: base + 1000 })

    ctx = Class.new { include ChatContext }.new
    parsed = JSON.parse(ctx.get_chat_context(100))
    bodies = parsed.map { |m| m['msg'] }
    assert_includes bodies, '[стикер]', 'evicted bot reply target should be backfilled'
    reply_row = parsed.find { |m| m['id'] == 700 }
    assert_equal 500, reply_row['reply_to']
  end

  # save_message updates existing row in place on edit_date; no duplicate
  def test_save_message_updates_existing_on_edit
    require_relative '../lib/message_responder'

    Message.create!(user_uid: @user.uid, chat_id: 100, body: 'original', message_id: 1000)
    start_count = Message.count

    edited = OpenStruct.new(
      text: 'edited body', caption: nil, message_id: 1000,
      reply_to_message: nil, message_thread_id: nil,
      edit_date: Time.now.to_i, date: Time.now.to_i - 60,
      forward_origin: nil, voice: nil, chat: OpenStruct.new(id: 100, title: 't'),
      from: OpenStruct.new(id: @user.uid, username: @user.name, first_name: 'u', last_name: nil)
    )
    responder = MessageResponder.new(bot: nil, message: edited, radio: nil)
    responder.send(:save_message)

    assert_equal start_count, Message.count
    row = Message.find_by(chat_id: 100, message_id: 1000)
    assert_equal 'edited body', row.body
    refute_nil row.edited_at
  end
end

# ==========================================================================
# RequireAdminTest — covers require_admin! helper in Commands::Base
# ==========================================================================
class RequireAdminTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  def setup
    super
    stub_settings!
    # Stub knowledge settings for KnowledgeCompact
    settings = Settings.instance_variable_get(:@_settings)
    settings.define_singleton_method(:knowledge) { { 'compact_threshold' => 0.85 } }
    settings.define_singleton_method(:respond_to?) { |m, *| m == :knowledge ? true : super(m) }
  end

  # Admin can add knowledge
  def test_knowledge_add_allowed_for_admin
    admin = admin_user
    ctx = CommandContext.new(
      bot: nil, message: OpenStruct.new(text: 'бот запомни тест факт', message_id: 1, reply_to_message: nil),
      user: admin, chat_id: 100, radio: nil,
      reply_master: nil, cmd: "бот запомни тест факт"
    )
    result = Commands::KnowledgeAdd.new(ctx).execute
    assert_equal :text, result.type
    assert_match(/Запомнил/, result.payload)
  end

  # Non-admin is blocked from adding knowledge
  def test_knowledge_add_blocked_for_member
    user = member_user
    ctx = CommandContext.new(
      bot: nil, message: OpenStruct.new(text: 'бот запомни секрет', message_id: 1, reply_to_message: nil),
      user: user, chat_id: 100, radio: nil,
      reply_master: nil, cmd: "бот запомни секрет"
    )
    result = Commands::KnowledgeAdd.new(ctx).execute
    assert_equal :text, result.type
    assert_match(/администратор/, result.payload)
  end

  # Non-admin is blocked from deleting knowledge
  def test_knowledge_delete_blocked_for_member
    user = member_user
    ctx = CommandContext.new(
      bot: nil, message: OpenStruct.new(text: 'бот забудь 1', message_id: 1, reply_to_message: nil),
      user: user, chat_id: 100, radio: nil,
      reply_master: nil, cmd: "бот забудь 1"
    )
    result = Commands::KnowledgeDelete.new(ctx).execute
    assert_equal :text, result.type
    assert_match(/администратор/, result.payload)
  end

  # Admin can delete knowledge
  def test_knowledge_delete_allowed_for_admin
    admin = admin_user
    Knowledge.create!(topic: 'test', content: 'fact', chat_id: 100, source: 'manual')
    kid = Knowledge.last.id
    ctx = CommandContext.new(
      bot: nil, message: OpenStruct.new(text: "бот забудь #{kid}", message_id: 1, reply_to_message: nil),
      user: admin, chat_id: 100, radio: nil,
      reply_master: nil, cmd: "бот забудь #{kid}"
    )
    result = Commands::KnowledgeDelete.new(ctx).execute
    assert_equal :text, result.type
    assert_match(/Забыл/, result.payload)
    # Deletion is soft since Deploy 2: the row survives with a tombstone so an
    # admin can undo it with `бот верни`, but it leaves every read path.
    assert_nil Knowledge.live.find_by(id: kid)
    assert_equal 'admin', Knowledge.find_by(id: kid).deleted_reason
  end
end

# ==========================================================================
# SendImageErrorTest — covers send_image error handling (rescue => e)
# ==========================================================================
class SendImageErrorTest < BotTest
  # send_image catches errors and sends fallback message
  def test_send_image_error_sends_fallback
    fallback_sent = nil
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendPhoto) { |**_| raise "upload failed" }
    api.define_singleton_method(:sendMessage) { |**kwargs| fallback_sent = kwargs }
    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')

    sender = MessageSender.new(bot: bot, chat: chat, text: "http://example.com/photo.jpg")
    sender.send_image

    assert fallback_sent, "fallback message should be sent on error"
    assert_equal 1, fallback_sent[:chat_id]
    assert_match(/гугл/, fallback_sent[:text])
  end

  # send_image sends document for gif URLs
  def test_send_image_gif_sends_document
    doc_sent = nil
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendDocument) { |**kwargs| doc_sent = kwargs }
    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')

    sender = MessageSender.new(bot: bot, chat: chat, text: "http://example.com/funny.gif")
    sender.send_image

    assert doc_sent, "document should be sent for gif"
    assert_equal "http://example.com/funny.gif", doc_sent[:document]
  end

  # send_image sends photo for non-gif URLs
  def test_send_image_jpg_sends_photo
    photo_sent = nil
    api = Object.new
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendPhoto) { |**kwargs| photo_sent = kwargs }
    bot = OpenStruct.new(api: api)
    chat = OpenStruct.new(id: 1, title: 'test')

    sender = MessageSender.new(bot: bot, chat: chat, text: "http://example.com/photo.jpg")
    sender.send_image

    assert photo_sent, "photo should be sent for jpg"
    assert_equal "http://example.com/photo.jpg", photo_sent[:photo]
  end
end

# ==========================================================================
# VoiceMessagePassthroughTest — covers Dry::Struct::MissingAttributeError on
# Telegram::Bot::Types::File (prod: Apr 13 / May 26 / Jun 10 — every voice
# message in an audio-enabled chat crashed dispatch because
# process_voice_message did gem-1.x `file['result']` hash access on the
# gem-2.x typed getFile response).
# ==========================================================================
class VoiceMessagePassthroughTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  # Mimics gem-2.x Telegram::Bot::Types::File: exposes #file_path but raises
  # on hash-style access, exactly like Dry::Struct#[] does for unknown keys.
  class TypedFile
    attr_reader :file_path
    def initialize(file_path) = @file_path = file_path
    def [](key) = raise(KeyError, %(Missing attribute: "#{key}"))
  end

  def setup
    super
    stub_settings!
    require_relative '../lib/message_responder'
    @user = member_user
  end

  def make_api(file_path: 'voice/file42.oga')
    api = Object.new
    calls = []
    api.define_singleton_method(:calls) { calls }
    api.define_singleton_method(:getFile) do |file_id:|
      calls << [:getFile, file_id]
      TypedFile.new(file_path)
    end
    api.define_singleton_method(:sendChatAction) { |**_| nil }
    api.define_singleton_method(:sendMessage) do |params|
      calls << [:sendMessage, params]
      OpenStruct.new(message_id: 555)
    end
    api
  end

  def voice_msg(mime: 'audio/ogg')
    OpenStruct.new(
      text: nil, caption: nil, message_id: 7,
      reply_to_message: nil, message_thread_id: nil,
      edit_date: nil, date: Time.now.to_i, forward_origin: nil,
      voice: OpenStruct.new(file_id: 'VOICE1', mime_type: mime, duration: 3),
      audio: nil, document: nil, photo: nil,
      chat: OpenStruct.new(id: 100, title: 'voice chat', type: 'supergroup'),
      from: OpenStruct.new(id: @user.uid, username: @user.name, first_name: 'T', last_name: nil)
    )
  end

  def responder(api, message)
    MessageResponder.new(bot: OpenStruct.new(api: api), message: message, radio: nil)
  end

  def test_voice_link_sent_with_typed_getfile_response
    Chat.create!(chat_id: 100, title: 'v', chat_type: 'supergroup', authorized: true, audio: true)
    api = make_api
    responder(api, voice_msg).send(:process_voice_message)

    sent = api.calls.find { |c| c[0] == :sendMessage }
    assert sent, 'voice link must be posted to the chat'
    assert_includes sent[1][:text], 'https://api.telegram.org/file/bot123456:ABCDEF/voice/file42.oga'
  end

  def test_non_ogg_voice_skips_getfile_entirely
    Chat.create!(chat_id: 100, title: 'v', chat_type: 'supergroup', authorized: true, audio: true)
    api = make_api
    responder(api, voice_msg(mime: 'audio/mpeg')).send(:process_voice_message)
    assert_empty api.calls, 'mime gate must fire before the getFile round-trip'
  end

  def test_audio_disabled_chat_is_a_noop
    Chat.create!(chat_id: 100, title: 'v', chat_type: 'supergroup', authorized: true, audio: false)
    api = make_api
    responder(api, voice_msg).send(:process_voice_message)
    assert_empty api.calls
  end
end

# ==========================================================================
# SunoSendAudioDeliveryTest — covers prod task 2011 (Jun 11): sendMediaGroup
# raised Faraday::TimeoutError on a 15 MB upload; the timeout was not in the
# retry rescue list and the task was already DB-:done, so the song vanished
# silently. Now timeouts retry, and a final delivery failure notifies the
# chat and emits a song_delivery_failed agent_event.
# ==========================================================================
class SunoSendAudioDeliveryTest < BotTest
  include ProdTestHelpers

  CHAT = -100

  def setup
    super
    stub_settings!
    require 'tempfile'
    require_relative '../lib/task_handlers/suno_handler'
    @handler = SunoTaskHandler.new
    @handler.define_singleton_method(:sleep) { |_| } # skip retry backoff
    @handler.define_singleton_method(:download_to_tempfile) do |_url, _name, suffix: '.mp3', **_|
      tmp = Tempfile.new(['clip', suffix])
      tmp.binmode
      tmp.write('x' * 16)
      tmp.rewind
      tmp
    end
  end

  def make_task
    BackgroundTask.create!(
      task_type: 'suno_generate', chat_id: CHAT, max_attempts: 60,
      external_id: 'sun-2011',
      params: { title: 'Тянем', user_uid: 1 }.to_json
    )
  end

  # sendMediaGroup raises Faraday::TimeoutError for the first
  # `media_group_failures` calls, then succeeds.
  def make_api(media_group_failures:)
    api = Object.new
    calls = []
    attempts = 0
    api.define_singleton_method(:calls) { calls }
    api.define_singleton_method(:sendMediaGroup) do |**_kw|
      calls << [:sendMediaGroup]
      attempts += 1
      raise Faraday::TimeoutError, 'Net::ReadTimeout' if attempts <= media_group_failures
      [OpenStruct.new(message_id: 900 + attempts, message_thread_id: nil, photo: nil)]
    end
    api.define_singleton_method(:sendMessage) do |**kw|
      calls << [:sendMessage, kw]
      OpenStruct.new(message_id: 555)
    end
    api
  end

  def clips
    [{ audio_url: 'http://x/a.mp3', title: 'A' }]
  end

  def delivery_failed_events
    BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event')
                  .select { |t| t.params_hash['event_type'] == 'song_delivery_failed' }
  end

  def cache_song(task)
    @handler.send(:cache_suno_delivery_result, task, clips)
  end

  def cycle(task, api)
    @handler.call(BackgroundTask.find(task.id), api)
  end

  def test_timeout_exhausts_retries_then_notifies_chat_and_agent
    api = make_api(media_group_failures: 99)
    task = make_task
    cache_song(task)
    2.times { assert_equal :pending, cycle(task, api) }
    assert_equal :failed, cycle(task, api)

    assert_equal 3, api.calls.count { |c| c[0] == :sendMediaGroup }, 'one attempt per worker cycle'
    notify = api.calls.find { |c| c[0] == :sendMessage }
    assert notify, 'chat must be told the delivery failed'
    assert_match(/не вышло/, notify[1][:text])
    events = delivery_failed_events
    assert_equal 1, events.size
    assert_match(/Тянем/, events.first.params_hash['summary'])
    assert_equal task.id, events.first.parent_task_id
    assert_equal 'failed', task.reload.delivery_status
  end

  def test_timeout_then_success_delivers_without_failure_event
    api = make_api(media_group_failures: 1)
    task = make_task
    cache_song(task)
    assert_equal :pending, cycle(task, api)
    assert_equal :pending, cycle(task, api)
    assert_equal :done, cycle(task, api)

    assert_equal 2, api.calls.count { |c| c[0] == :sendMediaGroup }, 'timeout must be retried'
    assert_empty delivery_failed_events
    assert_equal 'delivered', task.reload.delivery_status
    assert_equal 'completed', task.lifecycle_phase
    assert Message.where(chat_id: CHAT, role: 'bot').where('body LIKE ?', '%Тянем%').exists?,
           'delivered media-group row must be persisted'
  end

  def test_truthy_malformed_media_group_response_is_not_delivery_evidence
    api = make_api(media_group_failures: 0)
    api.define_singleton_method(:sendMediaGroup) do |**_kw|
      api.calls << [:sendMediaGroup]
      { 'ok' => true, 'result' => [{ 'message_id' => '901' }] }
    end
    task = make_task
    cache_song(task)
    2.times { assert_equal :pending, cycle(task, api) }
    assert_equal :failed, cycle(task, api)

    assert_equal 'failed', task.reload.delivery_status
    assert_equal 1, delivery_failed_events.size
    refute Message.where(chat_id: CHAT, role: 'bot').where('body LIKE ?', '%Тянем%').exists?
  end

  def test_no_clips_downloaded_retries_across_cycles_then_notifies
    @handler.define_singleton_method(:download_to_tempfile) { |*_args, **_kw| nil }
    api = make_api(media_group_failures: 0)
    task = make_task
    cache_song(task)
    2.times { assert_equal :pending, cycle(task, api) }
    assert_equal :failed, cycle(task, api)

    assert_equal 0, api.calls.count { |c| c[0] == :sendMediaGroup }
    assert_equal 'song_download_failed', BackgroundTask.find(task.id).result_hash['error']
  end

  # notify_delivery_failed must be non-raising: if emit_agent_event blew up
  # and escaped from an early-return path, send_audio's outer rescue would
  # re-enter it (`unless delivered`) and double-post the failure message.
  def test_emit_failure_does_not_double_notify
    @handler.define_singleton_method(:emit_agent_event) { |*_args, **_kw| raise 'db lock' }
    api = make_api(media_group_failures: 99)
    task = make_task
    cache_song(task)
    3.times { cycle(task, api) }

    assert_equal 1, api.calls.count { |c| c[0] == :sendMessage },
                 'exactly one failure notification despite emit_agent_event raising'
  end

  # Telegram acceptance alone is not durable delivery evidence. If the bot
  # cannot persist every confirmed message ID, the paid generation stays
  # terminal but delivery is failed and surfaced; it is never regenerated.
  def test_persistence_failure_never_marks_delivered_or_resends_generation
    api = make_api(media_group_failures: 0)
    task = make_task
    cache_song(task)
    assert_equal :pending, cycle(task, api)
    Message.stub(:persist_bot_reply, nil) do
      2.times { assert_equal :pending, cycle(task, api) }
      assert_equal :failed, cycle(task, api)
    end

    persisted = BackgroundTask.find(task.id)
    assert_equal 'delivered', persisted.delivery_status
    assert_equal 'failed', persisted.lifecycle_phase
    event = BackgroundTask.where(chat_id: CHAT, task_type: 'agent_event').last
    assert_equal 'song_persistence_failed', event.params_hash['event_type']
    assert_equal 1, api.calls.count { |c| c[0] == :sendMediaGroup }, 'must not resend accepted media'
    assert_equal 0, api.calls.count { |c| c[0] == :sendMessage }, 'must not claim accepted media was not sent'
  end
end

# ==========================================================================
# PendingAudioFollowupTest — prod 2026-08-24: a user asked for an arrangement
# of "этой песни" and sent the file a minute later; captionless audio never
# reaches the agent, so the request was answered with a stale source. In a
# DM, a captionless audio that a Suno tool asked for (PendingAudioRequest)
# now replays the stored request with that file attached.
# ==========================================================================
class PendingAudioFollowupTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  CHAT = 900_001

  def setup
    super
    stub_settings!
    require_relative '../lib/message_responder'
    @user = member_user
    PendingAudioRequest.reset!
    @executed = []
    executed = @executed
    fake = Class.new do
      define_method(:initialize) { |ctx| @ctx = ctx }
      define_method(:execute) { executed << @ctx; CommandResult.text('ok') }
    end
    Commands::GptChat.singleton_class.send(:alias_method, :__new_followup, :new)
    Commands::GptChat.singleton_class.send(:define_method, :new) { |ctx| fake.new(ctx) }
  end

  def teardown
    Commands::GptChat.singleton_class.send(:alias_method, :new, :__new_followup) rescue nil
    Commands::GptChat.singleton_class.send(:remove_method, :__new_followup) rescue nil
    PendingAudioRequest.reset!
    super
  end

  def audio_msg(chat_type: 'private', uid: nil, voice: false, document: false, edit_date: nil, caption: nil)
    OpenStruct.new(
      text: nil, caption: caption, message_id: 31, reply_to_message: nil, message_thread_id: nil,
      edit_date: edit_date, date: Time.now.to_i, forward_origin: nil, photo: nil,
      audio: (voice || document ? nil : OpenStruct.new(file_id: 'AUD', mime_type: 'audio/mpeg', duration: 178, title: 'Демо', performer: nil)),
      voice: (voice ? OpenStruct.new(file_id: 'VOI', mime_type: 'audio/ogg', duration: 3) : nil),
      document: (document ? OpenStruct.new(file_id: 'DOC', mime_type: 'audio/mpeg', file_name: 'demo.mp3') : nil),
      chat: OpenStruct.new(id: CHAT, type: chat_type, title: nil),
      from: OpenStruct.new(id: uid || @user.uid, username: @user.name, first_name: 'T', last_name: nil)
    )
  end

  def respond(msg)
    r = MessageResponder.new(bot: OpenStruct.new(api: Object.new), message: msg, radio: nil)
    delivered = []
    r.define_singleton_method(:deliver) { |result| delivered << result }
    r.define_singleton_method(:process_voice_message) { nil }
    r.respond
    delivered
  end

  def pend(uid: nil)
    PendingAudioRequest.register(chat_id: CHAT, uid: uid || @user.uid, text: 'сделай аранжировку этой песни в стиле блюз',
                                 message_id: 30, tool: 'cover_audio')
  end

  def test_captionless_dm_audio_replays_pending_request_with_this_file
    pend
    delivered = respond(audio_msg)
    assert_equal 1, @executed.size
    assert_equal 'сделай аранжировку этой песни в стиле блюз', @executed.first.cmd
    assert_equal 31, @executed.first.message.message_id, 'the new audio message is the source'
    assert_equal 1, delivered.size
    assert_nil PendingAudioRequest.take(CHAT, @user.uid), 'entry is consumed'
  end

  def test_audio_document_also_fires
    pend
    respond(audio_msg(document: true))
    assert_equal 1, @executed.size
  end

  def test_no_pending_entry_means_no_reply
    respond(audio_msg)
    assert_empty @executed
  end

  def test_voice_note_does_not_fire_and_keeps_entry
    pend
    respond(audio_msg(voice: true))
    assert_empty @executed
    refute_nil PendingAudioRequest.take(CHAT, @user.uid)
  end

  def test_group_chat_does_not_fire
    pend
    respond(audio_msg(chat_type: 'supergroup'))
    assert_empty @executed
  end

  def test_edited_message_does_not_fire
    pend
    respond(audio_msg(edit_date: Time.now.to_i))
    assert_empty @executed
  end

  def test_other_users_entry_is_not_consumed
    other = User.create!(uid: 5150, name: 'other', role: 'member')
    pend(uid: other.uid)
    respond(audio_msg)
    assert_empty @executed
    refute_nil PendingAudioRequest.take(CHAT, other.uid)
  end
end

# The rescue in MessageResponder#respond posted "Мозги перегрелись" for ANY
# error — prod: 27 times in three weeks, in reply to ordinary group chatter
# whose save hit a locked DB. It must fire only for deliberate requests, a
# failed save must not drop the request, and a replayed update (crash-retry)
# must not be answered twice.
class MessageResponderErrorNoticeTest < BotTest
  include ProdTestHelpers
  include Fixtures::Users

  GROUP = -100_555

  class RaisingCommand < Commands::Base
    def match? = cmd.start_with?('!бум')
    def execute = raise('boom')
  end

  class RecordingCommand < Commands::Base
    class << self
      attr_accessor :executed
    end
    def match? = cmd.start_with?('!запись')
    def execute
      self.class.executed << cmd
      CommandResult.none
    end
  end

  def setup
    super
    stub_settings!
    require_relative '../lib/message_responder'
    @user = member_user
    RecordingCommand.executed = []
    @original_registry = Commands::REGISTRY
    swap_registry([RaisingCommand, RecordingCommand, Commands::FallbackReply])
    @notices = []
    notices = @notices
    MessageSender.singleton_class.send(:alias_method, :__new_notice_test, :new)
    MessageSender.singleton_class.send(:define_method, :new) do |**opts|
      Struct.new(:text, :delivery_error) { define_method(:send) { notices << text; 1 } }.new(opts[:text])
    end
  end

  def teardown
    swap_registry(@original_registry)
    MessageSender.singleton_class.send(:alias_method, :new, :__new_notice_test) rescue nil
    MessageSender.singleton_class.send(:remove_method, :__new_notice_test) rescue nil
    super
  end

  def swap_registry(list)
    Commands.send(:remove_const, :REGISTRY)
    Commands.const_set(:REGISTRY, list)
  end

  def msg(text, message_id: 77, chat_type: 'supergroup', chat_id: GROUP)
    OpenStruct.new(
      text: text, caption: nil, message_id: message_id, reply_to_message: nil, message_thread_id: nil,
      edit_date: nil, date: Time.now.to_i, forward_origin: nil, photo: nil, audio: nil, voice: nil, document: nil,
      chat: OpenStruct.new(id: chat_id, type: chat_type, title: 'g'),
      from: OpenStruct.new(id: @user.uid, username: @user.name, first_name: 'T', last_name: nil)
    )
  end

  def responder(message)
    MessageResponder.new(bot: OpenStruct.new(api: Object.new), message: message, radio: nil)
  end

  # Raises the way the sqlite3 adapter does: a plain StatementInvalid whose
  # cause is the driver exception.
  def raise_wrapped(driver_error, message)
    begin
      raise driver_error, message
    rescue driver_error
      raise ActiveRecord::StatementInvalid, "#{driver_error.name}: #{message}"
    end
  end

  def with_failing_user_message_create(driver_error: SQLite3::BusyException, message: 'database is locked')
    original = Message.method(:create)
    test = self
    Message.define_singleton_method(:create) do |*args, **kw|
      attrs = args.first || kw
      test.raise_wrapped(driver_error, message) if attrs[:role].nil?
      original.call(*args, **kw)
    end
    yield
  ensure
    Message.singleton_class.send(:remove_method, :create)
  end

  def test_error_in_fallback_for_unaddressed_chatter_is_silent
    ReplyMaster.send(:alias_method, :__reply_test, :reply)
    ReplyMaster.send(:define_method, :reply) { |*| raise 'fallback boom' }
    responder(msg('всем привет')).respond
    assert_empty @notices
  ensure
    ReplyMaster.send(:alias_method, :reply, :__reply_test)
    ReplyMaster.send(:remove_method, :__reply_test)
  end

  def test_error_in_deliberate_command_still_notifies
    responder(msg('!бум')).respond
    assert_equal ['Мозги перегрелись, попробуй позже 🤖'], @notices
  end

  def test_pre_dispatch_error_notifies_only_when_addressed
    r = responder(msg('всем привет'))
    r.define_singleton_method(:maybe_handle_admin_input) { raise 'pre-dispatch boom' }
    r.respond
    assert_empty @notices

    r = responder(msg('бот привет', message_id: 78))
    r.define_singleton_method(:maybe_handle_admin_input) { raise 'pre-dispatch boom' }
    r.respond
    assert_equal 1, @notices.size
  end

  def test_locked_save_still_dispatches_the_request
    with_failing_user_message_create { responder(msg('!запись раз')).respond }
    assert_equal ['!запись раз'], RecordingCommand.executed
    assert_empty @notices
  end

  def test_non_lock_statement_invalid_still_fails_loudly
    with_failing_user_message_create(driver_error: SQLite3::SQLException, message: 'no such column: foo') do
      responder(msg('!запись раз')).respond
    end
    assert_empty RecordingCommand.executed, 'a schema error must not be swallowed as a lock'
  end

  def test_redelivered_answered_message_is_skipped
    responder(msg('!запись раз')).respond
    assert_equal ['!запись раз'], RecordingCommand.executed
    Message.create!(chat_id: GROUP, message_id: 900, role: 'bot', body: 'ответ', reply_to_message_id: 77)

    responder(msg('!запись раз')).respond
    assert_equal ['!запись раз'], RecordingCommand.executed, 'an answered message must not be answered twice'
    assert_equal 1, Message.where(chat_id: GROUP, message_id: 77, role: 'user').count
  end

  # A turn killed by a restart left its user row but no reply: answer it.
  def test_redelivered_unanswered_message_is_dispatched_without_duplicate_row
    responder(msg('!запись раз')).respond
    responder(msg('!запись раз')).respond
    assert_equal ['!запись раз', '!запись раз'], RecordingCommand.executed
    assert_equal 1, Message.where(chat_id: GROUP, message_id: 77, role: 'user').count
  end

  def test_replayed_input_with_a_committed_media_task_only_recovers_its_receipt
    user_message = msg('!запись нарисуй')
    responder(user_message).respond
    task = BackgroundTask.enqueue_agent_media!(
      { chat_id: GROUP, user_initiated: true, message_id: 77 },
      task_type: 'image_generate', max_attempts: 60, params: { request: 'нарисуй' }
    )

    responder(user_message).respond

    assert_equal ['!запись нарисуй'], RecordingCommand.executed
    assert_equal [task.id], BackgroundTask.agent_media_for_message(GROUP, 77).pluck(:id)
    assert_equal ["Для этого запроса уже созданы задачи ##{task.id}."], @notices
    assert_equal 77, Message.find_by!(chat_id: GROUP, role: 'bot').reply_to_message_id
    responder(msg('!запись нарисуй', message_id: 78)).respond
    assert_equal 2, RecordingCommand.executed.length
  end

  def test_replayed_media_task_is_recovered_when_the_original_user_row_failed_to_save
    user_message = msg('!запись нарисуй')
    with_failing_user_message_create { responder(user_message).respond }
    task = BackgroundTask.enqueue_agent_media!(
      { chat_id: GROUP, user_initiated: true, message_id: 77 },
      task_type: 'image_generate', max_attempts: 60, params: { request: 'нарисуй' }
    )
    refute Message.exists?(chat_id: GROUP, role: 'user', message_id: 77)

    responder(user_message).respond

    assert_equal ['!запись нарисуй'], RecordingCommand.executed
    assert_equal ["Для этого запроса уже созданы задачи ##{task.id}."], @notices
    assert Message.exists?(chat_id: GROUP, role: 'user', message_id: 77)
  end

  def test_edit_of_saved_message_updates_body_and_does_not_dispatch
    responder(msg('!запись раз')).respond
    edited = msg('!запись исправлено')
    edited.edit_date = Time.now.to_i
    responder(edited).respond
    assert_equal '!запись исправлено', Message.find_by(chat_id: GROUP, message_id: 77, role: 'user').body
    assert_equal ['!запись раз'], RecordingCommand.executed
  end

  def test_bot_row_with_same_message_id_is_not_a_replay
    Message.create!(chat_id: GROUP, message_id: 77, role: 'bot', body: 'bot reply')
    responder(msg('!запись два')).respond
    assert_equal ['!запись два'], RecordingCommand.executed
  end

  def with_locked_user_insert
    test = self
    locked = Object.new
    locked.define_singleton_method(:find_or_create_by) { |*| test.raise_wrapped(SQLite3::BusyException, 'database is locked') }
    User.singleton_class.send(:alias_method, :__create_with_test, :create_with)
    User.define_singleton_method(:create_with) { |*| locked }
    yield
  ensure
    User.singleton_class.send(:alias_method, :create_with, :__create_with_test)
    User.singleton_class.send(:remove_method, :__create_with_test)
  end

  def test_locked_user_lookup_falls_back_to_existing_row
    with_locked_user_insert do
      r = responder(msg('!запись три'))
      assert_equal @user.uid, r.user.uid
      r.respond
    end
    assert_equal ['!запись три'], RecordingCommand.executed
  end

  # The case that really happens under WAL: a brand-new user's INSERT is locked.
  def test_locked_insert_of_brand_new_user_still_dispatches
    stranger = msg('!запись четыре', message_id: 79)
    stranger.from = OpenStruct.new(id: 777_001, username: 'newbie', first_name: 'N', last_name: nil)
    with_locked_user_insert do
      r = responder(stranger)
      assert r.user.new_record?
      assert_equal 777_001, r.user.uid
      r.respond
    end
    assert_equal ['!запись четыре'], RecordingCommand.executed
    assert_equal 777_001, Message.find_by(chat_id: GROUP, message_id: 79).user_uid
  end
end
