# 42FM Bot — Architecture

## Overview

42FM Bot is a Ruby Telegram bot for a private radio station community. It integrates with an Liquidsoap radio server via TCP, provides AI-generated responses via an OpenAI-compatible API, text-to-speech via AWS Polly, and various entertainment commands. The bot is chat-restricted: only messages from authorized `chat_ids` are processed.

---

## Startup Flow

```
bin/bot
  └── daemons gem (process manager, :monitor => false — bot handles its own restarts)
       └── lib/bot.rb
            ├── config/boot.rb (loads Settings, requires all modules)
            ├── AppConfigurator.configure (i18n, DB, SOCKS proxy)
            ├── Radio.new (lazy TCP connection to Liquidsoap — connects on first use)
            └── ListenSupervisor#run → Telegram::Bot::Client.run (long-polling loop; crash-retry resumes the getUpdates offset)
                 └── BotDispatcher.dispatch → MessageResponder.new(bot, message, radio).respond
                      ├── dispatch(ctx) → Commands::REGISTRY (first match wins)
                      └── deliver(result) → MessageSender / bot.api
```

`bin/console` provides a Pry REPL with the full environment loaded for debugging.

**Crash-retry — `lib/listen_supervisor.rb`.** telegram-bot-ruby only rescues Faraday timeouts/connection failures inside `getUpdates`; a Telegram 502/429 `ResponseError` or an SSL EOF escapes `bot.listen`. `ListenSupervisor#run` rebuilds the client after 5s and passes the last `options[:offset]` into the new `Client.run` — a fresh client otherwise starts at offset 0 and Telegram re-sends the unacknowledged batch (prod Aug–Sep 2026: 19 retries, a duplicated Ч24 history row). The gem advances the offset *before* yielding each update, so an update whose handler escaped is skipped rather than crash-looped. Logged as `Bot crash (retrying in 5s, resuming offset=N)`. Per-connection setup (TaskRunner, CronScheduler, keepalive, `register_commands`) re-runs on each retry and is idempotent. A process restart still loses the offset — `MessageResponder`'s replay guard (below) covers that.

---

## Directory Structure

```
42fm_bot/
├── bin/
│   ├── bot              # Daemon entry point
│   └── console          # Pry debug console
├── config/
│   ├── boot.rb          # Bootstrap: loads all modules
│   ├── database.yml     # SQLite3 connection (db/bot.db)
│   ├── settings.yml     # Secrets (gitignored)
│   ├── bober.yml        # Bober command phrases
│   ├── initializers/
│   │   ├── 01_settings.rb        # Loads settings.yml
│   │   ├── string.rb             # String.truncate extension
│   │   └── telegram_stickers.rb  # Sticker ID constants
│   ├── replies/
│   │   ├── replies.yml  # General chat reply patterns
│   │   ├── jewish.yml   # Jewish-theme reply patterns
│   │   └── spider.yml   # Spider-theme reply patterns
│   └── lib/
│       └── dice.yml     # Dice game response templates
├── lib/
│   ├── bot.rb                 # Main loop + message dispatch
│   ├── listen_supervisor.rb   # Crash-retry around Client.run, resumes getUpdates offset
│   ├── message_responder.rb   # Builds CommandContext, runs dispatch/deliver
│   ├── message_sender.rb      # Telegram output wrapper
│   ├── command_context.rb     # Struct: per-message shared state
│   ├── command_result.rb      # Value object: response type + payload
│   ├── settings.rb            # Config singleton with required-key validation
│   ├── app_configurator.rb    # i18n, DB, SOCKS proxy init
│   ├── database_connector.rb  # ActiveRecord setup
│   ├── radio.rb               # Liquidsoap TCP client (lazy connect) + Song-backed search
│   ├── music_scanner.rb       # Reads audio file tags (wahwah), populates songs DB
│   ├── gpt_master.rb          # Anthropic/OpenAI-compatible API client (.chat / .ask / .call_raw)
│   ├── embedding_service.rb   # OpenAI-compatible embeddings API
│   ├── knowledge_base.rb      # Semantic RAG: add/search/extract_and_store facts
│   ├── polly.rb               # AWS Polly TTS + FFmpeg → OGG Opus
│   ├── tts_service.rb         # TTS facade: Polly + public URL builder
│   ├── gogolmogol.rb          # Google Custom Search
│   ├── horoscope.rb           # Horoscope scraper
│   ├── weather.rb             # OpenWeatherMap API
│   ├── dice.rb                # Dice game logic
│   ├── reply_master.rb        # YAML-driven reply engine
│   ├── reply_markup_formatter.rb  # Telegram keyboard builder
│   ├── holidays.rb            # Holiday announcer (dormant)
│   ├── giphy_master.rb        # Giphy API (disabled)
│   ├── commands/
│   │   ├── base.rb            # Base class: ctx accessors, helpers
│   │   ├── registry.rb        # Ordered array of command classes
│   │   ├── gpt_helpers.rb     # get_chat_context (thread-aware), get_relevant_knowledge
│   │   ├── tts_voice.rb
│   │   ├── bober_voice.rb
│   │   ├── order_block.rb
│   │   ├── order_request.rb
│   │   ├── radio_search.rb
│   │   ├── radio_track.rb
│   │   ├── stats.rb
│   │   ├── radio_queue.rb
│   │   ├── weather.rb
│   │   ├── listeners.rb
│   │   ├── remove_track.rb
│   │   ├── remaining.rb
│   │   ├── history.rb
│   │   ├── radio_top.rb
│   │   ├── meta.rb
│   │   ├── help.rb
│   │   ├── gpt_chat.rb
│   │   ├── news.rb
│   │   ├── dice.rb
│   │   ├── phrase_top.rb
│   │   ├── knowledge_add.rb
│   │   ├── knowledge_list.rb
│   │   ├── knowledge_delete.rb
│   │   ├── task_queue.rb     # "бот задачи" — background task status
│   │   └── fallback_reply.rb
│   ├── agent_v2/harness.rb # Standalone agent candidate, selected per chat
│   ├── agent_v2.rb        # V2 loop, with provider and policy adapters in agent_v2/
│   ├── agent/
│   │   ├── tool_registry.rb   # Tool definitions registry for agent mode
│   │   ├── engine.rb          # Per-chat engine selection
│   │   ├── runner.rb          # Legacy orchestration loop
│   │   ├── turn.rb            # Shared turn state and lifecycle
│   │   ├── turn/              # Preparation, tools, evidence, output and delivery
│   │   └── tools/
│   │       ├── radio.rb       # Radio tools (8): track, queue, search, request, etc.
│   │       ├── weather.rb     # Weather tool
│   │       ├── google_search.rb  # Google search tool
│   │       ├── knowledge.rb   # Knowledge search/add/delete tools
│   │       ├── horoscope.rb   # Horoscope tool
│   │       ├── suno.rb        # Suno song generation tool
│   │       ├── image_gen.rb   # Image generation tool (agent picks model per request from the catalog)
│   │       ├── bot_state.rb   # Admin-only read-only runtime/task/model diagnostics
│   │       └── scratchpad.rb  # remember / forget — agent working memory (ADR-003)
│   ├── chat_context.rb        # ChatContext module: shared chat context + knowledge lookup for handlers
│   ├── task_handlers/
│   │   ├── suno_handler.rb    # Suno background task: LLM parse → GPT lyrics → submit → poll → deliver
│   │   ├── suno_delivery.rb   # Shared durable Suno result → Telegram receipt → Message persistence protocol
│   │   └── image_gen_handler.rb # Image-gen background task: LLM prompt → adapter.submit → poll → deliver photo (provider-agnostic)
│   ├── task_runner.rb         # Generic DB-backed task poller + handler registry
│   ├── suno_client.rb         # Suno AI API client (submit, poll, compose)
│   ├── model_provider_client.rb # Generic Bearer+JSON HTTP client (formerly AtlasClient); used by Atlas + CloseRouter adapters
│   ├── image_gen.rb           # Top-level facade: ADAPTERS registry + current_adapter / adapter_for(snapshot)
│   ├── image_gen/
│   │   ├── adapter.rb         # Base class: submit(...,model:) / poll_once / prompt_template(:t2i|:edit) / name / synchronous?
│   │   ├── catalog.rb         # ImageGen::Catalog: agent-selectable model catalog (config image_gen.models), lazy + memoized
│   │   ├── flux_adapter.rb    # FLUX 2 via api.bfl.ai (absorbs former FluxClient + FLUX-tuned templates)
│   │   ├── atlas_adapter.rb   # Atlas Cloud (multi-model: Qwen Image 3 Pro default / Nano Banana / Wan / ...)
│   │   └── closerouter_adapter.rb # CloseRouter Nano Banana Pro (synchronous /v1/images/generations; no polling)
│   └── robot/
│       └── robocoder.rb       # Base64+XOR encode/decode util
├── models/
│   ├── user.rb       # ActiveRecord: users
│   ├── song.rb       # ActiveRecord: songs (FTS5 search, metadata from audio tags)
│   ├── message.rb    # ActiveRecord: messages (user optional for bot replies)
│   ├── phrase.rb     # ActiveRecord: phrases
│   ├── knowledge.rb              # ActiveRecord: knowledge facts (with embedding_vector serialization)
│   ├── knowledge_compact_log.rb  # ActiveRecord: compaction run history
│   └── background_task.rb # ActiveRecord: persistent background tasks
├── db/
│   ├── bot.db        # SQLite3 database
│   └── migrate/      # Sequential ActiveRecord migrations
├── lib/samples/      # MP3 backing tracks for karaoke TTS
├── Gemfile
├── Rakefile          # db:migrate tasks
├── Dockerfile
└── docker-compose.yml
```

---

## Core Classes

### `MessageResponder` — `lib/message_responder.rb`

Receives every inbound message. Builds a `CommandContext`, runs `dispatch`, then `deliver`.

- `respond` — entry point: saves message, skips stale ones, processes voice, calls `dispatch`. A message with no text/caption normally ends there, except `run_pending_audio_followup`: in a **private chat**, a captionless `audio` / audio-MIME `document` (never `voice`) from a user with a live `PendingAudioRequest` entry replays that stored request through `Commands::GptChat` with this message's file as the source (see "DM audio follow-up")
- `process_voice_message` — audio passthrough for `audio:`-enabled chats: posts the voice file's direct (token-bearing, deliberate) URL to the chat. Resolves getFile through `TelegramFile.public_url`, which handles both the gem-2.x typed `Types::File` and legacy Hash shapes — inline `file['result']` access raises `Dry::Struct::MissingAttributeError` on the typed object and aborts dispatch (prod bug, fixed Jun 2026)
- **Replay guard** — a process restart (deploy, OOM, container restart) loses the getUpdates offset, so Telegram re-delivers the last unacknowledged batch (in-process crash-retries keep the offset — see `ListenSupervisor`). Before `save_message`, a non-edit message whose `(chat_id, message_id)` already has a `role: 'user'` row isn't stored again; after `stale_after_restart?` it is skipped only if a `role: 'bot'` row replies to it (`replay guard: skipped msg=…`), otherwise dispatched again (`replay guard: re-dispatching unanswered msg=…`) — a turn killed mid-flight by the restart still gets its answer. Tradeoff: output sent without `reply_to_message_id` (plain command replies) can't be matched, so such a command may answer twice after a restart
- **Lock-tolerant intake** — `save_message`, `update_user_data`, the user `find_or_create_by`, the replay-guard queries and `maybe_extract_knowledge`'s count rescue SQLite `database is locked` only (`db_locked?`: the sqlite3 adapter raises it as a plain `ActiveRecord::StatementInvalid` whose cause is `SQLite3::BusyException` — the same class as schema errors, which still propagate). They log at ERROR with the token `db_locked` (so `bin/inspect errors` shows them) and continue: the request is still dispatched, the history row is lost, the user falls back to an existing or unsaved `User`
- **Error notice** — `respond`'s rescue logs `notice=sent|suppressed` and posts "Мозги перегрелись, попробуй позже 🤖" only for deliberate requests: the matched command is anything but `Commands::FallbackReply`, or — for errors before dispatch — `Commands::GptChat.addressed?(message)` (prefix / DM / reply to the bot). Prod Aug–Sep 2026 posted it 27 times into ordinary group chatter whose save hit a locked DB
- `dispatch(ctx)` — iterates `Commands::REGISTRY`; returns result from first matching command (remembers the class for the error notice)
- `deliver(result)` — sends the `CommandResult` payload via the appropriate Telegram API call, then persists a `role: 'bot'` `messages` row for every successfully-sent type (see *Bot-reply persistence* below)

### `CommandContext` — `lib/command_context.rb`

Keyword-init struct passed to every command:
```ruby
CommandContext = Struct.new(:bot, :message, :user, :chat_id, :radio, :reply_master, :cmd, keyword_init: true)
```

### `CommandResult` — `lib/command_result.rb`

Value object returned by every command's `execute`:
```ruby
CommandResult.text("hello")    # :text
CommandResult.sticker(id)      # :sticker
CommandResult.image(url)       # :image
CommandResult.voice(url)       # :voice
CommandResult.none             # :none (handled but no reply)
```

### `Commands::Base` — `lib/commands/base.rb`

Base class for all commands. Exposes `ctx` members as delegated accessors (`bot`, `message`, `user`, `chat_id`, `radio`, `reply_master`, `cmd`). Provides shared helpers:
- `admin?` — checks if current user has `admin` role
- `admin_denied` — returns a `CommandResult.text` with a random denial message from `Settings.replies['admin_denied']`

### `Commands::REGISTRY` — `lib/commands/registry.rb`

Ordered array of command classes. `dispatch` tries each in order; first `match?` wins. **Order matters.**

In groups, `бот` and `!бот` address the bot. A standalone call such as «Бот?» receives a quick acknowledgment. A payload such as «!бот, а подробнее?» goes to the agent with the prefix removed. Specific commands retain their priority.

**Private chats need no prefix.** `GptChat#private_no_prefix?` matches any non-slash text when `message.chat.type == 'private'`, so a bare DM goes straight to the agent (slash commands fall through to `FallbackReply`). Deliberate consequences:
- `FallbackReply` (ReplyMaster Easter eggs) is shadowed in DMs for plain text.
- `BoberVoice`/`TtsVoice` still win in DMs — their unprefixed PATTERNs (`боб(е|ё)р` — unanchored, matches mid-sentence; `ублюдки …` — start-anchored) sit above `GptChat` in the registry. Pinned by registry-level tests in `test/gpt_chat_test.rb`.
- The Phrase egg (`maybe_save_phrase`) stays gated on explicit addressing (prefix or reply-to-bot) — bare DM «ты …»/«вы …» is not harvested.
- A super-admin with an armed admin-menu `awaiting_input` session has plain DM text consumed by the menu first (escape: `/cancel`, any `/`-command, or a `бот`/`жпт` prefix).
- Cost: every plain-text DM runs the full agent path (LLM call + knowledge embedding lookup). Bare DM text reaches the agent downcased, same as the reply-to-bot path.

### `MessageSender` — `lib/message_sender.rb`

Thin wrapper around the Telegram bot client:
- `send` (text), `send_sticker`, `send_image`, `send_voice`
- Sends text directly, and shows a typing indicator before stickers.

**Rich Messages (Bot API 10.1).** `send` prefers Telegram **Rich Messages** (`sendRichMessage`, Rich Markdown = GitHub-Flavored Markdown, which the LLM already emits) and falls back to the classic `sendMessage` path. The classic path splits text at 4096 characters and sends legacy Markdown. It retries once after a connection setup failure, or retries as plain text after Telegram rejects the Markdown. One log line per branch: `rich=ok id=…` / `rich=fallback reason=…` / `rich=ambiguous no-fallback …` (grep to watch the fallback rate). Key details:
- **Fallback is failure-classified (no duplicates)**: `TelegramRichClient` raises `Rejected` (definitely-not-delivered: over-length, `ok:false`, or a failure establishing the connection) → classic fallback runs; or `Ambiguous` (delivery unconfirmed — e.g. an unreadable response or `Net::ReadTimeout` after the 4s cutoff, which is realistic behind the SOCKS proxy) → fallback is **suppressed** because Telegram may already have posted it. `ok:true` with no `message_id` is likewise treated as *sent* (no re-send, just no DB row). `send` returns an Integer id, or nil (either fell back, or sent-but-id-unknown). Length limit is counted in **characters** (`String#length`), not bytes — a Cyrillic bot would otherwise sideline ~16k-char messages under Telegram's 32768-*char* rich limit.
- **Final rich delivery** uses `TelegramRichClient` (`lib/telegram_rich_client.rb`) with short 4s Net::HTTP timeouts and raw acknowledgements for the rejection and delivery classification above. `telegram-bot-ruby` 2.10.0 supplies the native draft endpoint.
- **`*` semantics flip**: legacy Markdown `*x*` = bold, but Rich Markdown/GFM `*x*` = *italic* (`**x**` = bold). The agent system prompt (`settings.common.yml`) was updated to teach GFM (`**bold**`), and hand-authored `*bold*` headers in `cost_report`/`task_queue`/`knowledge_list` were converted to `**bold**` so they don't render italic.
- **Classic fallback cleans GFM-only markers**: `sanitize_markdown` now also strips `||spoiler||`/`~~strike~~`/leading `#` heading markers (outside code spans, via `strip_gfm_only`) so a rich→classic fallback (or the rich-off kill-switch state) isn't littered with literal markup — and a spoiler doesn't reveal as bare `||…||`. Pipes/`#` inside code spans are preserved.
- **Kill switch**: `telegram.rich_messages` (default **true** in `settings.common.yml`; set `false` in prod `settings.yml` + restart to disable). Guarded so tests with a minimal Settings stub take the classic path.
- **Scope**: only text through `MessageSender#send`. Background-task senders (`task_runner`, `suno_handler`, `image_gen_handler`, `agent_event_handler`, `wrapped_digest_handler`, …) call `bot.api.sendMessage` directly and stay on legacy Markdown — unaffected.
- **Cadence**: rich sends up to 32768 chars as ONE message (classic split only above that); replies that were previously chunked at 4096 now arrive as a single message. Rich limits: 32768 chars, 500 blocks, 16 nest levels, 50 media, 20 table cols.

**Interactive reply progress** is enabled by `telegram.reply_streaming` in `settings.common.yml`. Private chats start with a rich Thinking block and send growing paragraphs through the same rich draft, chat and topic. A group turn that is still waiting for answer text after 750 ms posts “Думаю…” and edits that message in place. In both chat types, `TelegramToolActivity` displays the tool currently running and up to three recent steps. The runner reports steps when authorized execution starts and returns. Labels come from a fixed catalog and outcomes distinguish queued, failed, deferred and cancelled actions. Tool arguments, results and model reasoning stay out of public progress. Private drafts show recent steps in a footer. If the first rich draft fails, use one plain native draft for progress and the answer. Telegram renders the native draft animation and the bot sends one formatted final reply. During an eligible answer, the provider’s visible text reaches `TelegramLiveReply` as a cumulative snapshot. Requests that require source or action verification retain their status while verification runs. Live text updates are at least 850 ms apart in private chats and one second apart in groups. Each group edit shows the latest eligible provider text with a `▍` cursor. At completion the verified answer replaces the preview directly, or arrives in one message if the turn finished before a preview appeared. Private drafts can send up to two final draft updates before publishing. A long Telegram edit cooldown journals the complete answer for a same-ID retry after the cooldown. The job survives a restart and records the final body after Telegram accepts the edit. The debug log records the first provider stream fragment, first publishable prefix and first draft text acknowledgement for diagnosing timing. Set `telegram.reply_streaming: false` and restart to disable reply progress and provider streaming for interactive turns.

**Interactive reply scheduling.** Live `GptChat` uses up to 20 workers so Telegram polling can receive other updates during generation. A conversation serves accepted requests in arrival order, with one active reply per chat or forum topic. Other conversations can keep using free workers. Waiting requests retain their original Telegram reply target. Implicit history and audio lookup exclude later user messages. Before starting the next reply in a conversation, the worker finishes the previous delivery or records its deferred edit. `/stop` is limited to the requester and topic. Reply to your queued request with `/stop` to cancel it before it starts. Shutdown keeps a bounded drain window for generation and delivery, and records interruption notices for accepted requests that did not finish generating.

**Telegram group interaction.** The dispatcher recognizes explicit mention entities by comparing their UTF-16 slices with the current bot username. A `messages.telegram_mention_seen` claim prevents a message edit from starting the same reply twice. The startup replay guard uses the edit timestamp for mention edits. Admin-set `/hours` schedules are stored per chat with an IANA timezone and gate interactive generation while preserving message intake. The scheduler checks quiet hours again when a queued reply starts. Sticker and GIF preview bytes go through the bounded vision path separately from source photos. Static stickers can use their image file. Animated stickers and GIFs use Telegram thumbnails.

**Mid-turn corrections and activity.** `/update` and `/update_force` accept up to five clarifications from the original requester in their chat topic. The first is applied at the next model step. The second can interrupt at a streaming checkpoint. Both run in 42FM’s own agent loop across its streaming model backends. A pending correction blocks tool dispatch, including after tool authorization. A correction targets a running turn as soon as its progress becomes visible. Replying to a queued request leaves the current reply alone. In-flight tools can finish. The runner reuses their results and receipts, marks interrupted calls in the model conversation, and composes the corrected answer with tools disabled. Recalled facts are checked again before the answer is delivered. `/getpinned` and `/setpinned` let bot admins choose one pinned activity message per group, confined to its configured topic. Updates use the same fixed labels as reply progress and the message returns to idle when the turn ends. Pin commands are recorded before acting so a replay cannot create another status. Disabling or replacing the status marks the previous message inactive.

**Reaction context.** Individual Telegram reaction updates persist the latest emoji set per actor for a known message, including removals and actor-chat events. Interactive context takes a bounded set of current reactions from the existing chat/topic window. Aggregate counts remain the source for reaction totals.

**Background job status.** A Telegram request can start several user-facing jobs. Migration 035 links those jobs to one status by chat and originating message. Reply progress hands over its acknowledged preview ID and tool activity. Jobs can complete before the handoff, and their workers cannot publish a competing status. If the turn has only a private draft or no preview, the handoff sends one persistent status. Job lifecycle phases update one line per job in the same message. The reply receipt journal recovers a confirmed first send after a DB failure, and startup resumes unfinished handoffs. Actual media or a requested text answer keeps its existing delivery path. Existing per-image statuses remain editable for old jobs.

### `Settings` — `lib/settings.rb`

Singleton that loads `config/settings.yml`. Validates required top-level keys on load. Access via `method_missing`:
```ruby
Settings.telegram['token']
Settings.chat_gpt['api_key']
```
Required keys: `telegram`, `auth`, `proxy`, `chat_gpt`, `voice_messages`, `aws`, `translator`.

---

## Database Schema

**ORM:** Ruby 4.0.10, Bundler 4.1.4, ActiveRecord 8.1 with SQLite3 (`db/bot.db`)
**Run migrations:** `bundle exec rake db:migrate`

| Table | Key Columns |
|-------|-------------|
| `chats` | `chat_id` (PK, bigint = Telegram chat id), `title`, `chat_type` (`group`/`supergroup`/`private`/`channel`), `authorized` (bool), `agent_engine` (non-null string, `v2` by default, `harness` or `legacy`, migrations 036 and 039), `audio` (bool), `rate_limits` (JSON, stores per-chat limits and explicit overrides from Settings.auth.chats[].rate_limits), `first_seen_at`, `last_seen_at`. Populated at startup via `Chat.sync_from_config!` from `Settings.auth.chats` and per-message via `Chat.touch_seen`. Associations: `has_one :chat_state`, `has_many :messages`/`:background_tasks`/`:api_usages`/`:knowledge_facts`. |
| `users` | `uid` (Telegram ID), `name`, `first_name`, `last_name`, `role` (`new`/`member`/`admin`), `last_order` |
| `messages` | `user_uid` (nullable — nil for bot replies), `chat_id`, `body`, `role` (`user`/`bot`), `message_id` (Telegram per-chat id, nullable on legacy rows), `reply_to_message_id`, `message_thread_id` (forum topic), `forwarded` (bool, default false), `edited_at`, `bg_task_external_id` (nullable — populated for bot-delivered media so `cover_art` can resolve a reply-target back to its source song), `attachment_file_id` + `attachment_mime_type` + `attachment_title` + `attachment_performer` + `attachment_duration` (nullable — populated when an incoming user message has audio/voice/audio-MIME document; title falls back to `Document.file_name` minus extension when ID3 title is absent. Used by the `AudioAttachment.resolve` lookback (≤20 rows AND ≤30 min old) and surfaced in `ChatContext.serialize_msg` as `audio: true` + `audio_meta: {title, performer, duration, mime}` so the agent names cover/add-vocals output after the actual track instead of inferring from prior chat context. Audio-only messages (no text caption) are persisted with body=`'[аудио]'` so they appear in chat context), `attachment_photo_file_id` (photo attachments, largest size ≤1280px — fetched on demand by the `view_image` agent tool; photo-only rows get body `[фото]`), `reactions_count` (int, default 0 — aggregate Telegram reaction count maintained by `BotDispatcher#handle_reaction` (per-user delta, best-effort) and `#handle_reaction_count` (authoritative overwrite); feeds `Message.top_reacted` → `бот цитата` + Wrapped "funniest"; see "Telegram reactions capture") |
| `phrases` | `user_id`, `content` (unique) — user-submitted catchphrases |
| `knowledge` | `deleted_at` + `deleted_reason` (soft delete — `admin`/`merged`/`duplicate`/…; all read paths filter via `scope :live`), `reviewed_at`, `merged_from` (JSON array of source ids), `topic`, `content`, `embedding_blob` (packed float32 BLOB — `Array#pack('f*')`, ~6 KB/row, the read path), `embedding` (legacy JSON float array, ~29 KB/row — still dual-written while `knowledge.dual_write_legacy` is on, read only as a fallback), `source` (`manual`/`auto`), `chat_id` (bigint, indexed) |
| `knowledge_subjects` | `knowledge_id` (FK, **ON DELETE CASCADE**), `uid` (Telegram user id, indexed), `source` (`extract`/`backfill`) — many-to-many: which participants a fact is *about*. Drives per-person centroid removal in dedup, and is the prerequisite for the per-person retirement in ADR-004 |
| `knowledge_compact_log` | `chat_id`, `merged`, `removed`, `deleted`, `kept`, `chunks`, `threshold`, `run_type`, `dry_run`, `created_at` — one row per review run; `removed` is the run's TOTAL soft-deletes and `deleted` the subset from direct deletes, so the daily deletion budget is `sum(removed)` over the last 24h (summing both would charge a direct delete twice) |
| `background_tasks` | `task_type`, optional `run_at`, `paid_retry_key` and `rate_limit_at` for V2 scheduling, coarse `status` (`pending`/`done`/`failed`, plus `cancelled` for pre-start images, expired or unauthorized delayed jobs and revoked wake-ups), `chat_id`, `external_id`, `params`/`result` (feature payload JSON), `attempts`/`max_attempts` (handler/poll cycles), compact `lifecycle_phase` (`queued`/`processing`/`retrying`/`delivering`/`persisting_delivery`/`completed`/`failed`/`cancelled`), `delivery_status` (`unknown`/`pending`/`delivered`/`failed`), `retry_count` (explicit failure retries only), and nullable indexed `parent_task_id` (agent-event parent). `cancelled` is an application-level status/phase string; no schema check constraint or migration is needed. Lifecycle reads use these compact columns, never large params JSON. |
| `songs` | `title`, `artist`, `album`, `genre`, `year` (int), `filepath` (unique, relative to music root), `duration` (int, seconds), `category` (top-level dir) |
| `songs_fts` | FTS5 virtual table indexing `title`, `artist`, `album`, `genre`, `category` — content table mode (`content='songs'`, `content_rowid='id'`), `unicode61 remove_diacritics 1` tokenizer, auto-synced via INSERT/UPDATE/DELETE triggers |
| `api_usage` | `chat_id` (nullable), `user_uid` (nullable — null for knowledge extraction/compaction), `model`, `purpose` (`agent`/`main_chat`/`translate`/`knowledge_extract`/`knowledge_review`/`knowledge_batch_dedup`/`suno_compose`/`suno_tags`/`image_prompt`), `input_tokens`/`output_tokens`/`cache_read_tokens`/`cache_write_tokens`, `cost_cents` (decimal 10,4), `created_at` — one row per API response; `ApiUsage.record` is fire-and-forget (rescues errors so telemetry never breaks replies) |
| `chat_states` | `chat_id` (PK, bigint), `scratchpad` (JSON: `intentions`/`notes`/`expectations` arrays of `{id, content, created_at}` + the rules-war `rules` array `{id: r-NNN, content, set_by, set_by_name, target, expires_at, challenges_survived, court?}` + top-level `challenge_log` timestamps and `last_rule_number` counter), `updated_at`. Per-chat agent working memory; written via the `remember`/`forget` agent tools and the rules-game tools, read into `{SCRATCHPAD}` on every agent turn. Hard cap 6000 chars with FIFO eviction (rules exempt — see "Rules-war game"). See ADR-003. |

**Relationships:**
- `User` has_many `messages` (FK: `user_uid` → `users.uid`)
- `User` has_many `phrases`
- `Message` belongs_to `user`, `optional: true` (bot replies have no user)

**Migration 026 — compact task lifecycle metadata.** `026_add_task_lifecycle_metadata.rb` adds the four lifecycle columns above plus indexes on messages `(chat_id, bg_task_external_id)` and tasks `(chat_id, created_at)`, `(chat_id, parent_task_id)`, `(chat_id, task_type, created_at)`, and `(chat_id, lifecycle_phase, created_at)`. Its one-time conservative backfill maps coarse terminal/active status to phase, copies valid positive integer `agent_event.params.parent_task_id`, sums legacy failure counters into `retry_count`, recognizes pending delivery-result/receipt markers, and applies linked song/separation delivery-failure events. A single correlated bot row proves historical delivery only for single-output `image_generate` and `suno_wav_convert`; it never marks multi-output songs, cover art, or separation delivered. Historical completion without complete evidence remains `unknown`. Runtime status reads use only typed columns; JSON inspection belongs to the migration/backfill, not the hot path. This deploy includes a migration, so run `make backup` on production before deployment; the Docker entrypoint applies the migration during restart.

---

## Service Modules

### Radio — `lib/radio.rb`
Communicates with Liquidsoap server over a raw TCP socket on `localhost:1234`. Connection is **lazy** — socket opens on first use, not at startup. Sends text commands, parses responses. Key operations: get current track, search, request, manage queue, fetch stats.

**Keepalive.** `Radio#start_keepalive` (called from `lib/bot.rb` at startup) runs a background thread that pings Liquidsoap every 20s with a harmless `request.alive`. Liquidsoap closes idle telnet connections, and reusing a stale socket loses the first command's response — this made `!track` return `(нет данных)` while a track was actually playing. The keepalive absorbs that reconnect-on-idle cost on the throwaway ping so user commands always hit a warm socket. Idempotent. `Radio#command`'s reconnect rescue also catches `Timeout::Error` so a hung half-open socket self-heals. `Radio#track` degrades to `"сейчас ничего не играет"` when the source has no metadata.

**Request queue (`!queue`).** The user-request queue is `request.queue(id="request")`. That operator **prefetches** the next request out of its visible queue, so the `request.queue` telnet command reads empty within seconds of a `request.push` (verified on Liquidsoap 2.2.5; no `secondary_queue` in 2.x). So `Radio#request` tags each push with the `annotate:` protocol (`request.push annotate:bot_req="1":<path>`, `Radio::REQUEST_TAG`), and `Radio#queue` enumerates `request.alive` (all live requests, rotation + user) and keeps only those whose `request.metadata` carries `bot_req="1"`. This reliably lists the user's queued + now-playing requests and self-prunes as they finish. The `source` metadata field is unreliable for this (it's a file/playlist tag, `"music_txt"` for library pushes).

Search uses `Song.search` (FTS5) with fallback to legacy file-path matching (`music.txt`). `radio.request` picks a random match and pushes the absolute path to Liquidsoap.

### Song — `models/song.rb`
ActiveRecord model for the music library. Populated by `MusicScanner` from audio file tags.
- `Song.search(query, limit:)` — multi-stage search: (1) FTS5 MATCH with prefix matching (`word*`), `unicode61 remove_diacritics 1` tokenizer; (2) Cyrillic→Latin transliteration via `translit` gem with k/c, ts/c, kh/h, and w/v variants (в→w in translit but v in English proper nouns, e.g. "нирвана"→"nirwana"→"nirvana"); (3) prefix truncation on transliterated variants; (4) LIKE fallback; (5) Levenshtein edit-distance fuzzy match via `editdist` custom SQLite function (registered in `DatabaseConnector.register_editdist`) — catches e.g. "раммштайн"→Rammstein (distance 3)
- `Song#absolute_path` — joins `Settings.radio['path']` + `filepath` for Liquidsoap `request.push`
- `Song#display_name` — `"Artist — Title (Year)"` from metadata

### MusicScanner — `lib/music_scanner.rb`
Reads audio file tags via `wahwah` (pure Ruby, no native deps), populates the `songs` table. Idempotent: updates existing records, creates new ones, removes orphans (by `updated_at` timestamp). Falls back to parsing artist/title from filepath if tags are empty. Run via `bundle exec rake music:scan`.

### RateLimiter — `lib/rate_limiter.rb`
Per-chat, per-service rate limiting (counts `BackgroundTask` rows in a rolling window). The admin menu lists all rate-limit buckets and displays the effective chat limit for each. Startup applies explicit chat configuration per bucket and preserves other saved buckets. Per-role overrides: `Settings.auth['rate_limits']['admin'][service]` overrides the regular bucket when `RateLimiter.exceeded?(..., role: 'admin')` is called with `role: 'admin'`. Agent tools pass `ctx[:user]&.role`. Counters stay per-chat-shared (no per-user counter). For **admins** the effective limit is the **more permissive** (higher max-per-minute) of the per-chat bucket and `auth.rate_limits.admin.<svc>` — so a super-admin *raising* their own cap via the /admin menu applies, but a *restrictive* per-chat/config-seeded value can't drop an admin below the admin override. Non-admins use the per-chat bucket directly. (Menu edits and config seeds share the `chat.rate_limits` column via `Chat.sync_from_config!`, so they're indistinguishable — hence "more permissive", not "menu edit wins".) Order — non-admin: `chat.rate_limits.<svc>` → `auth.rate_limits.<svc>` → hard-coded `{max:1,window:20}`; admin: `more_permissive(per-chat, admin-override)` → default → hard-coded.

Queued jobs awaiting quota do not count toward usage. Delayed jobs count from admission, and immediate jobs count from creation. WAV exports share the Suno bucket. When usage exceeds a lowered cap, the wait estimate uses the expiry of the Nth newest job for a cap of N.

### GptMaster — `lib/gpt_master.rb`
HTTP client (HTTParty) supporting both Anthropic and OpenAI-compatible APIs. Each `chat_gpt.settings.<role>.provider` selects a `chat_gpt.providers` entry. One class-method interface:

- `GptMaster.ask(text, prompt:, setting:, chat_id:, purpose:)` — caller supplies prompt template (`{REQUEST}` only). Used for one-off tasks like translation, knowledge extraction/compaction, suno lyrics/tags/parse, and image prompt generation. No context, no cache split.

Interactive chat defaults to the [V2 engine](#interactive-engine-v2). Admins can switch individual chats to `Agent::Runner`. Both use `GptMaster#call_raw`.

**Anthropic specifics:** uses `x-api-key` + `anthropic-version` headers, requires `max_tokens`, optionally enables extended thinking via `thinking_budget`. Extracts the `text` block from the `content` array (skipping thinking blocks). When a `system_prompt:` is supplied, it is sent as a `system` array with `cache_control: { type: 'ephemeral' }` on its single text block. When `call_raw(tools:)` is invoked, `cache_control` is attached to the **last** tool definition — caching the entire tools array as one prefix segment.
**OpenAI/DeepSeek specifics:** uses `Authorization: Bearer` and sends the configured `thinking` shape. `system_prompt:` is converted into a leading `{role: 'system'}` message. No explicit cache markers (these providers auto-cache). The active provider can opt into `max_completion_tokens` and `reasoning_effort` through `completion_options.<provider>`. Other providers use their own settings and legacy `max_tokens`. For media workers, `call_with_outcome` reports model and stop reason with typed success, refusal, blank, invalid, provider error, or transport error. The worker owns fallback and retry policy. The default `agent` and `agent_vision` roles use Refuseless `deepseek-v4.1-flash-abliterated` with a 4096-token limit. [Refuseless chat completions](https://docs.refuseless.com/api/chat-completions) accept OpenAI tools, SSE, and inline base64 images. Omit `tools` on turns without tools. Refuseless can reject an empty array with HTTP 400. GptMaster sends `reasoning_effort: off` for disabled thinking (including bounded follow-ups) and defaults to `low` for enabled thinking unless `completion_options.refuseless.reasoning_effort` specifies another level. Background knowledge defaults to direct DeepSeek `deepseek-flash` with a 32000-token extraction limit. `lyrics` and `image_prompt` use GPT-6.2 Sol with low reasoning effort and completion caps of 16000 and 2048 respectively. The still-available text-only V4-Pro remains priced in config as an optional fallback. On any setting that enables DeepSeek thinking, reasoning counts toward the output cap. Every successful and unusable-200 NDJSON record includes a top-level `took_ms` (unusable bodies remain truncated).

When a provider returns an explicit HTTP content-filter rejection, the agent reports the refusal once. A confirmed task receipt takes precedence if an earlier tool call already started work. The error bridge skips these refusals so it does not send a second, speculative diagnosis.

**Unusable 200s:** `call`/`call_raw` validate the body before touching it (`usable_body`): unparseable (`JSON::ParserError`), not a Hash, or missing `content` (Anthropic) / `choices[0].message` (OpenAI) → logged and treated like a non-200 (`'жпт не жпт'` / `nil`). Prod 2026-09-02 a 317 s call returned a non-object 200 and crashed the agent turn on `.dig`.

**Telemetry:** every successful response's `usage` block is extracted (Anthropic: `input_tokens`/`output_tokens`/`cache_creation_input_tokens`/`cache_read_input_tokens`; OpenAI: `prompt_tokens` minus `prompt_tokens_details.cached_tokens`, `completion_tokens`) and persisted as an `ApiUsage` row tagged with `chat_id` and `purpose`. `gpt.log` retains per-call `took_ms`. Runner additionally emits one `METRIC` JSON line per whole turn with total latency, iterations, LLM/tool calls, integrity corrections, final status, and final setting—even on early return or exception. Telemetry errors are swallowed and never block a reply.

**Local model canary:** `bin/agent-model-canary` performs four harmless real-token checks (tool routing, factual correction, task-status routing, terse chaos) without executing Runner or any tool handler. It includes the configured Refuseless agent when selected and compares the configured CloseRouter agent (or an explicitly supplied `CANARY_CLOSEROUTER_MODEL`) with DeepSeek V4.1 Flash, reports only scores/timing/tool names—not prompts, responses, or credentials—and returns structured skips for missing models, keys, or network availability.

**Pricing:** `Settings.chat_gpt['pricing']` is a hash keyed by exact model id with `input`/`output`/`cache_read`/`cache_write` prices in USD per 1M tokens. Unknown models are logged and persisted with `cost_cents = 0`.

### GptHelpers — `lib/commands/gpt_helpers.rb`
Mixed into GPT commands. Delegates to `ChatContext` module (via `include ChatContext` + `super`), auto-passing `chat_id` and the current `message_thread_id` from the command context:
- `get_chat_context` — delegates to `ChatContext#get_chat_context(chat_id, thread_id: message.message_thread_id)`
- `get_relevant_knowledge(query)` — delegates to `ChatContext#get_relevant_knowledge(query, chat_id)`

**Bot-reply persistence.** `MessageResponder#deliver` persists a `role: 'bot'` `messages` row for **every** successfully-sent output type — not just GPT replies — so the agent's chat context sees the bot's own non-GPT output and any bot message a user replies to can be resolved back to a row. After the Telegram send returns:
- `:text` → direct `Message.create` using the `message_id` `MessageSender#send` returns (`reply_to_message_id` from the result meta, `message_thread_id` from the inbound message). Blank/whitespace payloads are skipped (avoids the Telegram "message text is empty" 400).
- `:sticker` / `:image` / `:voice` → `Message.persist_bot_reply(response:)` (extracts `message_id` + `message_thread_id` from the raw Telegram response) with a body marker `[стикер]` / `[картинка]` / `[голос]`. `:image` persists only when `MessageSender#send_image` returns a non-nil response — its rescue path returns `nil` because it sent a fallback text, not an image.

Media sends (sticker/image/voice) thread the originating `message_thread_id` so forum-topic replies land in-thread. The old `persist_as_bot_reply` opt-in flag was retired — persistence is unconditional. Background-task media (image_gen and every Suno handler) self-persist from durable Telegram receipts rather than routing through `deliver`, but still delegate every row to `Message.persist_bot_reply`, the **single centralized write path** for bot-side rows. It handles every response shape (Telegram OpenStruct/typed object, raw Hash, `'result'`-enveloped Hash, single media-group element), threads `reply_to:` and `bg_task_external_id:`, and captures `attachment_photo_file_id` from photo sends (via `Message.photo_file_id_from` / `pick_photo_file_id`, ≤1280px) so the agent can re-view the bot's own generated images — image_gen output, Suno cover art, `deliver :image` — through the `view_image` tool.

### EmbeddingService — `lib/embedding_service.rb`
Calls an OpenAI-compatible embeddings API (`embeddings.api_url`) to produce float vectors for text. Returns `nil` on failure. Used by `KnowledgeBase`.

### EmbeddingCache — `lib/embedding_cache.rb`
One L2-normalized `Numo::SFloat` matrix per chat (plus the parallel array of `Knowledge` ids), so scoring a query is a single BLAS matvec with **zero DB reads**. Before this, `search` read and `JSON.parse`d the whole per-chat table on every agent turn — 171 MB / ~1650 ms for the prod main chat (6,133 facts), inside `bot.listen`'s single-threaded loop. Measured in prod over the following three weeks (1,010 calls on the main chat): **lookup p50 10 ms / p99 25 ms** on a cache hit (93% of calls), 35.9 MB resident. Note that `get_relevant_knowledge` still takes **~1.4 s p50**: the query's own embeddings call (through the SOCKS proxy) is 97% of it — see the `embed_ms` field of the `kb_search` log line.

- `fetch(chat_id)` → `Entry(ids, matrix, dim)`, never `nil`, lazily built
- `invalidate(chat_id)` / `invalidate_all` / `reset_for_test!` / `stats`

Two invariants that are easy to break:
- **`fetch` never blocks.** The per-chat build lock is taken with `try_lock`, never `synchronize`; a thread that loses the race builds its own copy rather than waiting. `fetch` is reached from the listen loop, the extraction `Thread`, TaskRunner workers and CronScheduler, and a cold build on the legacy path takes ~1.7 s.
- **Invalidation is an `after_commit` callback on `Knowledge`**, not per-call-site discipline — a stale cache means silently wrong search results. `update_all`/`delete_all`/raw SQL bypass it; the only such call site is the offline backfill, which changes storage format but not vector values.

A rebuild reads the legacy JSON `embedding` column **only for rows that have no blob** (a second, restricted query). It originally plucked both columns for every row, so while dual-write kept the JSON populated each rebuild allocated ~171 MB of strings it never parsed — p50 765 ms per rebuild in prod. That removes the Ruby cost but not all the I/O: `embedding_blob` sits *after* `embedding` in the row, so SQLite still reads through the JSON bytes to reach the blob until `rake knowledge:drop_legacy_embeddings` nulls them (measured on a synthetic table: 80 ms old query, 45 ms new, 16 ms once the JSON is gone).

The Docker image builds `numo-linalg-alt` explicitly against Debian's system OpenBLAS and LAPACKE (`libopenblas-dev` + `liblapacke-dev`) and installs their runtime libraries. Do not replace `liblapacke-dev` with `liblapack-dev`: the gem probes for the C LAPACKE API, and if it is absent it downloads and compiles a full private OpenBLAS (~4.5 minutes on a cold build). Removing that private library afterward also leaves `linalg.so` with unresolved `LAPACKE_*` symbols and makes the bot restart-loop at boot.

Build-time hardening: rows whose embedding length differs from the chat's modal length are excluded and warned about (`Numo`'s `cast` silently zero-pads ragged rows, so a change of embeddings model would otherwise corrupt every score), and norms are clamped so a stored zero-norm vector scores 0.0 instead of producing `NaN` (which made `sort_by` raise).

### Chat memory lookups

The optional Hindsight recall and reflect tools enqueue user-initiated requests for a single enrolled chat. A private worker reads its queue and returns source IDs that the bot checks against live SQLite facts before replying in the original topic. The existing knowledge write path owns retention. Enrollment uses the configured Hindsight chat ID and the private worker exchange directory. Each delivered answer records the original question as its reply target in SQLite, including when persistence resumes from a Telegram receipt.

With `knowledge.hindsight_fact_search: true`, the enrolled chat skips automatic top-k injection in chat and question commands. The reply agent decides from the current topic, reply target, quote and request whether saved facts would add anything. It calls `knowledge_search` with the missing detail and resolved subject before dependent actions, optionally alongside an independent public search. The agent gets one round of searches and one refinement round, with independent queries allowed in parallel. Explicit memory searches stay local. The narrow nickname guard may still check aliases before routing to protect private subjects. The legacy recall and reflect tools are hidden.

Native reads use the private socket. Ruby validates ranked IDs and fingerprints against live SQLite rows in this chat. A successful empty result stays empty. On socket failure, invalid response or the 2.5-second deadline, interactive native agent reads report unavailable and keep the query local. Fact writes and deletions still go through SQLite and the follower.

For native fact searches, `lib/hindsight_fact_ranker.rb` reranks the validated candidate set before pagination. It combines the original rank with inverse document frequency of exact query words among candidates and a whole @handle bonus. It never adds rows outside that set. To resolve follow-ups, the chat command follows up to five earlier reply links in the same chat and forum topic, keeping the nearest photo and any earlier subject. A shared nickname alone is insufficient to merge identities. For labeled Telegram user links after native memory lookups, the label must match the username for that ID in context.

The `hindsight_facts` log includes returned IDs and time. Agent `FACT_TRACE` records the originating message ID, rounds, retrieved fact IDs, IDs with content visible within the tool text limit, and IDs sharing an exact normalized three-word sequence with the reply absent from the request and supplied history. This is a conservative text-overlap diagnostic, not causal attribution. Paraphrases can be missed and coincidental phrases can match. No query or fact text goes into these diagnostics.

Deploy `ops/hindsight-cook/skills.py` to the enrolled worker before enabling the setting. Disable `hindsight_fact_search` to switch the enrolled chat back to the legacy lookup paths.

For ordinary Telegram chat, a successful standalone Recall request sends its answer from the worker in reply to the original message. The bot suppresses the intermediate queue receipt for this path. Reflect and requests that combine memory with a separate action keep their normal feedback. When Recall is used on a reply, the selected quote or a bounded excerpt from the same-topic reply target disambiguates the search and answer. Live SQLite facts still supply the evidence. The initial Recall search keeps up to eight distinct results that match live SQLite fact fingerprints before the worker adds the supplied SQLite candidates. The optional draft check gets the question and its scoped reply target and has a three-second deadline. It requests more evidence only for a missing or contradicted detail about chat history.


### KnowledgeBase — `lib/knowledge_base.rb`
Semantic RAG store:
- `KnowledgeBase.add(topic:, content:, chat_id:, source:, subjects:, merged_from:, reviewed_at:, embedding:)` — embed + store a fact, with its subject uids. `embedding:` defaults to computing the vector (an HTTP call); **any caller inside a transaction must embed first and pass it in**
- `KnowledgeBase.search(query, chat_id:, top_k:, offset:)` — embed query, score it against the cached matrix, then load only the top-K rows. Emits a `kb_search: … embed_ms= score_ms= total_ms= cache=hit|miss` line to `bot.log`
- `KnowledgeBase.extract_and_store(messages, chat_id:)` — uses `GptMaster.ask` with a structured prompt to extract 3–7 facts from recent chat messages, stores them as `source: 'auto'` with the `subjects` uids the model returned (validated against the uids actually present in the batch); calls `maybe_trigger_review` after each batch. All network work — each fact's embedding, then `BatchDedup` — runs **before** the one short write transaction (see "No network calls inside a transaction" below)
- `KnowledgeBase.review!(chat_id:, dry_run:, max_chunks:)` — the dedup entry point: builds candidate clusters, has the LLM judge each one, applies what survives validation and the daily budget. **The only path that deletes a fact.** Logs every before/after to `log/knowledge_compact.log` and one summary row to `knowledge_compact_log`

**No network calls inside a transaction.** Active Record 8.1 starts SQLite transactions with `BEGIN IMMEDIATE`. Even a read can start the transaction and reserve the write lock until commit or rollback. The first version of `extract_and_store` embedded each fact inside its batch transaction, so after the first INSERT it held the lock across embeds 2..N of every batch; every other writer waited out the 5 s `busy_timeout` and failed — **48 `SQLite3::BusyException`s in 24 days, 27 of them incoming chat messages that were never saved**, and `bot.listen` frozen up to 10 s each time. `apply_merge` had the same shape. Both now embed first; `test/knowledge_subjects_test.rb` and `test/knowledge_review_test.rb` assert no embeddings call runs at a raised transaction depth.

**Same-batch duplicates are collapsed at extraction** (`KnowledgeBase::BatchDedup`, `lib/knowledge_base/batch_dedup.rb`). The extractor pulls 3–7 facts from one conversation and often states the same thing twice (e.g. ids 8258/8259). Batch facts whose pairwise cosine is ≥ `knowledge.batch_dedup_threshold` (0.50) go to the same judge contract as the sweep; approved merges replace their sources **before anything is saved** — no tombstones, no deletion budget, no `min_age_days` wait. A `delete` with reason `duplicate` is honoured too (the shared prompt calls a verbatim restatement a delete), but only when the fact carrying its content is *known* to survive — the one named in `of` (directly or folded into a merge), or the other member of a two-fact group. "Some other member survives" is not enough: groups chain similar pairs, so in `[A, B, C]` B's survival says nothing about A's or C's content. The survivor inherits the dropped fact's subjects. Other delete reasons are logged and ignored. Any failure (unparseable verdict, merged text that can't be embedded) keeps the original facts. Calibrated on 922 prod facts: judge-approved same-batch duplicates sit at 0.554–0.743, ordinary siblings p95 0.50; ~88 judge calls a month.

There is no *threshold* gate against the existing base. The old `similar_exists?` rejected a new fact only above 0.92 cosine; measured across all 18,803,778 pairs of the prod main chat the maximum similarity between any two facts is **0.6994**, so it had never once fired — while costing a full per-chat table scan plus an embeddings API call per fact. It was deleted. Duplicates across batches are the review sweep's job.

Auto-extraction is triggered by `MessageResponder#maybe_extract_knowledge` every `knowledge.extract_every` user messages per chat, runs in a background `Thread`.

### Dedup: `KnowledgeBase::Cluster` + `KnowledgeBase::Review`

**One pipeline, one deleting actor.** `Cluster` proposes candidates, `Review` judges and applies, and nothing else deletes facts. `KnowledgeBase.review!` is the entry point; it runs as a `knowledge_review` background task (never inline — it makes one LLM call per cluster).

`Cluster` generates candidates over **two different similarity spaces**, clustered separately and never mixed:

| | Space | Threshold | Catches |
|---|---|---|---|
| **G1** | raw normalized cosine | `compact_threshold` 0.66 | cross-person duplicates |
| **G2** | per-person centroid-removed residual | `subject_threshold` 0.42 | same-person, same-incident families |

G2 exists because person identity dominates the embedding: two facts about the same participant score ~0.60 largely *because* both are about them, which is why no global threshold can separate "same fact restated" from "same person, new fact". Subtracting the bucket centroid (from `knowledge_subjects`) cancels that shared direction. G2 emits first and claims its facts; G1 then runs over the remainder, so no fact lands in two clusters and no merge can operate on a row another merge already deleted.

Both use **seed-and-absorb** (leader clustering): every member is within the threshold of the *seed*, so clusters have a bounded radius and cannot chain — the union-find this replaced produced a 1,385-fact connected component at 0.62. The size cap (`max_cluster` 8) is native to the algorithm, which is what keeps the merge prompt bounded.

`Review` sends each cluster to a cheap LLM (`knowledge_review` setting) whose contract lets it **refuse**: measured candidate precision is only ~67–80%, so refusing is the normal case, and the old `MERGE_PROMPT` — which asserted the cluster *was* duplicated — reliably fused distinct facts. Every answer is validated in code. Shared with `BatchDedup` (`Review.request_verdict` / `Review.valid_merges`): non-object verdicts treated as unparseable, hallucinated ids dropped, merges of <2 ids dropped, overlapping groups first-wins. In the sweep's `apply`: merge beating delete for the same id, everything over the daily budget logged but not applied, a merge **larger than the whole daily cap** ruled out as `oversized` rather than left to block the queue forever, and a merge whose text can't be embedded writing nothing at all (its sources are not tombstoned behind an unsearchable fact). `review!` writes its log row in an `ensure`, so merges applied before a mid-run exception are still charged to the budget.

**Candidate eligibility** is decided *before* the judge, by `KnowledgeBase.unavailable_for_review`: facts judged within `review.ttl_days`, facts younger than `review.min_age_days`, and `manual` facts are pre-claimed so they never enter a cluster — and are **not stamped**. The first version instead dropped a young fact's merge after the judge approved it, then stamped it reviewed anyway, so each new fact got one look while too young to act on and was locked out for 30 days: all 14 merges the judge proposed in the 24 days after launch died that way.

Deletion is **soft** (`deleted_at`/`deleted_reason`) because the deleting actor is a language model. The daily budget is per chat, counts merge-sourced deletions (a 3-fact merge spends 3), and is shared across every run that day. `бот верни <id>` restores.

Thresholds were calibrated by sampling real clusters — see `rake knowledge:cluster_preview`, which runs both generators with no LLM calls and no writes.

Each review verdict can retry once on a pre-connection failure. Scheduled failures remain in task records and logs. Only requested notifications belong in chat.

The sweep is triggered three ways: `maybe_trigger_review` after an extraction batch once the fact count crosses `knowledge.compact_at` (with the same adaptive factor and cooldown as before), `CronScheduler#maybe_fire_knowledge_review` once per chat per local day, and `бот ревизия знаний` on demand. All three enqueue a `knowledge_review` background task — it is never run inline. Chats below `knowledge.review.review_min_facts` are skipped entirely.

**Resumability:** facts judged within `knowledge.review.ttl_days` are excluded from candidate generation, so a nightly run doesn't re-pay for verdicts it already has. Only facts the judge **actually ruled on** are stamped `reviewed_at` (`Review.run` reports them as `judged_ids`): not clusters the run never reached (stopped on `max_chunks` or budget), not unparseable answers, and not a cluster whose verdict was cut off by a cap. The first version stamped every candidate — 1,250 facts on day one against ~650 judged. A dry run stamps nothing. `rake knowledge:reset_reviewed` clears stamps (merged facts keep theirs) after changing thresholds or the prompt.

### Agent Scratchpad — `lib/agent/scratchpad.rb` + `models/chat_state.rb`
Per-chat working memory distinct from the knowledge base — knowledge = facts about the world, scratchpad = agent's own intentions/expectations/notes. Stored in `chat_states.scratchpad` (JSON), one row per chat. Three categories: `intentions`, `notes`, `expectations`. Hard cap 6000 chars (~1500 tokens) with FIFO eviction from the largest category. Rendered as `{SCRATCHPAD}` placeholder in `agent_prompt`. Agent manages it via `remember`/`forget` tools (`lib/agent/tools/scratchpad.rb`). See ADR-003 for the full architecture rationale.

**Compaction** (`Agent::Scratchpad.compact(chat_id, max_age_days:)`): pure-Ruby pruning of entries past `expires_at` plus entries older than `max_age_days` (default 30). Runs inline on every `Scratchpad.add` for expiry-based pruning. Manual run: `rake scratchpad:compact [MAX_AGE_DAYS=N] [CHAT_ID=...]`. No LLM calls — at the 6000-char cap, semantic compaction isn't worth the cost.

**Time-deferred intentions — `CronScheduler` (`lib/cron_scheduler.rb`)**: thread that wakes every 60s, finds chats with scratchpad intentions whose `due_at` has passed, and emits one `agent_event(cron_tick)` per chat carrying the due intent ids. Marks them `acted: true` so the next tick doesn't re-dispatch. Subject to the same per-chat 10/hour `agent_event` rate cap. Lets the agent act on time-deferred intentions (e.g. retry a rate-limited image after the cooldown). Started from `lib/bot.rb` alongside `TaskRunner.start`. The tick also runs `maybe_fire_digests` (weekly Wrapped auto-post — own `weekly_wrapped` task type, bypasses the agent_event cap) and `maybe_announce_expired_rules` (rules-war obituaries — see "Rules-war game").

**`Agent::ToolResult`** — structured tool-result protocol. Tool handlers may return a String (passthrough), `ToolResult.image`, `ToolResult.deferred`, or `ToolResult.action`. Deferred results auto-write the intent to the chat scratchpad and reach the model as structured JSON. Action results validate bounded snake-case `action`/optional `task_type`, positive `task_id`, non-negative `sent_count`, fixed status/phase/delivery allowlists (including `cancelled`), and optional multi-task `items` containing per-task `{action, task_id, task_type, status, phase?, delivery?}` evidence. `display_text` can provide exact user-facing wording while `user_text` retains machine-readable data. Authority is provenance-bound to the current Runner. Evidence identity is `(action, task_id, task_type)`; the newest result for an identity supersedes old evidence and invalidates exact old-payload unwrapping. Provider-authored lookalike JSON is never authoritative. At the final boundary, only an exact still-current registered payload may expose its `message`, and that message crosses the same integrity and operational-evidence checks as ordinary model text.

**`Agent::ErrorReporter`** (`lib/agent/error_reporter.rb`) is the centralized error bridge back into the agent loop. A tool exception is converted to compact `{status:"error", source, error_class, message}` JSON and appended as that tool call's result, so the same turn can explain, retry, or choose another tool. Terminal background-task failures plus `MessageResponder`, dispatcher, TaskRunner-poller, and provider-response failures are converted to sanitized `agent_event(runtime_error)` tasks. URLs, authorization headers (including quoted JSON/hash keys), JSON/assignment credentials, JWTs, data URIs, and token-shaped strings are redacted; `inspect_bot_state` uses the same sanitizer. Task failures are deduplicated by `parent_task_id`: an existing tailored image/Suno event wins; otherwise TaskRunner creates one generic fallback event. Parentless errors are fingerprint-coalesced for five minutes and retain the 10/hour/chat cap. `agent_event` failures never emit another event, and the runtime-error Runner disables `GptMaster` provider-error reporting for its own explanation call, preventing recursion.

### Standalone Harness

**Personality.** `chat_gpt.harness_personality` in `config/settings.common.yml` sets the default 42FM voice for user requests, including vision and resumed requests. The prompt encourages short, sarcastic replies, uncensored Russian profanity and deadpan jokes grounded in the conversation. Override it with plain text under the same key in `config/settings.yml` and restart the bot. Set it to `""` to disable the voice. Harness includes it literally in the system prompt and skips it for background service events. The fixed instructions in `HarnessContext` preserve accuracy, requested formats and tool boundaries. The runtime still renders job status from receipts. Legacy and V2 continue to use `chat_gpt.agent_prompt`.

**Job replies.** Harness uses one receipt per job ID for job submissions and status lookups, including task diagnostics and direct replies to a shared status card in the same chat and topic. Only confirmed delivery can produce a success message. The shared card owns its attached jobs. Other receipts are sent as text. A rejected or ambiguous submission has a failure or uncertainty notice. A corrected submission replaces the notice for its output. The loop can still request additional tools and outputs. Harness discards post-action model acknowledgements, including after an invalid proposal. Ordinary conversation and timer-only turns retain model text. No wording classifier is involved.

**Mixed requests.** The model identifies the requested outputs in the normal turn. When the author asks for both a job and independent writing, the first job proposal sets `routing.also_reply` and supplies `routing.text_reply` with `job_request`, `text_request` and the complete `text`. The two quotes must be unique, nonempty and disjoint in the author's request. These fields are removed before invoking the handler. The first valid text survives routing retries. Its request cannot count toward paid media outputs. Harness sends the answer through the ordinary Telegram text path even when a shared job card owns the status. Once the job has been dispatched, later model messages and task lookups cannot introduce a new answer. A correction invalidates the earlier text. A new text request can be anchored to the latest correction. Receipt validation determines delivery independently of the model's interpretation of the text.

**Conversation threads.** The model chooses `load_threads` for ambiguous continuations and comparisons. This private read reconstructs author-specific branches from Telegram reply links in up to 50 recent non-forwarded rows in the current chat and topic. Earlier replies delivered after the request arrived can follow their earlier parent. The default scope is the requester. Explicit `topic` includes other participants. The result gives priority to each author's most recent branch and shows up to six branches with their opening and two most recent messages. Previews have a 240-character limit. Use `load_messages` for full evidence. The model resolves intent from the request and conversation, without a classifier or permanent intent labels. Preview rows never become action sources or routing instructions.

**Status.** The private super-admin chat card offers `Harness` alongside the original V2 and Legacy. It is an opt-in replacement while we evaluate parity. No migration or YAML allowlist. The [baseline audit](agent-v2-audit.md) and [migration plan](agent-v2-separation-plan.md) explain what remains before retirement.

| File | Ownership |
|---|---|
| `lib/agent_v2/harness.rb` | One bounded provider loop, 12 inference rounds, 32 tool proposals, stop and correction checkpoints, normalized visible text and receipt delivery. No inheritance from Turn. |
| `lib/agent_v2/harness_context.rb` | Stable system instructions and separate JSON data. Include original request metadata, selected attachments and up to six linked replies in the same scope. The model can load older messages, versioned skills and authorized memory. |
| `lib/agent_v2/mixed_reply.rb` | Schema and validation for a separate text deliverable bound to the current request. |
| `lib/agent_v2/threads.rb` | Bounded, on-demand thread previews with participant identity and message links. |
| `lib/agent_v2/execution.rb` | Filter and validate the offered catalog, check current identity and role, bind effective targets, deduplicate effects, record receipts and reject unoffered tools. |
| `lib/agent_v2/operations.rb` | Resolve source links, image handles and paid dependencies. Overlap independent public reads using ParallelReads. No retrieval or tool request inferred from a draft. |
| `lib/agent/telegram_delivery.rb` | Shared Telegram status creation and identity-link sanitization. Only the original engines apply sentence-based acknowledgement cleanup. |

This follows the [OpenAI Codex loop](https://openai.com/index/unrolling-the-codex-agent-loop/), [Anthropic's tool discovery guidance](https://www.anthropic.com/engineering/advanced-tool-use) and [bounded agent feedback loops](https://www.anthropic.com/research/building-effective-agents). These are design references. The implemented wire contracts are the project's Anthropic Messages and OpenAI-compatible chat adapters.

**Entry.** MessageResponder snapshots the engine before command dispatch. Harness keeps exact aliases and controls. It skips phrase harvesting, implicit recaps, local-lookup classifiers, global phrase reads, automatic audio lookback and broad fallback replies. Forwarded or unverifiable inputs get only restricted reads. Forum requests cannot use chat-wide memory or diagnostics. Explicit queue listings require owner and topic. Versioned prompts live with the selected skills. Chat events have restricted reads and can signal silence via the dedicated `dismiss_event` call. A timer restores its original version and identity and cannot send search media or perform a paid operation.

**Execution.** Only selected schemas can run. Keep discovery, reads and actions in separate batches. Validate the entire batch against the selected schemas and check routing and paid output partitions before the first effect. On a schema failure, report the offending field names and reject the entire batch so it can be resubmitted. Execute independent actions sequentially in proposal order, checking authorization, corrections and quota for each. A local rejection before dispatch reports that no new job was started. Uncertain submissions keep their reservation and uncertainty notice. Model decisions include whether to call a tool, what to ask it, how to resolve ambiguity and what answer to return. The executor checks Telegram identity, destinations, selected schema, job and message ownership, source validity, quotas and prerequisites. Routing metadata is validated separately from tool arguments. A selected dependency may require an action-specific review. Ordinary web answers have no second verifier. Treat corrections as a new revision with local reads only. The metrics include model rounds, attempted and dispatched names, denial counts, schema characters, corrections and outcome. They cannot establish Telegram acceptance.

**Data boundary.** Ordinary requests do not receive a general history dump. After a private result the executor refuses subsequent public tools. On linked requests it accepts search terms only from the current user text and requires matching public-query metadata. A substring alone cannot certify public intent. Use a separate public request for sensitive mixed questions. The user's own private text and identity metadata are still visible to the configured model. Source freshness is checked for native Hindsight lookups. Authorization of new URLs for paid uploads requires an exact user URL. The public page fetcher retains its transport protections.

**Image series.** For multiple images requested as a group, the model submits 2–8 `generate_image` calls together. Each carries the same unique literal `routing.series` quote from the current request and a distinct complete prompt. The model interprets the requested count. Harness validates the quote, checks for overlap with independent text and pins the order using a digest of the normalized prompts. The queue stores the partition and each zero-based position. Retrying the same plan can fill a rejected position without charging for queued pages again. A changed order or prompt cannot reuse the same partition. Individual rejections remain visible when a shared status card covers sibling jobs. Serial queue admission does not guarantee delivery order.

**Paid work.** Output partitions stay fixed after the first proposal. Queue admission compares stored operation and output slots under the SQLite writer lock, before consulting the existing quota retry key. Paid continuations and wakeups record the selected engine. Older rows default to V2. A completed cover is bound through the reply target. A proposed revision returns a confirmation control tied to the user's feedback message. The same requester can send `бот /cover 123` within 30 minutes. The command admits one cover revision without paid extras. Recheck the feedback, original job and scope before dispatch and quota release. A remote accept and the local receipt are separate commits. Treat an unconfirmed submission as unknown and reconcile before retry.

**Verification.** Run `make test` and `CANARY_ENGINE=harness bundle exec ruby bin/agent-v2-canary`. The latter uses the configured model, an in-memory database, synthetic chats and fixture tool responses. It cannot verify media quality, delivery, live data accuracy or the behavior of every provider. Keep the compatibility engines until the remaining parity and rollout gates in the plan are met.

### Interactive engine V2

**Selection and rollback.** A super-admin opens `/admin` in a private chat, chooses **Чаты** and the target chat, then selects **Переключить на Harness**, **Переключить на V2** or **Переключить на Legacy**. The button sets an explicit destination. Repeating an old callback sets the same value again. Migration 039 enables V2 for every stored chat once and sets the default for new chats. Authorization stays independent. Rolling the migration back restores the old default and keeps saved choices. Startup sync leaves the choice intact. No restart is required.

`Agent.engine_for(chat_id)` in `lib/agent/engine.rb` reads `chats.agent_engine` once per invocation. Missing chats use Legacy. `GptChat`, the unregistered `GptQuestion` and model-backed `AgentEventHandler` turns select their engine independently. Selection is stable for an in-flight turn. Changing engines invalidates pending wakeups and quota continuations that require the previously selected engine. Never rerun a failed turn on the other engine. Direct Telegram commands keep registry precedence.

| Code | Responsibility |
|---|---|
| `lib/agent/runner.rb` and `lib/agent_v2.rb` | Separate loops over `Agent::Turn`. Both support five regular rounds and up to three rounds for pending prerequisites. V2 additionally caps proposals at 32 calls. |
| `lib/agent/turn.rb` and `lib/agent/turn/` | Shared per-request state. Preparation, prompt context and provider calls feed batch ordering, parallel reads and tool execution. Evidence, citations, vision, search and research feed draft review. Finalization, integrity, delivery and metrics handle the result. |
| `lib/agent_v2/route.rb` and `routing.rb` | Select one or more domains, intersect their capabilities with the allowed catalog, and bind implicit public questions to source evidence. |
| `lib/agent_v2/discovery.rb` | Resolve selected names to full provider schemas on demand. Accept further selections via `load_tools` in a separate round. |
| `lib/agent_v2/context.rb` | Project the scoped reply chain, recent messages and applicable sections of the shared prompt for the selected domains. |
| `lib/agent_v2/conversation.rb` | Validate provider envelopes and unique call IDs before dispatch. Group Anthropic results in one user message. |
| `lib/agent_v2/tools.rb` and `telegram.rb` | Validate arguments against the actual round's schemas. Restrict writes to verified senders and apply tool roles. Only a verified, explicit owner command can cancel an eligible task in the correct topic. |
| `lib/agent_v2/skills.rb` | Offer a catalog of versioned procedures for announcements and community history. Load the selected text by exact ID. Skills grant no permissions. |
| `lib/agent_v2/wakeup.rb` and `lib/task_handlers/agent_wakeup_handler.rb` | Validate and persist a one-shot timer and resume the original V2 request. Reuse agent event delivery checkpoints. |
| `lib/agent_v2/cover_revision.rb` | Bind feedback to the requester's completed cover and recover the original audio, requirements and lyrics. |
| `lib/agent_v2/media_queue.rb` | Deduplicate validated media jobs, delay them on local quota exhaustion and admit them when due. |
| `lib/agent_v2/memory.rb` | Recheck Hindsight source IDs and content digests before reuse and rendering. Withhold stale answers and retain committed receipts. |

**One-shot wake-ups.** A verified user turn can select `schedule_wakeup(delay_seconds, reason)` through the timer route or progressive discovery. The call must be alone. The server accepts 1–86,400 seconds and a nonblank note of up to 500 characters. A unique index on the chat and original Telegram message identity limits each request to one `agent_wakeup` task. Migration 037 adds the two scheduling columns and indexes. TaskRunner polls every 15 seconds and skips future work without consuming attempts. A wake cannot schedule another one.

The worker restores the request date, original instructions, reply history, topic, sender, attachment references and tool exclusions. It rechecks the chat engine, access, user role and original message version. The timer note is untrusted context. Resumed turns can answer and use read tools. Paid actions and scratchpad deferrals are disabled. The worker clears the due time atomically before running V2. A restart after that claim recovers a known media job or reports interruption. It never repeats an uncertain action. Cached Telegram replies and receipts can finish delivery independently.

**Paid media under a local rate limit.** A verified V2 turn runs the normal validation, target resolution and tool handler. At `BackgroundTask.enqueue_agent_media!`, `MediaQueue` serializes the quota check and insertion with a short SQLite writer transaction. The engine saves the exact payload as one queued media job, even on the final model round. A non-null `run_at` holds the job until quota is available. The shared Telegram status shows the wait. No agent timer, scratchpad intention or extra model selection is needed. This covers images, awards, video and all six Suno tools. A provider response or an ambiguous submission cannot trigger this mechanism.

Migration 038 generalizes the indexed retry key and adds `rate_limit_at`. Matching retries reuse the existing job by chat, topic, sender, tool, requested output, normalized instructions and source identity. An adopted image edit can reuse the original job by message and photo IDs. A new independent request after completion is separate. The worker rechecks the original message version, permissions, engine, source scope and quota under the writer lock. If the bucket is still full, it moves the due time on the same row within a 24-hour horizon. Invalid or expired requests are cancelled. Admission clears `run_at`, sets `rate_limit_at` and claims processing together. Provider handling remains outside the transaction.

V2 requires a status request before listing recent jobs. Queue mentions in complaints and unrelated questions in another sentence do not authorize a list. Only a persisted timer or delayed job can confirm a future action.

**Selecting capabilities.** On interactive V2 turns `chat_gpt.settings.agent_router` makes one tool-free request. It sees eligible tool names grouped by domain, attachment flags, the request and up to 1,200 characters of the quoted text or reply target. For a reply to the bot it can also see up to 1,200 characters of the linked original public question. It returns `routes`, an optional `tools` list and a `continue_question` flag when a web follow-up refers back to that question. It cannot grant an excluded tool, provide arguments or authorize an action. The timeout is six seconds and the generation cap is 128 tokens. Its usage appears under `agent_router`. Local-only lookups, personal events, status-only requests and synthetic turns bypass this call.

**Revising an audio cover.** A reply to a delivered clip, linked lyrics or an unambiguous original request, or an explicit job number, identifies a completed `suno_cover_audio` job. In a DM, immediate feedback can refer to the preceding delivery. The host checks sender, chat and forum topic. It binds the original upload even on fallback tool discovery. A new attachment starts a separate request. Criticism gets an offer. An explicit revision request or the owner's confirmation authorizes a new job. Repeated confirmations share a `song_request_key` tied to the feedback message.

The model gets the previous style and ordered `cover_requirements` with the latest feedback. It supplies the complete revised style and lists deliberate changes in `replace_fields`. The host preserves other musical fields, recovers generated lyrics from the finished clips, and records `revision_of_task_id`. The worker refreshes the original Telegram file link or uses the original direct URL. A revision keeps its provider ID when a poll yields an empty success. Cover submissions share the song submission checkpoint so an ambiguous response stops automatic retries.

**Progressive discovery.** `ToolRegistry.available_for` filters by role and turn exclusions without resolving dynamic options. V2 intersects the initial selections with the final domain and policy limits. The model sees full definitions for selected tools and a single `load_tools(names: [...])` function listing remaining choices. Missing or invalid classification starts with discovery alone. A later selection opens the exact registry schemas on the next model request. Invalid or mixed selection batches run no handlers. Selections last one turn and cannot restore a retired tool. A turn allows three extra discovery rounds within the same 32-proposal cap. They count toward model usage separately from the five work rounds. `discovery_rounds`, `selected_tools`, and peak `schema_chars` are recorded with actual attempts and dispatches. Native reply-image inspection, explicit status and page checks and direct image recovery validate a host-supplied call privately without adding its schema to the model's selection. Legacy still receives its full permitted definitions.

**Context and sources.** V2 requests chat facts on demand. A public question offers text search, page reading, weather and arithmetic. Mixed public and private requests use the validated verbatim public fragment for outbound search and evidence. V2 follows the bot reply's stored parent link in the same chat and forum topic. It passes the selected question to the answering model for search planning. A missing, private or forwarded target cannot supply that question. A selected citation or public claim retains its existing proof checks. Web prompts omit unrelated ancestors. Other routed turns keep up to three linked replies and budget `chat_gpt.agent_v2_history_chars` (default 3,200) for other recent rows, excluding the current request. Zero keeps only linked replies. All fields of included rows survive. Chat can request missing messages with the existing topic-scoped `load_messages` tool. A pure chat turn can also discover `knowledge_search` for community references when chat-wide reads are permitted. Adding chat to a public web or page route does not by itself grant that read. Pure web, page and status routes omit unrelated history. The original scoped rows remain available to the runtime for identity and attachment validation. The ERB prompt includes instructions by domain. Routed turns and router fallback omit empty memory and scratchpad sections, shorten the history legend and include media and reply hints when applicable. Legacy and turns bypassing route selection keep the original history format. Shared routing field instructions live once in the domain section of `agent_prompt`. The registry still declares all argument types, required keys, limits and enums for both engines.

**V2 web answers.** The router selects capabilities and resolves follow-ups. The answering model handles source quality, uncertainty, citations, quotations and figures. V2 requires the web lookup on factual turns and records `results` or `no_results` for searches and page reads. It passes the answer through without risk classification, a second verifier or local checks on draft links. The same behavior applies to router fallback and the last answer after the tool budget runs out. Tool authorization, private query scoping, network safety, local chat attribution and checks for false action receipts still apply. A paid action that depends on public facts must independently verify its arguments against opened pages. Search snippets cannot satisfy this prerequisite.

**Tool execution.** Each proposal gets a fresh `Agent::Turn::Invocation`. Availability checks, search and message scoping, route resolution, media setup, prerequisite verification and output binding run before the handler. A rejection or cached receipt ends the pipeline. Result handling records evidence and preserves accepted action receipts.

**Behavior.** Both engines use the existing registry, search and radio services, scratchpad, games, media queues, rate limits, job status, corrections and delivery contracts. Synthetic runtime errors disable tools. V2 rejects unoffered tools and malformed batches. On status-only turns the sole discoverable tool is `task_status`. Hindsight fact retrieval allows one refinement. V2 withholds chat-wide memory tools from forum topics, including General. Topic lookups classify local-only requests and resolve nicknames from scoped history. Neither fact store can prove a topic of origin. For model-backed events in supergroups or chats of unknown type, a missing topic ID is treated as General.

**Verification.** `make test` runs the V2-specific checks and `make test-engine-parity`. The latter runs the agent, vision, production-error, telemetry and production-quality fixtures against V2 in separate processes via `test/agent_engine_helper.rb`. The shared provider doubles request their fixture tools before replaying execution responses. `test/agent_v2_test.rb` scripts both discovery and execution explicitly. Forum fixtures use same-topic history for V2, and the parallel Hindsight case uses a non-forum chat. The `engine` field on each turn metric identifies the loop. `bundle exec ruby bin/agent-v2-canary` uses the configured model with synthetic input and in-memory SQLite. It permits arithmetic, status and skill reads and supplies synthetic results for web and memory reads. It makes no Telegram sends, real searches or media requests.

**Turn traces.** Match `origin` to the Telegram request. `route` describes the selected domains or observed behavior. `route_source` distinguishes model, policy, fallback and observed routes. `attempted` and `dispatched` count proposals and calls that passed validation by registry name. `search_count` includes optional text searches. `search_outcome` reports lookup results separately from delivery. `context_chars` measures rendered initial system and user text. `schema_chars` measures the initial tool definitions serialized as JSON. These counts exclude binary media and subsequent turns. Check `api_usage` for actual token accounting, including cache reads.

### Agent Mode — `lib/agent/`

Agent tools declare their effect at registration. The agent chooses the action, target and optional settings in its original tool call. The runner dispatches directly without a separate model call for permission. Role checks, topic boundaries, argument validation, rate limits and job keys still apply. Page reads accept URLs from the request, its reply target or links discovered during this turn.

`Agent::ToolRouting` (`lib/agent/tool_routing.rb`) defines optional `routing` fields. The runner strips them before target resolution and tool execution. A `source` selects an earlier brief in the scoped reply chain. The runner checks the owner of a bot proposal and the origin of lookback audio. For multiple outputs, `deliverables` lists unique, non-overlapping phrases in the request or adopted brief and `deliverable` selects one. Use `also_reply` when a separate text answer is due.

For a single public statistic, the agent can set `routing.single_public_statistic` on a text search. The turn defers alternative searches until it sees the first result and reads up to three discovered public pages within five seconds. The agent can refine the query if it still lacks evidence. Legacy renders only a quantity matching the cited page, including its printed unit and scale, and a link to that page.

Search discovery produces candidate URLs for the model. If a parallel batch contains only search discoveries and their page reads, V2 keeps the model’s answer even if an optional page failed. Legacy requires every cited page to have opened. Independent reads retain their individual outcomes. When no such answer is available, the fallback reports that the fact is missing. Explicit multi-page requests keep the per-page outcome.

The agent can inspect a photo supplied by the request or its same-topic reply chain. Turn metrics distinguish missing references, invalid image modes and rejected routes from successful actions.

Interactive turns with reply progress use SSE for ordinary tool-loop calls and integrity corrections. `GptResponseStream` assembles OpenAI-compatible and Anthropic events into the usual response shape, including tool arguments, reasoning blocks required for tool continuations, finish reason, and usage. The typing heartbeat runs independently, and eligible answer text can appear while it streams. Tool execution requires a complete response. A completed tool turn with malformed JSON arguments gets one fresh stream before dispatch. Reported token usage counts for both attempts. A second malformed call returns the normal fallback without another chat event. A provider that explicitly rejects stream parameters gets one buffered request. If a text-only stream returns a recognized transient server error before answer text or tool output arrives, `GptMaster` can make one buffered request with the same model and messages. Refusals, client errors, and rate limits take their regular error paths. Background turns use the buffered path. If Telegram rejects the final formatting, retry the same message ID with the complete literal text concealed as a spoiler. A confirmed uneditable preview can receive one replacement reply. If its Markdown is rejected, the replacement uses the same protected literal format. Both confirmed IDs are journaled together under `db/telegram-reply-receipts/` before writing chat history. Pending receipts suppress unedited replays while edits still update the original history row. The scheduler retries the receipt transaction. An ambiguous final edit permits only an identical same-ID retry.

**Time to first output.** Interactive V2 and Harness model requests have an early deadline set by `chat_gpt.first_answer_timeout_seconds` (default 45 seconds per attempt, 0 disables it, maximum 300). The router, legacy engine, background workers and scheduled wakeups retain their own policies. `lib/gpt_first_answer.rb` measures wall time with a monotonic clock. For streams, nonblank answer text, a refusal or a tool proposal ends this early deadline before preview delivery. Reasoning and keepalives do not. Buffered calls must return before the deadline. The usual 300-second transport limit still bounds completion. Partial tool arguments cannot dispatch.

The turn has one recovery allowance. Before a write, timer or paid handler starts, the engine permanently removes that allowance, even if the outcome later becomes uncertain. A first-output timeout can repeat only the current provider request with the same conversation and schemas and reasoning disabled. The engine rechecks interruption, freshness and request limits. The retry has its own early deadline and cannot chain another provider recovery. A terminal timeout follows the existing fallback and receipt paths. The original provider attempt can still consume tokens.

Each protected attempt writes a `GptMaster STREAM` entry to `bot.log` with elapsed time, fragment count, first and last fragment times, first output kind and time when available, reasoning character count, retry flag and outcome. These diagnostics contain no prompt, generated text or arguments. Missing fragment timings mean no parsed SSE fragment reached the observer. Complete replies continue through the usual GPT trace and usage reporting.

Both engines follow this turn lifecycle.

1. Send user message + tools definitions to LLM
2. If LLM returns tool calls → execute them, append results, repeat
3. If LLM returns text → return as final response. A **blank** text (nil/whitespace, no tool calls) is handled by turn type:
   - agent_event / cron turn (`user_initiated: false`) → `""` — the agent chose silence (`AgentEventHandler`)
   - user turn, `stop` is `length`/`max_tokens` (output budget exhausted — reasoning counts on DeepSeek) → the deterministic safe failure reply at once; retrying the same context would just repeat the runaway on the listen loop
   - user turn, otherwise → one more iteration **with tools**: the blank assistant turn is not replayed, a user nudge is appended (`append_user_nudge` — merged into the last user turn on Anthropic): the image nudge if the request is an unanswered draw directive (counts as the watchdog firing), else `EMPTY_REPLY_NUDGE`. A second blank on a draw request dispatches `generate_image` directly with the raw request; other second blanks return the stub. Before this, `""` reached `deliver`, which silently skipped blank text, so the user got nothing
4. Safety cap: max 5 iterations, then force a text response
5. Before any final text leaves the runner, the integrity gate rejects provider/reasoning artifacts, deferred/provider sentinels, registered-tool syntax, and tool payload JSON whether whole, inline, fenced, nested, or array-shaped. It also binds operational claims to trusted identities. Explicit `задача #N`/`task #N` claims select that ID and must match the claimed image/audio family; an unnumbered claim is valid only when exactly one item in the newest evidence batch matches. Sentences about different tasks are checked independently, and elliptical replies such as «готово», «всё есть», and «смотри выше» become completion/delivery claims when the user asks where a task/result is. Ordinary prose is classified only when a task subject is grammatically tied to a lifecycle predicate; descriptive vision prose that merely contains words such as «картинка» and «готова» in unrelated clauses is not a task-status claim. Specific phase/delivery overrides coarse status: processing is not queued, completed+unknown is not delivered, and delivery failed is failure evidence. On a real turn the gate makes at most one correction; tool calls from it never execute, and corrected text crosses the same boundary again. Synthetic turns suppress invalid output. Safe acknowledgements append trusted task ID(s) unless already present, making follow-ups bindable. If clean text cannot be recovered, leakage gets the generic failure reply and unsupported task state gets the explicit unknown-status fallback. Genuine JSON/code remains allowed when it is not tool payload or internal syntax, but no technical-example framing bypasses internal markers or operational-claim verification.

Existing-photo searches omit the generation tool and reject fabricated generation calls. If the model blames a generator that never ran, the bot asks which photo to find.

For edits of an attached or replied photo, the agent treats user-specified changes as creative instructions. A comparison alone does not establish a person’s actual appearance. When an edit depends on chat evidence, retries keep that requirement. An unresolved single edit stops at the normal iteration limit and reports that no job started.

A drawing brief mentioning a queue and GPT Image does not trigger a task lookup. A separate status question in the same request still does. Atlas content safety rejections show a moderation notice in the shared status and task lookup.

Short follow-ups such as “И где?” and “Что за ошибка?” use the replied task number or recent private-chat jobs. Status-only questions cannot start paid tools. A single queued image still gets its own receipt after a status lookup. The archive recap accepts “нафлудили на N сообщений” with the same 300-message limit as explicit recent windows.

If the model attempts a no-tool final answer to an explicit current-user task-status/progress question, a one-shot deterministic watchdog invokes `task_status` before finalization. A single parsed `задача/task #ID` is passed through; a no-ID request queries recent user-facing tasks; multiple IDs are left for clarification. The watchdog injects a valid assistant tool-use plus tool-result pair, so the next model pass uses the same trusted evidence and integrity boundary as a native tool call. It ignores quoted/code/example/history/translation text, ordinary uses of “status” or «готово», synthetic turns, tools-disabled turns, and any turn where the model already called `task_status`.

The original loops can ask the model to reconsider a missing image call once. Blank text, attached photos, captions and repeated prose never authorize a native generation or edit. A paid handler requires a tool call. The standalone Harness has no image watchdog.

**Answer-quality contract (`chat_gpt.agent_prompt`).** Correctness and truthful action state precede comedy. Ordinary replies target 1–3 sentences and roughly 500 characters; longer output is reserved for tasks that need detail. The persona uses one contextual joke rather than participant roll-calls or recycled «печь»/«выползет сам»/«Дзен постигнут»/✌️ endings. It admits uncertainty, never invents causal stories for failures or latency, and verifies user corrections instead of defensively repeating a claim. `get_random_phrase` is reserved for explicit phrase/insult/persona requests. Google search is mandatory for current or niche factual claims, medical/high-stakes questions, and explicit lookup requests; otherwise answer directly. Search is bounded to one initial query plus one meaningful reformulation, then an honest uncertainty statement. The dry translation-only contract and authoritative `task_status` rules override persona flourishes.

**Components:**
- `Agent::ToolRegistry` — central registry; tools register via `ToolRegistry.register(name:, description:, parameters:, handler:, admin_only:)`
- `Agent::Runner` and `AgentV2::Engine` orchestrate tool calls and vision using the shared `Agent::Turn`.
- `lib/agent/tools/*.rb` — tool definitions (radio×8, weather, google_search, knowledge×3, horoscope, compose_song, generate_image, task_status, load_messages, view_image, admin-only inspect_bot_state)

**Tool-calling formats:**
- Anthropic: `tools: [{name, description, input_schema}]`, response `content: [{type: "tool_use"}]`, results as `{type: "tool_result"}`
- OpenAI: `tools: [{type: "function", function: {...}}]`, response `tool_calls: [...]`, results as `{role: "tool"}`

Admin-only tools are filtered from definitions AND checked at execution time (denial messages pulled from `Settings.replies['admin_denied']`). `Runner(excluded_tools:)` provides the same advertise-plus-execute hard boundary for turn-specific exclusions. Tool results are truncated to 2000 chars.

**Runtime diagnostics — `inspect_bot_state`:** admin-only, read-only tool backed by `Agent::BotState` and `TaskRunner.state_snapshot`. `view=overview` reports bot uptime, poller health/capacity, currently claimed task IDs, registered task types, active non-secret model settings, and queue aggregates; `view=tasks` reports up to five recent tasks from the current chat; `task_id` gives one task. The split keeps the JSON below Runner's 2000-character tool-result cap. A requested ID is restricted to the current chat; other chats contribute counts only, never request/error content. URLs and token-like strings in task summaries/errors are redacted before entering the LLM context.

**User task truth — `task_status`:** read-only and scoped by chat and, in forums, by the current topic for both recent jobs and explicit IDs. Jobs from another topic look missing. SQLite checks the topic in task params before applying the limit. Explicit `task_id` must be a positive Integer and explicit `limit` an Integer clamped to 1–5; invalid values never widen to recent tasks. With no ID, the tool ranks newest-first (creation time, then ID) among only user-facing image/Suno task types, so `agent_event`, knowledge, cron, and housekeeping rows cannot displace the requested work. One match yields same-task action evidence plus deterministic `display_text`; queued, running, retrying, delivery, completed, failed, and cancelled states receive distinct wording. A batch supplies one deterministic line per task while the at-most-five compact `items` carry each identity and lifecycle; the outer action remains deferred/unknown unless every item is completed/delivered, so one successful item cannot bless its siblings.

The query selects compact lifecycle columns including ID/type/coarse status, `lifecycle_phase`, `delivery_status`, `retry_count`, processing-cycle counters, and update time. For failed image jobs SQLite also projects the fixed values `payment_required` or `moderation` only when the stored failure reason matches. A submit HTTP 402 is terminal. Both the shared Telegram status and the failure notice explain the payment issue without retrying or switching providers. The query never loads params/results, external IDs, prompts, provider data, URLs, or inline base64. `processing_cycles` is TaskRunner handler/poll work, not retries; `retry_count` changes only through the canonical `mark_retrying!` transition, including bounded delivery and persistence retries. Coarse terminal status wins over stale phase metadata, while a still-pending bounded retry is always projected as active `retrying` with nonterminal delivery (`pending`, never `failed`). Delivery is handler-owned: image and Suno tasks become completed/delivered only after strict Telegram acceptance plus local persistence. A Suno persistence failure may truthfully be failed with delivery still delivered—the media reached Telegram but local indexing did not. Partial separation delivery becomes failed/failed only after its retry budget is exhausted and lists delivered versus missing stems in its event. Generic completion stays unknown without explicit evidence. Missing/foreign/invalid/unavailable lookups produce deferred/unknown action evidence. The prompt requires the newest trusted launch/status evidence for queue/generation/retry/completion/delivery claims and requires honest unknown status plus `task_status` when evidence is absent.

**Vision support:** When a user attaches or replies to a photo with a bot-addressed message (e.g. "бот что тут?"), `GptChat` downloads the photo via `TelegramFile.download_image` (getFile → token URL → base64), and passes it to the selected engine, which routes the turn to the `agent_vision` setting and builds a multi-modal message with an `image` content block (Anthropic shape; `GptMaster` converts to OpenAI `image_url` data-URI at the wire for openai-compat providers). Falls back to text-only if the download fails or there's no photo.

**Audio source resolution:** `GptChat#attached_audio` delegates to `AudioAttachment.resolve` (`lib/audio_attachment.rb`) — (1) the current message's audio/voice/audio-MIME document (`source: :message`); (2) the reply target's (`:reply`); (3) a lookback over stored user rows (`:lookback`, plus `age_min` and `uploader_uid`): last `LOOKBACK_ROWS` (20) rows AND at most `LOOKBACK_MAX_AGE_MIN` (30) minutes old, thread-filtered only in real forum chats (`chat.is_forum` — in non-forum supergroups `message_thread_id` is just a reply-chain root). The 30-minute bound exists because rows alone didn't bound staleness: prod 2026-08-24 a quiet DM's 20-row window reached a 12-day-old upload and the wrong song was covered; 2026-09-04 a 7-hour-old group upload turned "спой песню" into a cover. `Agent::Turn` passes `audio_source` (plus `user_initiated` and `forum_thread_id`) into `tool_ctx` so a tool can tell an attachment on the request from an implied one — `separate_vocals` uses it; `cover_audio`/`add_vocals` still take any resolved audio as their upload — and words `audio_hint` by source: `:message`/`:reply` → "[К сообщению прикреплён аудиофайл …]"; `:lookback` → "[К этому сообщению аудио НЕ прикреплено. В чате N мин назад <кто> прислал(а) …, используй только если запрос явно про этот трек, иначе спроси]".

When the user replies to a text answer about an earlier image, `GptChat` follows a bounded same-chat, same-topic reply chain to keep that photo identifiable. The matched reply gets `linked_photo_id` and the referenced ancestors are present in context. The agent can inspect the original photo if needed and distinguish reading visible text from translating what it already decoded. If an answer from the supplied photo exhausts its token budget without emitting text, the agent can try once for a direct answer from the same pixels. This recovery disables extended reasoning and tool calls and has a 15-second deadline.

**Historical images — `view_image` tool:** incoming photos are persisted by `MessageResponder#save_message` as `messages.attachment_photo_file_id` (largest photo size ≤1280px; photo-only messages get body `[фото]`), and the bot's **own sent images** (deliver `:image`, image_gen output, Suno cover art) are captured the same way by `Message.persist_bot_reply` from the sendPhoto/sendMediaGroup response — so the agent can re-view its generation results. `ChatContext.serialize_msg` flags such rows with `photo: true` (the file_id itself never enters the LLM context). When the agent wants to see one of those images, it calls `view_image(message_id:)`; the handler resolves the file_id from DB, downloads via `TelegramFile.download_image`, and returns `Agent::ToolResult.image`. `Agent::Turn` then:
1. Queues the payload in `@pending_images` (`materialize_result` checks `image?` *before* the deferred guard — an image result that fell through would be silently dropped).
2. After **all** of the iteration's tool-result messages are appended (openai requires every `tool_call` answered before another role appears), injects the image: for openai providers as a fresh `user` turn carrying the image block(s); for Anthropic merged into the last `tool_result` user message (Anthropic forbids consecutive user turns; one user turn may hold `tool_result` + `image` blocks together).
3. Upgrades `@setting` to `agent_vision` for the rest of the turn — guarded by `can_view_image?` (computed at init, exposed as `ctx[:can_view_image]`): true only when already on `agent_vision` or when `agent_vision` exists **and shares `api_type`** with the active setting, because the switch replays provider-shaped accumulated messages. On upgrade, DeepSeek's `reasoning_content` field is stripped from accumulated assistant messages (another openai-compat endpoint may reject the unknown field on replay). When `can_view_image` is false (e.g. cross-api_type config), the tool degrades to a polite text reply instead of corrupting the request.

Cost note: an injected base64 image rides every subsequent iteration of the agent loop. The persisted photo size is capped at ≤1280px, and `GptMaster#dump_gpt` redacts base64 image payloads (both Anthropic `image` and OpenAI `image_url` shapes) from `gpt.log` to keep log volume sane. Limitations: only photos received **after** this feature deployed have a stored file_id (no backfill possible); images sent as uncompressed documents (`message.document` with `image/*` MIME) are not captured — matches the existing `extract_image` behavior.

### Agent Event Loop — `lib/task_handlers/agent_event_handler.rb`

Text reply delivery failures produce a typed `telegram_reply_delivery` event through `Agent::ErrorReporter`. It carries the originating topic and posts fixed user-facing text. The notice reuses the search delivery checkpoint and stores the Telegram receipt before local persistence. A proven pre-send connection failure can release the notice checkpoint for a retry. Internal connection details stay out of the notice.

Image failures and selected Suno outcomes create an `agent_event` BackgroundTask via the `lib/task_handlers/agent_event_emitter.rb` mixin. Other terminal task/runtime failures are bridged centrally by `Agent::ErrorReporter` as `runtime_error`. `AgentEventHandler` normally runs the selected engine with a synthetic `[СЛУЖЕБНОЕ СОБЫТИЕ]` message; image failure events are the exception and use `ImageFailureNotice.render` directly from their event type, parent task ID, and allowlisted stage/reason. Their user-facing text is deterministic and does not invoke the model.

Synthetic turns never inherit admin authority: their synthetic user has role `member`. Generic `runtime_error` turns additionally run with `tools_enabled: false`; the runner omits tool definitions **and rejects provider-supplied tool calls at execution time**. Image-failure events do not create a synthetic Runner turn, so they cannot use tools or mutate scratchpad state; the deterministic renderer only uses typed event fields and never incorporates raw diagnostics as instructions. Other synthetic event prompts escape diagnostic details inside an explicit untrusted-data delimiter, so a forged closing tag cannot turn exception/user text into instructions. Tailored informational events retain the 10/hour/chat cap. Parent-backed terminal task errors remain one-per-parent-task; parentless runtime failures are fingerprint-coalesced for five minutes and capped. Loop protection is structural: errors while processing an `agent_event` are logged and marked failed but never enqueue another `agent_event`.

An image terminal failure first stores a sanitized `terminal_failure_transition` checkpoint in the parent params, then writes the terminal parent state and its parent-keyed notification record in one transaction. A failed checkpoint write is an ordinary bounded handler exception; it is never wrapped as the no-attempt transition retry. The parent row is updated first to acquire SQLite's write lock; the transaction then reuses any existing parent-keyed `agent_event` or `failure_notice` regardless of its status, otherwise it inserts an agent event and falls back to one durable notice if the event insert is suppressed or fails. If both notification inserts fail, the parent transaction rolls back while the checkpoint remains. On the next cycle or after process restart, `ImageGenTaskHandler` replays only the terminal state+notice write from that checkpoint; it never re-enters composition, submission, or a paid provider call. This makes duplicate/restarted failure handling idempotent without a migration or a cross-process uniqueness index. Existing event rows with cached `reply_text` and legacy notice rows containing only `text` keep their stored wording for compatibility. `FailureNoticeHandler` delivers with a five-attempt budget, requires a positive-integer Telegram acknowledgement, stores its compact receipt before message persistence, and retries persistence without resending. Faraday timeout/connection/SSL errors and Telegram `ResponseError#error_code` 429/5xx are retryable; a definitive Telegram 4xx rejection fails immediately. Transport ambiguity at exhaustion leaves delivery `unknown` unless a receipt proves acceptance or a definitive rejection proves failure. `Agent::ErrorReporter` ignores this internal task type, so TaskRunner emits neither a generic timeout message nor a duplicate runtime event.

For `agent_event` image failures, `AgentEventHandler` instead caches `ImageFailureNotice.render` text and the originating topic before the first send. Faraday timeout/connection/SSL errors, malformed/truncated JSON, Telegram's HTTP-200 conversion errors, and other unclassified send/response errors return pending/retrying within the event attempt budget; retries reuse the same wording and topic, and a persisted Telegram receipt prevents another send. Once a no-receipt attempt is ambiguous, `delivery_ambiguous` stays in params across retries. A later definitive Telegram rejection cannot erase the earlier uncertainty: only a valid receipt establishes delivered, and terminal status after ambiguity is failed/unknown. Without an earlier ambiguous attempt, a structured definitive rejection is failed/failed. TaskRunner suppresses its generic timeout send and runtime event for these typed image events. If the image parent+notice DB transaction fails, `BackgroundTask::NotificationTransitionPending` keeps the parent pending/retrying without spending provider attempts or creating a competing runtime error, even when the task is at its attempt limit.

Suno upload tasks use their own event types (`cover_failed`, `add_vocals_failed`) whose descriptions tell the agent not to replace the cover with a from-scratch song without consent and to offer `retry_of_task_id` instead (see "Upload-source failures"); separation emits `separation_failed` / `separation_delivery_failed`.

Suno distinguishes two terminal boundaries. `song_delivery_failed` means Telegram never produced a valid receipt after bounded cross-cycle delivery attempts, so the task is failed/failed and the agent may offer re-generation. `song_persistence_failed` means Telegram accepted the complete media group but bounded local `Message` reconciliation failed; the task is failed with delivery still `delivered`, and its event explicitly forbids resending. Equivalent cover-art, WAV, and separation persistence events follow the same rule.

Per-chat rate limit: 10 emits per rolling hour. Loop protection: only image_gen/suno emit; agent_event itself doesn't (single-hop). See ADR-003 PR-2.

`AgentEventHandler#call` receives `(task, api)` from `TaskRunner` (no full `bot` object — `TaskRunner` only ever has `bot.api`), and forwards `api:` to the selected engine. The turn stores it as `@tool_ctx[:api]` so tools that need to call Telegram (e.g. `google_search` sending image media groups) work in this code path. Runner logs a warning at initialization if `api:` is nil — a future caller who forgets will see a greppable `Agent::Runner initialized without Telegram api` in logs instead of a masked `NoMethodError` deep in a tool's `rescue`. All callers (`GptChat`, `GptQuestion`, `AgentEventHandler`) pass `api:` directly; `bot:` is no longer accepted.

### Telegram reactions capture — `lib/bot.rb` + `lib/bot_dispatcher.rb`
Powers Quote-of-the-day and Wrapped "funniest". `lib/bot.rb` opts into reaction updates via `allowed_updates: ALLOWED_UPDATES` in `ListenSupervisor`'s `client_options` (passed to `Client.run`) — the list **replaces** Telegram's server default (which omits reaction types), so it enumerates every consumed update type; passing it to `bot.listen` would be a no-op (only `Client#initialize`'s options reach `getUpdates`). `BotDispatcher` gains two branches:

- `MessageReactionCountUpdated` → **authoritative**: `reactions_count = Σ total_count` (overwrite, never increment — self-heals any drift).
- `MessageReactionUpdated` → per-user delta `new_reaction.size − old_reaction.size` (Telegram coalesces a user's reactions into full before/after sets: swap = 0, add = +1), clamped at 0 via `MAX(0, …)`. Best-effort only; needs the bot to be a **group admin** to be delivered at all (confirmed for the main prod chats). `user` can be nil (anonymous `actor_chat`) — irrelevant, only the delta is used.

Reaction updates carry no `from`/chat-type, so a dedicated `reaction_authorized?` gates on the `chats` allowlist only (no super-admin private-chat shortcut). Rows are matched by `(chat_id, message_id)` (existing index); unknown messages are silently skipped. Write traffic: one UPDATE per reaction event + one per count event (~3–5× message write volume on a reaction-heavy chat) — statement-level pool checkouts, no contention with the 2-worker TaskRunner.

`Message.top_reacted(chat_id, since:, limit:, scope:)` is the single query surface: `scope: :user` → human rows only (Quote), `scope: :all` → bot rows included (Wrapped "funniest" — the dominant reacted content is the bot's own memes).

### Rules-war game — `lib/agent/scratchpad.rb` + `lib/agent/tools/rules.rb` + `lib/commands/rules.rb`
Gamifies the chat's emergent habit of setting "rules" through the bot. The store is the scratchpad's `rules` category — rules render into `{SCRATCHPAD}` on every agent turn, so the agent sees and honours them with zero extra plumbing.

**Store invariants** (all in `Agent::Scratchpad`):
- Rules are **exempt from `evict_until_under_cap`** (an active rule must never vanish silently) **and from generic `prune_expired`** — expired rules are deleted *only* by `pop_expired_rules` (CronScheduler) so each gets its obituary exactly once. `rules()`/`render` filter expired at read, so a dead rule is never *enforced* during the ≤60s pop window.
- Spam bounds: **one-rule-per-citizen** (a new rule auto-repeals the author's previous one; `add_rule` returns `{rule:, repealed:, evicted:}` so the agent announces the trade-in publicly), `MAX_RULES = 20` backstop (oldest evicted), content truncated to 200 chars.
- `add_rule` is a **separate method** — the generic `add` keeps its bare-`"sp-NNN"`-string contract (the Runner's deferred-intent writer depends on it) and rejects `category: 'rules'`; `Scratchpad.remove` (the `forget` tool) cannot delete rules. Rule ids are a separate monotonic `r-NNN` sequence (never reused).
- Court rules (`set_by: 0`, rendered «суд», `court: true`) bypass one-rule-per-citizen but cap at 1 per chat, 12h expiry.

**Agent tools** (`lib/agent/tools/rules.rb`): `set_rule(content)` (author = `ctx[:user]`), `repeal_rule(id)` (author/admin only; court rules admin-only), `challenge_rule(id)` — the **public dice trial**: `api.send_dice` rolls Telegram's animated 🎲 in the chat (value is in the API response immediately; **no sleep in the handler** — it runs synchronously inside `bot.listen`'s single-threaded loop). Outcome: 4–6 rule repealed; 2–3 survives +6h «за неуважение к суду»; 1 critical fail — survives, +6h, and the tool result instructs the agent to compose a counter-rule via `court_rule(content, target)`. Survival increments `challenges_survived` (surfaced **post-increment**; ≥3 triggers the «Конституционный статус» award suggestion). `sendDice` failure falls back to internal `rand(1..6)` (flagged in the narration). Throttle: 6 trials/chat/hour via the scratchpad top-level `challenge_log` (pruned to the trailing hour on write).

**Lister**: `бот правила` (`Commands::Rules`) renders the constitution («📜 УСТАВ ЧАТА», ст. r-NNN per rule) deterministically — no LLM.

**Obituaries**: each CronScheduler tick pops expired rules per chat and enqueues at most **one** `rule_obituary` task (single obituary, or a combined «братская могила» listing several); cap 3/chat/local-day — past it, rules are popped silently. `RuleObituaryHandler` renders only what task params carry.

### Auto-awards — `lib/agent/tools/award.rb`
`make_award(recipient, reason)` composes a ceremonial award request and enqueues a normal `image_generate` task with `award: true` — the full enrichment + delivery pipeline is reused. It returns a trusted `ToolResult.action` keyed exactly like `generate_image` (`task_id`, `task_type: image_generate`, queued phase, pending delivery), so later `task_status` evidence for the same identity replaces the queue acknowledgement. It snapshots `ctx[:forum_thread_id]` into task params, so award prompt context, image delivery, persistence, notices, and events stay in the originating topic. `ImageGenTaskHandler#caption_for` (shared by the sync CloseRouter path AND the async Flux/Atlas path) uses `🏆` as the entire award caption. Rides the `image` rate-limit bucket with the standard deferred pattern. The agent also hands out awards on dice-trial outcomes (challenge_rule's result text suggests them — prompt-level wiring, no extra plumbing).

### Chat Wrapped — `lib/chat_wrapped.rb` + `lib/task_handlers/wrapped_digest_handler.rb` + `lib/commands/wrapped.rb`
`ChatWrapped.generate(chat_id)` — deterministic 7-day stats (messages, top poster, images + top commissioner, songs, active rules, funniest via `top_reacted(scope: :all)`); plain text, no LLM. Two surfaces: `бот итоги` (on-demand, **read-only**) and the weekly `weekly_wrapped` task auto-posted by `CronScheduler#maybe_fire_digests` per the `digests:` settings block (fire-once-per-day guard keyed on local-midnight-in-UTC; no-ops while `digests.chat_id` is nil, so dev/test stay silent; the `digests.news` key is inert config reserved for the future news-digest feature — enqueueing `daily_news` without a handler would mark-failed + error-notify).

**«Революция»** (10% per weekly post, never on-demand): wipes all rules (`Scratchpad.clear_rules`) and appends a banner line. Retry-safe: the roll happens once and is persisted into task params *before* any send; a handler retry re-reads it (no re-roll, no double-wipe — `clear_rules` is idempotent).

### Quote of the day — `lib/commands/quote.rb`
`бот цитата` — random pick from the top-10 most-reacted *human* messages of the last 30 days (`top_reacted(scope: :user)`), formatted with a `tg://user?id=` author mention. Graceful fallback while reactions accrue post-deploy.

### Background Task Queue — `lib/task_runner.rb` + `lib/task_handlers/`
Generic DB-backed persistent task system for long-running operations. A poller thread runs inside the bot process (started in `Telegram::Bot::Client.run`, reusing `bot.api`).

**Components:**
- `BackgroundTask` model — ActiveRecord wrapper with validated lifecycle helpers: `claim_start!` (atomic queued → processing claim), `cancel_before_start!` (atomic image cancellation), `mark_processing!`, `mark_delivering!`, `mark_persisting_delivery!`, `mark_retrying!` (increments `retry_count`), `mark_done!`, `mark_failed!`, `increment_attempts!`, and `timed_out?`. Attempts remain the handler/poll budget; phase and retry count are separate.
- `TaskRunner` — generic poller + handler registry. Polls pending tasks every 15s, dispatches to registered handlers by `task_type`; the first worker cycle atomically claims queued work, while later processing/retrying/delivery/persistence phases remain dispatchable without rewriting their phase. The `poll_cycle` boundary reports dispatcher/DB faults to super-admin agent loops and lets the forever-loop continue. A failed atomic image parent+notice transition raises `BackgroundTask::NotificationTransitionPending` only after TaskRunner can reload the durable parent checkpoint; then it leaves the parent pending/retrying without spending its provider attempt budget or creating a competing event. Checkpoint-write failures instead consume a bounded exception attempt. Initial task-row lookup errors are logged with the dispatch ID and cannot be masked by treating that integer as an ActiveRecord row.
- `TaskDeliveryErrors` (`lib/task_handlers/task_delivery_errors.rb`) — shared structured classifier for Faraday transport/SSL failures and Telegram `ResponseError#error_code` (429/5xx retryable, other 4xx definitive). TaskRunner counts every exception-raising handler cycle against `max_attempts`; notification handlers catch these errors themselves and apply their own bounded policy.
- `TaskRunner.state_snapshot` — mutex-protected read-only runtime view used by `inspect_bot_state` (`running`, processing IDs, worker/poll limits, registered handler types); callers receive copies and cannot mutate dispatcher state
- `Agent::ErrorReporter` — terminal failure bridge. TaskRunner invokes it for unknown task types, timeouts, exhausted exceptions, and handlers returning `:failed`; it preserves an existing task-specific event or creates one sanitized `runtime_error` event for the agent. Feature-event metadata (`user_notified`, `forum_thread_id`) is included atomically in the `agent_event` row's initial params JSON—never patched in a second write—so a worker cannot observe an event before its suppression/thread-routing flags exist.
- Lifecycle state is written by producers/handlers, not reconstructed by `task_status`: TaskRunner claims queued work once and preserves later phases; every bounded handler retry uses `mark_retrying!`; image generation and all Suno handlers write durable result → delivering → compact Telegram receipt → persisting_delivery → completed/delivered. A receipt sets delivery delivered before local reconciliation, so an exhausted persistence path is failed/delivered rather than pretending Telegram lost the media. Agent events persist indexed `parent_task_id` and allowlisted image failure stage/reason atomically; image failure notices are rendered deterministically from those fields. Delivery-failure events atomically mark the parent's delivery state. New task families must maintain these typed columns.
- Pre-start image cancellation is local-only: `бот отмени задачу #N` checks chat, positive originating user ID, and confirmed forum topic from task params; only a pending `queued` image task can transition to `cancelled`. The original user request must contain the explicit task ID; replying `отмени` to ordinary bot prose is insufficient because those acknowledgements have no authenticated task-correlation marker. The competing `TaskRunner` start claim uses a conditional update, so only one transition wins. A successful cancellation is `status/phase: cancelled` evidence for the image task and supersedes its queued launch evidence; a rejected cancellation is plain operation-failure text with no image-task state evidence. Legacy tasks without origin metadata cannot be cancelled. Once work has started, cancellation is refused; no provider-native cancellation is implied.
- Handler classes in `lib/task_handlers/` — each implements `def call(task, api)` returning `:pending`, `:done`, or `:failed`

**Adding a new task type:**
1. Create `lib/task_handlers/my_handler.rb` with `def call(task, api)` method
2. Register: `TaskRunner.register('my_type', MyHandler)`
3. Enqueue: `BackgroundTask.create!(task_type: 'my_type', chat_id: ..., params: {}.to_json)`

**Current handlers:**
- `SunoTaskHandler` (`suno_generate`) — LLM request parsing → GPT lyrics composition → LLM tag enrichment → Suno API submit (per-task `model`, default V6_1_WILD) → poll → download both clip variants → send as media group with `Performer_-_Song_Name.mp3` filenames → durably send and persist lyrics as a reply. Audio and lyrics each cross a receipt checkpoint, so re-entry reconciles rather than duplicates either send. Uses `ChatContext` for context-aware lyrics. Triggered exclusively via the `compose_song` agent tool (no direct command).
- `ImageGenTaskHandler` (`image_generate`) — optional LLM English prompt enrichment (with chat context + knowledge) → selected image backend submit → optional poll → Telegram acceptance → centralized message persistence. Provider results and Telegram receipts are cached as separate durable phases; the task becomes `done` only after the accepted send has a local `Message` row (or an existing correlated row proves it was already persisted). Uses `ChatContext` for context-aware prompts. Tasks are produced by the `generate_image` and `make_award` agent tools (no direct command). `generate_image` returns `ToolResult.action(status: :queued, action: 'generate_image', task_id: task.id, task_type: 'image_generate', ...)`, giving later `task_status` evidence the same durable identity.
- `KnowledgeReviewHandler` (`knowledge_review`, plus the legacy `knowledge_compact` type as a drain for pending rows) — calls `KnowledgeBase.review!` for the task's chat; logs to `log/knowledge_compact.log`; rescues and marks the task failed itself rather than letting TaskRunner post an error into the chat.
- `WrappedDigestHandler` (`weekly_wrapped`) — weekly Chat Wrapped auto-post with the retry-safe «Революция» roll (see "Chat Wrapped"). Enqueued by `CronScheduler#maybe_fire_digests`.
- `RuleObituaryHandler` (`rule_obituary`) — template obituary post for expired rules-war rules (no LLM); batching/caps owned by the cron tick (see "Rules-war game").
- `SunoSeparateVocalsHandler` (`suno_separate_vocals`) — Suno vocal/stem separation → poll → deliver stems as audio media groups (see "Suno vocal/stem separation"). Triggered via the `separate_vocals` agent tool.

### ChatContext — `lib/chat_context.rb`

The foreground agent gets recent messages from the active topic plus reply backfill. A forum message with no thread ID stays in General. The live Telegram reply can supply full text, caption and selected quote even when the parent has no stored row. The selected quote narrows proof requests. The history tool uses the same topic for its anchor and neighbors. A forwarded row identifies the forwarder. The bot treats the original author as unknown when Telegram provides no author. Proof, explicit search, translation and supplied-text explanation skip automatic knowledge lookup. Short pronoun follow-ups use the live reply as the knowledge query when available.
Single source of truth for chat context and knowledge lookup. Included by task handlers (directly) and by `GptHelpers` (which delegates with auto-passed `chat_id` + current `message_thread_id`). Provides:
- `get_chat_context(chat_id, thread_id: nil)` — fetches the last N messages as a JSON array. Each entry is `{id, role: 'bot'|'user', who, msg}` with optional `reply_to`, `thread`, `fwd`, `edited`, `audio`, `audio_meta`, `photo` (`photo: true` marks a stored photo attachment the agent can fetch via the `view_image` tool; the underlying `attachment_photo_file_id` stays DB-internal). `role` is the structural disambiguator between user input and the bot's own prior outputs (replaces name-string matching against the bot's display name). `who` is a structured object — for users `{uid, username?, first_name?, last_name?}` (only present fields, or `{unknown:true}` when nothing is known); for the bot `{name: 'Жзяцля'}`. `uid` is included so the agent can mention users without a Telegram username via Markdown `[Name](tg://user?id=UID)`. A non-nil `thread_id` genuinely filters both the main history window and reply-target backfill to that forum topic. Callers must pass it only after confirming the Telegram chat is a forum: `Commands::GptHelpers` uses `AudioAttachment.forum?(message)` because ordinary supergroups may populate `message_thread_id` with reply-root metadata. Passing nil deliberately preserves full-chat context for DMs and non-forum groups. When any in-window `reply_to` points to a `message_id` that isn't in the window, the helper fetches that one same-scope row and prepends it (one-hop out-of-window backfill). Rescues to `''` on error.
- `get_relevant_knowledge(query, chat_id)` — embeds query, retrieves top-K knowledge facts as JSON; rescues to `''` on error
- `ChatContext.serialize_msg(row)` — module method shared by `get_chat_context` and the `load_messages` agent tool to produce the hash described above.
- `ChatContext.identity_for_row(row)` — module helper: builds the `who` object (only includes non-blank fields; falls back to `{unknown:true}`).
- `ChatContext.display_name(name:, first_name:, last_name:)` — module helper: flat-string label used by `Agent::Turn#trigger_user_display`. Shared with `serialize_msg` so the trigger line and history rows agree on every formatting edge case.

### SunoClient — `lib/suno_client.rb`

A single requested song uses its source message as its job key even if a separate explanation is due. Once a song, cover or vocal job is queued, a retry in the same turn reuses its receipt. A single queued job cannot turn into a batch on retry. Cover art resolves a completed song within the topic and carries that song ID into the queued job. A short confirmation binds to a single same-topic offer and its audio source when applicable. Image and Suno tool tasks record the direct Telegram update’s message ID in the task row. If Telegram replays that update after enqueue but before acknowledgement, the responder returns the existing task numbers. A metal genre correction such as «это не хэви металл, а пауэр металл» keeps heavy metal as the target and puts power metal in the negative tags.

HTTP client for the Suno AI song generation API (`sunoapi.org`). Key methods:
- **Model selection** uses `suno.model` (default and fallback `V6_1_WILD`) and `suno.models` (also `V6_1`, `V6_WILD`, `V6`, `V5_5`). Wild varies melodies between takes. The optional `model` enum for `compose_song`, `cover_audio` and `add_vocals` is read at schema build time. `SunoToolModel.resolve` rejects unknown explicit choices before rate limiting and stores the canonical choice in task params. Upload retries inherit the model if still allowed. Deferred upload intents retain the selection. `SunoClient#resolve_model` falls back to the configured default for missing or obsolete values. Submission logs show the requested model and Max Mode. The provider's `modelName` is stored as `model_name` per clip.
- **Max Mode** costs twice the normal credits (24 instead of 12 for either 6.1 model). All three tools declare an optional `max_mode` boolean. The agent should select it only on an explicit request. Only literal true sends `maxMode: true`. Generate always uses custom mode, including instrumentals. Upload & Cover allows Max Mode in both modes. Add Vocals omits `customMode`. V5_5 with Max Mode is rejected before enqueue. Automatic retries of the same task retain Max Mode. A fresh `retry_of_task_id` uses the flag supplied on that call.
- `submit(title:, lyrics:, tags:, negative_tags: '', instrumental: false, model: nil)` — POST to `/api/v1/generate`, returns `task_id`. `negative_tags` maps to Suno's `negativeTags` field (exclusions applied after positives); the key is **dropped from the POST body** when the value is empty (mirrors `vocal_gender` conditional in `add_vocals`/`cover_audio`).
- `poll_once(task_id)` — GET status, returns `:pending`, `Array<{ audio_url:, title:, duration:, lyrics: }>` (all clip variants), `:retry` (SUCCESS without clips), `{ generation_failed: true, error: }` (`CREATE_TASK_FAILED` / `GENERATE_AUDIO_FAILED`, Suno's reason included and logged — the handler decides per task type), or `{ failed: true, error: }` (permanent: `SENSITIVE_WORD_ERROR`, error fields while PENDING)
- `add_vocals(...)` always sends nonempty `negativeTags` (default `instrumental only`) — required by the add-vocals endpoint, unlike generate / upload-cover where it is dropped when empty
- `compose(...)` — blocking convenience (submit + poll loop)
- `SunoClient.resolve_genre(text)` — maps Russian genre names to English style tags (~50 genres)
- `separate_vocals(type:, audio_url: | task_id:+audio_id:, stem_name:)` / `poll_separation_once(task_id)` — vocal/stem separation (see "Suno vocal/stem separation")
- **Important:** Suno blocks artist names in tags — describe sound characteristics instead

**Paid submission.** Every Suno worker uses `lib/task_handlers/suno_submission.rb`. Before the billable POST, a conditional update claims the pending row with `submit_in_flight`. A valid provider ID replaces that marker. A restart with an unresolved claim, a missing ID, a server error or a lost response terminates with `submit_outcome_unknown` and one parent-linked failure notice. The worker never guesses acceptance from an exception message.

`SunoClient::SubmitError#code` carries the HTTP or body code. A known pre-send connection failure or an explicit 405, 430 or 455 rejection releases the claim and uses the existing retry lifecycle for at most three attempts. Unsupported options and permanent rejections (400, 401, 404, 413, 429) fail immediately. Redact URLs in all diagnostics because they may contain Telegram tokens.

**Harness music jobs.** `lib/agent/tools/_suno_harness_brief.rb` maps declared fields to provider options. The agent chooses genre, style, voice, model, timing, MIDI and numeric controls. The selected style is final when supplied. The composer supplies missing style, lyrics, title or score. Conflicting controls fail before enqueue. The worker rejects retired models and preserves the exact submitted brief through quota waits. The keyword-based genre, title, voice, chord and control rules below apply to earlier engines.

#### Combined compose call
The optional `compose_song.title` is reserved for a name supplied by the user. An unnamed job has no title in its queue receipt. In the existing composer call, Sol chooses a short title from the song’s hook or imagery, or an imagined scene for an instrumental. For unnamed tracks the composer returns one JSON object with `tags` and a `title` of up to 80 characters. Only jobs that require writing lyrics include a `lyrics` field. The OpenAI provider receives a strict schema via `GptMaster.new(json_schema: ...)`. Other providers receive the same field instructions in the prompt. The handler validates the exact keys and values locally in either case. An unusable title triggers the existing preparation retry before Suno submission. The saved title travels with the prepared song through retries, both Telegram audio titles, the caption and cover art. MIDI mode omits the title from the Suno payload and uses the saved title on delivery.

For vocal jobs requiring new or revised lyrics, `SunoTaskHandler#compose_lyrics_and_tags` makes one GPT-6.2 Sol call with low reasoning effort (`setting: 'lyrics'`, `purpose: 'suno_compose'`). It receives the requested subject, exact chorus and musical requirements, plus the prior lyrics and revision feedback when applicable. The tool snapshots recent context in the source topic at enqueue time. When the user has already named the song, the composer returns two XML blocks.

```
<lyrics>
[Intro]
...full lyrics with section markers and stage directions...
[Outro]
</lyrics>

<tags>
industrial metal, Tanz-Metall, mid-tempo grinding stomp, ...
</tags>
```

Combining lyrics and tags lets the composer match the arrangement to the song in one request. The prompt combines `Settings.suno['lyrics_prompt']`, `TAGS_PROMPT` and the response format for this job. On malformed output, `bail_or_retry` records `prompt_failures` and leaves retries to a later TaskRunner cycle.

Full user-supplied lyrics take the style enrichment path and reach Suno verbatim. This path omits instructions for writing or revising lyrics. It returns plain tags for a named track or the two-field JSON object for an unnamed one. A requested chorus is a required fragment for the composer. Instrumentals use the same style enrichment path and submit `instrumental: true` in custom mode with style tags. They skip lyric delivery. Exact musical requirements are kept in the style field, and the prepared payload is reused on retries. Suno interprets the style as a direction for generation. A complete brief is required when the user repeats a rate-limited request. A composer refusal marks the Suno task failed and sends a fixed notice in the original topic without starting an agent turn.

#### Tag-ordering convention (TAGS_PROMPT)
`SunoTaskHandler::TAGS_PROMPT` instructs the enrichment LLM (GPT-6.2 Sol via `setting: 'lyrics'`) to emit tags in *genre → mood → instruments → vocals → mix* order, ~120–180 chars total. Mix descriptors (`polished production`, `lo-fi`, `wet reverb`, `dry mix`, `punchy drums`, `radio-ready`) are optional seasoning — composer skips when generic. **Negatives are NOT emitted into the tag string** — they flow exclusively through the structured `negative_tags` agent-tool param → `SunoClient#submit(negative_tags:)` → Suno's `negativeTags` POST field (omitted from the body when empty). Inlining `"no X / without Y"` inside `tags` would let Suno parse them as positive descriptors.

**Always-enrich (structural):** the `compose_song` agent tool does NOT accept a `tags` arg — the handler runs `resolve_tags` on every gen, regardless of agent input. Single source of truth for style emulation; eliminates the failure mode where the agent inlined generic genre tags and bypassed the enrichment path (prod task 1360, 2026-05-18). Tag input to enrichment is `genre + artist + title`. Artist-emulation rule in `TAGS_PROMPT`: when copying a specific artist's style, describe *distinctive* traits (vocal manner, timbre, phrasing, tempo, production quirks), not shared genre traits — e.g. Rammstein vs OOMPH share NDH but differ in operatic baritone / rolled R consonants / spoken-word verses / mid-tempo stomp / cinematic synths / glossy production.

#### Lyric-craft directives (lyrics_prompt)
**Russian diction.** The song and Add Vocals composers receive instructions to resolve stress in context, retain ё and use combining acute accents when requested. For a revision the routing tool accepts a locked chorus only if it occurs literally in the user request or source lyrics. This prevents a router draft from becoming mandatory sung text. Verbatim lyrics bypass composition.

Before checkpointing, `lib/suno_stress.rb` checks marked Russian words against the bundled read-only `config/ruaccent/stress.sqlite3`. It keeps spelling and capitalization, moving only combining acute accents. It skips directions, exact chorus fragments, unmarked words, unknowns and dictionary-listed homographs. The index contains compressed groups of word endings and stress positions keyed by four-letter prefixes. Run `python3 config/ruaccent/build.py` to rebuild from the pinned [RUAccent dictionary](https://huggingface.co/ruaccent/accentuator/tree/main/dictionary) with checksum validation. Python and the upstream download are only needed for a dictionary update. The MIT notice is in `config/ruaccent/LICENSE`.

**Revising an existing take.** For a change of voice on a bot song, the agent selects `compose_song` with `vocal_timing=fixed_backing` and `performance_only=true`. `Agent::SongRevision` resolves the completed song inside the chat and topic. The actual reply selects the entry in `delivery_receipt` and the matching `delivery_result.audio_id`. Missing or ambiguous take IDs and historical local mixes cannot start this cover. The handler supplies the original task and audio IDs to Suno Cover with the revised lyrics. It does not upload the recording or create a score. The source style informs the composer, the allowed model and numeric controls carry over unless overridden, and Max Mode requires a fresh request. The word check is independent of using the audio reference. A new arrangement with the same words uses standard timing. Failed take revisions get a terminal notice without an automatic replacement song. Suno can vary the backing.

**Title continuity.** Revisions inherit the song title unless the user requests another. For an unsaved draft, `lib/agent/tools/_suno_title.rb` recovers the requesting user's earlier quoted title only when it matches the bot draft heading and the opening sung lines match the submitted lyrics. The existing composer still names unnamed tracks.

**Performance instructions.** The routing tool asks for the original technique names and placement. The composer puts short cues at the affected phrases, with audible contrasts such as adding instruments during a crescendo and dropping them for a diminuendo. Chorus validation treats local cues as part of the section. These are performance suggestions. The generated audio needs separate listening checks for pronunciation, meter and execution.

**Explicit composition style.** A single line starting with `Style:` or `Стиль:` before the lyrics introduces a complete style block. SunoArrangement reads the original request, preferring a new labeled block in a follow-up. It preserves case, punctuation, spacing and continuation lines up to a blank line, another field or a section header. Known reference artists and API assignments are stripped as usual. The tool saves the result in `music_requirements` with `explicit_style: true` before model selection and validation. The handler uses that string as the final style, including on retries. It can still compose missing words or a title. Unlabeled briefs retain normal enrichment.

**Precise music briefs.** `compose_song` prefers regular `V6_1` when `music_requirements` or `midi_bars` is present and the model is enabled. Explicit choices win. Before model selection, `SunoArrangement.requirements` recovers a single explicitly requested major or minor key from English or Russian wording if the agent omitted it. An explicit follow-up key takes precedence over the source brief. The same requirements drive model selection, controls and saved style. `lib/suno_arrangement.rb` preserves the literal requirements, including repeated chords and case, ahead of optional tags. Before merging, it removes the named reference artist and API control assignments from both input strings, retaining the playing techniques. It filters competing tempo, meter, harmony and vocal tags and drops whole additions that exceed the style budget. Custom requests with requirements start with style weight 0.85, weirdness 0.25 and variety 0. Explicit slider values override these defaults. For compositions, covers and added vocals, `lib/suno_voice.rb` recovers explicit Russian and English single-voice instructions before enqueue. A current instruction takes precedence over a routed source, a tool argument or a retry default. The task stores `controls.vocal_gender` for composition and `vocal_gender` for uploads. Suno receives `vocalGender` as `m` or `f`. Instrumentals and mixed voices omit this preference. Section headers can specify voice and meter changes. These controls cannot guarantee the recorded result.

**MIDI reference.** `lib/suno_midi.rb` renders a bounded, single-track score from `midi_bpm` in quarter notes per minute and 1–64 `midi_bars`. A bar such as `5/4 3+2 D3,F3,A3,C4 | D4 E4 F4 A4 C5` specifies meter, grouping, simultaneous chord pitches, and optionally a melody with one step per denominator unit. A dash means rest. An optional prefix like `@80` changes the tempo until the next change. Melody durations such as `C4:3/8 D4:1/8 -:1/2` are fractions of a whole note, must resolve to integer ticks at 480 PPQ and must fill the bar exactly. The score is stored in the brief. Before the paid submit checkpoint the handler uploads it afresh to the provider's [temporary storage](https://docs.sunoapi.org/file-upload-api/quickstart). It never persists an upload URL. [MIDI generation](https://docs.sunoapi.org/suno-api/generate-music) uses non-custom mode with a MIDI URL, style, a descriptive prompt including exclusions, and optional lyric attachment. A non-custom vocal MIDI reference requires an explicit request. Supplied lyrics and fixed choruses retain their normal pre-submit protections, but the provider can alter words and timing. Max Mode and custom controls are incompatible. Supported MIDI models are V6_1, V6_1_WILD and V6_WILD. For other enabled models the tool records and reports the provider’s V6_WILD fallback when available. A rejected MIDI source ends the task.

**Score-guided vocal timing.** The agent selects `compose_song.vocal_timing` from the requested performance, including revisions. Meter or tempo changes, specific note lengths, dynamics and phrase synchronization can select an internal `score_cover` task without any MIDI wording. Instrumentals, explicit MIDI exclusions and variety skip automatic scoring. A non-custom vocal reference still requires an explicit request. Only the handler reads previously stored internal flags and anchors. Performance-only revisions use the original edit request and compare sung words in order, ignoring stress marks, case, punctuation and ё/е.

The handler checkpoints the lyrics, title and style before asking the lyrics model for a structured `suno_score`. Short lines may share a bar. Standalone directions take no time. The score includes up to 128 phrase cues and 1–256 bars lasting 6–480 seconds. Validate effective timing changes and optional total bar count before upload. Invalid scores spend the bounded composer retry budget and reuse the draft.

`lib/suno_guide.rb` runs `bin/suno_guide.py` on a single background worker before submission. A queued render returns `:waiting` without spending poll attempts. The renderer accepts only the score. It uses grouped accents, written note lengths and rests, tempo changes and dynamics. The composer supplies ordered phrase ranges from pp to ff. The handler maps their normalized text offsets to bar times, interpolating within shared bars. This shapes the reference. Suno decides the actual timing, instrumentation and expression.

The handler uploads the temporary guide and checkpoints one custom [Cover](https://docs.sunoapi.org/suno-api/upload-and-cover-audio) with the prepared words, title, style, voice, audio weight 1 and default style and weirdness weights 0.15 and 0.10. Cache both results. Upload the original file bytes with the original clip IDs and durations preserved in the task. There is no alignment, mixing or transcoding after generation. Download retries use the stored result. Telegram acceptance and persistence follow the shared receipt path. Unsent legacy `midi_mix` tasks resume as native Covers. Previously accepted local mixes retain their guard against requesting a different recording for WAV or stems. Run separate reference checks with `python3 test/suno_guide_test.py` with NumPy and FFmpeg.

Fresh vocal compositions default to a full song. The composer targets 24–36 sung lines for rock and punk and writes each chorus repeat in full. Before saving a draft or contacting Suno, the handler counts lines containing letters or digits outside section labels and parenthetical directions. Fresh songs require 12 such lines. Revisions must retain at least the source's sung line and nonempty chorus counts. The optional `compose_song.short_form` flag accommodates requested jingles, fragments, sparse vocals and explicit shortening, with at least one sung line. Verbatim lyrics and instrumentals bypass composition.

Unless the user requests translation or foreign words (`revision_language_change`), revisions of single-script Cyrillic or Latin lyrics reject new words in the other script. Mixed originals remain supported. Both JSON and XML drafts go through these checks before the paid request. Failed checks use the bounded composition retry budget with the original lyrics intact. These checks cannot guarantee pronunciation, meaning or audio duration.

`Settings.suno['lyrics_prompt']` carries an "ВЫРАЗИТЕЛЬНЫЕ СРЕДСТВА Suno" block telling the composer LLM to use Suno's vocal-control vocabulary sparingly:
- Short English delivery cues on their own lines use square brackets, e.g. [Chest Voice] or [Clipped Refrain]. Gender and register filtering preserves compatible timbre, articulation and mix details.
- Vocalizations inside hook/chorus — `Oooooh whoa-ah-ah`, `na-na-na`, `la-la-la`, `mmm-hmm`.
- Call-and-response with parenthetical backup answers — `Lead line (backup answer)`.
- Punctuation as pacing — `...` slows, `!` accents.
- Rhythm notation for solo/instrumental sections — `. . . ! . .` (dots = soft tick, `!` = accent).
- Prefer `[Instrumental Bridge]` or `[Solo]` over bare `[Bridge]` — Suno often mis-renders the latter.

Enumerated section-marker palette (composer picks only what fits the genre): `[Intro] [Verse] [Pre-Chorus] [Chorus] [Hook] [Post-Chorus] [Bridge] [Instrumental Bridge] [Interlude] [Break] [Build] [Drop] [Solo] [Instrumental] [Spoken Word] [Whisper] [Ad-lib] [Harmony] [Outro]`.

#### Cover Audio mode resolution
The `/api/v1/generate/upload-cover` endpoint takes a `customMode` flag + a `prompt` field whose meaning depends on mode — `customMode: true` sings `prompt` verbatim as lyrics (≤5000 chars on V5_5/V6); `customMode: false` treats `prompt` as a "core idea" theme and Suno auto-generates fresh lyrics from it (≤500 chars). Suno does NOT preserve the original mp3's lyrics in either mode. The tool exposes two explicit args: `lyrics` (verbatim user-provided text → custom mode) and `topic` (short Russian theme phrase → auto mode).

`SunoTaskHandler#resolve_cover_prompt` resolution order: `instrumental=true` → auto-mode + title-as-prompt (lyrics/topic ignored — prompt isn't sung under instrumental but Suno still requires a value); else `lyrics` (truncated to 5000) → `topic` (truncated to 500) → legacy `prompt` if present (back-compat for in-flight tasks at deploy time, treated as topic) → `title` fallback.

**Reply-target source-lyrics auto-fallback**: when the user replies to a previously-bot-generated Suno song asking for a remix without supplying explicit `lyrics`, `cover_audio` resolves `ctx[:reply_to_message_id]` → `Message.bg_task_external_id` → source `BackgroundTask` and copies lyrics from `params['lyrics']` (compose_song path) or first clip's `result.lyrics` (add_vocals/cover_audio path). Mirrors `cover_art`'s reply-target chain — robust against the lyrics scrolling out of the 50-msg chat-context window.

#### Add Vocals lyrics

`add_vocals` preserves supplied lyrics or asks the lyrics composer to write them from the vocal brief and requested language. The handler checkpoints the lyrics before the paid submission, then sends them in the dedicated `lyrics` field. Explicit lyrics for vocal covers also populate that field. Telegram lyric replies prefer supplied or composed words. When neither exists, the handler skips clip text that only repeats the submitted brief. Instrumental jobs omit lyric replies. The same check applies when reusing lyrics from a prior cover and includes truncated provider input. An unchanged retry keeps the lyrics. A new theme or language triggers composition unless the caller supplies new lyrics.

#### Upload-source failures (cover / add-vocals)
After provider acceptance, every worker keeps the external ID. A generation failure terminates the job and preserves its sanitized reason. SUCCESS without clips, a WAV URL or a cover image can be polled again within the same attempt budget. Empty separation results fail. None of these conditions triggers a second paid POST.

`mark_failed_and_notify` is task-type aware: chat notice "Не удалось сделать кавер" / "Не удалось добавить вокал" / "Не удалось сгенерировать песню"; agent_event `cover_failed` / `add_vocals_failed` / `song_failed[_after_retries]`; summary for upload tasks is `Кавер «title» (task #ID, режим auto|custom) | Стиль: … | Причина: … | <Suno detail>` (the song summary's topic falls back past empty strings to request/theme/title). The "don't swap a cover for a from-scratch song without consent; offer a later retry / another file / lyrics" directive lives in `AgentEventHandler::EVENT_DESCRIPTIONS`, not in the 600-char-capped summary.

**Retrying later.** `lib/agent/tools/_suno_retry.rb` resolves a `retry_of_task_id` only for a failed upload of the same type, owner, chat and exact topic. It refuses service turns, missing sources, conflicting URLs, unresolved submissions, uncertain delivery and pending or successful successors. Each new attempt uses a unique `song_request_key` for the retry lineage and its latest predecessor. A user can request a further retry after a confirmed failure. The worker refreshes Telegram file links at submit time.

#### DM audio follow-up — `lib/pending_audio_request.rb`
Prod 2026-08-24: a user wrote "сделай аранжировку этой песни" and sent the file a minute later; captionless audio never reaches the agent, so the request ran against a stale source. When `cover_audio` / `add_vocals` / `separate_vocals` find no source, the bucket isn't exhausted, and the turn is a real user turn in a private chat (`tool_ctx[:private_chat]`, `[:user_initiated]`, `[:request_text]`, `[:message_id]` — passed by GptChat → Runner), `PendingAudioRequest.offer` stores `{text, message_id, tool}` under `[chat_id, uid]` (in-memory, mutex, 10-min TTL) and the tool returns a **plain string** asking for the file — not `ToolResult.deferred`, so no scratchpad intention is left behind to be redone later. `MessageResponder#run_pending_audio_followup` takes the entry (once) when the user's next captionless audio / audio document arrives and runs `Commands::GptChat` with `cmd` = the stored text. Guards: DM only (an unrelated track in a group must not spend credits), voice notes never fire it, edits never fire it, other users can't consume it, any `GptChat#execute` by that user clears the entry first (a new question cancels the pending request), and every Suno tool calls `PendingAudioRequest.clear_for(ctx)` right before `BackgroundTask.create!` (a turn can offer the follow-up and then still create a task in a later iteration). A restart forgets pending entries.

#### Cover Art source resolution

For the harness, `lib/agent/tools/_suno_source.rb` resolves cover art, WAV and separation jobs against the current chat, exact topic and completed provider job. A Telegram reply selects a message. The stored delivery receipt identifies the take. Conflicting IDs, ambiguous clips and missing sources fail before enqueue. WAV and separation preserve clip positions even when a provider omits an audio ID. The harness never selects the latest job or a recent upload implicitly.

Earlier engines use this `cover_art` resolution chain: (1) explicit `args['suno_task_id']`; (2) `ctx[:reply_to_message_id]` → `Message.bg_task_external_id` (populated by both Suno handlers when persisting bot media rows); (3) most recent `done` task in chat across `suno_generate` / `suno_add_vocals` / `suno_cover_audio`. The reply-target step is what makes "бот, нарисуй обложку" resolve to a specific bot song instead of always the latest one.

`SunoCoverArtHandler` polls via `SunoClient#poll_cover_art_once` against a **different endpoint** (`/api/v1/suno/cover/record-info`, not `/api/v1/generate/record-info` — separate ID spaces) with a different response shape (`successFlag`, `response.images`, `errorCode`/`errorMessage`). Its tool evidence is deliberately image-only: `action: cover_art`, its own positive DB task ID, and `task_type: suno_cover_art` may authorize image claims, never claims that a song/audio track was delivered. Failures emit `cover_art_failed` agent_event so the agent can comment.

#### Suno WAV export
`convert_to_wav` agent tool, `suno_wav_convert` task type, `SunoWavConvertHandler`. Uses `POST /api/v1/wav/generate` (requires both `taskId` AND `audioId` — the per-clip id from `response.sunoData[].id`, NOT the song's task id) + `GET /api/v1/wav/record-info`. `successFlag` enum: `PENDING` / `SUCCESS` / `CREATE_TASK_FAILED` / `GENERATE_WAV_FAILED` / `CALLBACK_EXCEPTION`.

In earlier engines, source resolution mirrors `cover_art` (explicit `suno_task_id` → reply target's `bg_task_external_id` → most recent done song). An explicit `clip_index` wins. Otherwise select the replied-to take from the delivery receipt or legacy message suffix, defaulting to take 1. Use the saved `delivery_result` audio ID. The handler calls `fetch_audio_ids` only if the ID is missing. Output is sent as Telegram audio (`sendAudio`) named `Performer_-_Title.wav`. The provider result, Telegram receipt, and local row are separate durable phases; only receipt reconciliation completes the task, and a receipt is never resent.

#### Suno vocal/stem separation
`separate_vocals` agent tool (`lib/agent/tools/separate_vocals.rb`), `suno_separate_vocals` task type, `SunoSeparateVocalsHandler`. Uses `POST /api/v1/vocal-removal/generate` + `GET /api/v1/vocal-removal/record-info`. Unlike `cover_audio instrumental=true` (which regenerates music in a new style), separation cuts tracks out of the ORIGINAL recording.

- **Modes** (tool `mode` → Suno `type`): `vocals` → `separate_vocal` (vocals + instrumental, 10 credits, default); `stems` → `split_stem` (up to 12 stems, 50 credits, only on explicit request); `instrument` → `split_stem_advanced` + `stemName` (one named instrument, 20 credits). `stem_name` is a free string validated case-insensitively against `SunoClient::STEM_NAMES` (the ~100-name enum is not shipped in the schema); a miss returns close suggestions and creates no task.
- **Source** — EITHER a Suno clip (`taskId` + `audioId`, selected from the persisted clip, falling back to `fetch_audio_ids` + `clip_index`) OR any audio URL (`audioUrl`, ≤20 MB); never both. Earlier engine resolution order (`SeparateVocalsTool.resolve_source`): explicit `suno_task_id` → explicit `source_message_id` (a user upload row → its file, a bot song row → its clip; no age bound) → reply to a bot song message, unless the message carries its own attachment (checked before `ctx[:audio]` because such a reply also carries the song's audio; clip index parsed from the end of the row body `[песня: T (2/2)]`) → `upload_url` → current-message/reply audio → **on real user turns only** (`tool_ctx[:user_initiated]`), the NEWEST of a lookback upload and the latest bot song row (same forum topic via `tool_ctx[:forum_thread_id]`), both ≤ `AudioAttachment::LOOKBACK_MAX_AGE_MIN` (30) → deferral. The source is resolved BEFORE the shared `suno` rate-limit check (DB-only; getFile happens after), so a rate-limited deferral's intent carries a concrete re-selecting call (`separate_vocals(mode=…, source_message_id=…)` / `suno_task_id=…, clip_index=…`) — cron-driven retries run with no audio/reply context and must not fall back to "the latest song".
- **Poll** — `successFlag` `PENDING`/`SUCCESS`/`CREATE_TASK_FAILED`/`GENERATE_AUDIO_FAILED`/`CALLBACK_EXCEPTION`. Stems come from named `response` fields (`vocalUrl`, `instrumentalUrl`, `backingVocalsUrl`, `drumsUrl`, `bassUrl`, `guitarUrl`, `keyboardUrl`, `percussionUrl`, `stringsUrl`, `synthUrl`, `fxUrl`, `brassUrl`, `woodwindsUrl`), falling back to `response.originData[]` (`audio_url`, `stem_type_group_name`, skipping the `originUrl` source track) — the only place `split_stem_advanced` output may appear (undocumented shape). `CALLBACK_EXCEPTION` with stems present counts as success (it only means Suno couldn't reach our placeholder callback). **Never `:retry`/resubmit** after Suno accepted a job — each call is billed; empty SUCCESS is a failure with detail.
- **Delivery** — after Suno succeeds, the task durably caches all stem URLs and enters `delivering`. It handles at most one ≤10-item media group per TaskRunner cycle, requires every file in that batch to download before sending, and accepts the group only when Telegram returns exactly the expected messages with positive Integer IDs. Each accepted batch's receipts are checkpointed and reconciled to `[стем: Title — Name]` rows before advancing `delivery_batch_index`, so a restart or later-batch failure never resends an accepted group. When all batches are accepted, the receipts move to the shared `persisting_delivery` phase for a final idempotent reconciliation. Full success is done/completed/delivered. Exhausted delivery after earlier groups is failed/failed and `separation_delivery_failed` reports both delivered and missing stems (direct chat notice only when none arrived). Exhausted local reconciliation is failed/delivered with `separation_persistence_failed`; Telegram already has the stems, so never resend them. Captions, sends, notices, and persisted receipt thread IDs remain in the originating forum topic.
- **Failures** — permanent submit rejections (`TaskRunner.permanent_error?`, see "Submit error format") fail immediately with `separation_failed` + detail instead of TaskRunner's raw `Ошибка:` notice; transient ones re-raise up to `MAX_SUBMIT_FAILURES` (3).

#### Combined "song + cover art" requests
All three song-producing tools (`compose_song`, `add_vocals`, `cover_audio`) accept `with_cover_art: true`. Only after the song is Telegram-accepted, reconciled into `messages`, and marked done does `SunoTaskHandler#maybe_chain_cover_art` enqueue a `suno_cover_art` child pointing at the song's `external_id`. Dedup uses `json_extract(params, '$.source_task_id')`; the child inherits `forum_thread_id`. The user paid the `suno` rate-limit bucket when ordering the combined result, so the bounded internal chain is not charged a second slot.

For `compose_song` on a user-initiated Telegram message, migration 028 enforces one task per chat, message ID and effective song parameters after applying defaults and ignoring unused inputs. Repeated calls return the original task’s current status, even after it finishes or the quota fills. A different brief in the same message or a fresh message can start another song. Revision offers reuse their offer key. Existing tasks keep a null key; legacy revision offers still use the stored revision ID.

All six Suno producer tools—`compose_song`, `add_vocals`, `cover_audio`, `cover_art`, `convert_to_wav`, and `separate_vocals`—return `ToolResult.action` with their action name, positive `BackgroundTask.id`, concrete task type, queued phase, and pending delivery. Runner therefore never has to infer the created task from prose. Later `task_status` evidence for the same identity supersedes that launch acknowledgement; `cover_art` remains in the image family while the other five are audio.

`SunoDelivery` is the shared cross-cycle state machine for main-song, cover-art, WAV, and separation. Provider success is cached as `delivery_result` before any download/send, preventing paid regeneration; this transition resets `attempts`, separating the provider-poll budget from the bounded delivery/persistence window. A later cycle performs one send attempt; all multi-item outputs must download completely before sending, and partial downloads are cleaned before a later-cycle retry. Telegram acceptance requires the exact expected count and actual Ruby `Integer > 0` message IDs—numeric strings, zero/negative IDs, truncated groups, and malformed truthy bodies are rejected. Compact `delivery_receipt` data is committed immediately (including forum topic and cover-art photo sizes/file IDs), URL-named fields and URL substrings are removed from the terminal cached result without applying generic error truncation to lyrics, and following cycles reconcile `Message.persist_bot_reply` by `(chat_id, message_id)` without resending. Main-song lyrics then follow a second durable send → receipt → persistence stage and reply to the first audio message; final `done` waits for every required audio/lyrics row. Delivery and persistence failures are bounded at three cross-cycle retries through `mark_retrying!`; while retries remain, phase is retrying and whole-task delivery is pending even if audio/an earlier batch arrived. Handlers never sleep or run an inline resend loop. Pre-acceptance exhaustion is failed/failed. Post-acceptance persistence exhaustion is failed/delivered and emits a no-resend persistence event. Only complete local reconciliation reaches done/completed/delivered. Every send, receipt write, notice, and persisted row uses the snapshotted `forum_thread_id` as an explicit fallback, and every provider/Telegram error or terminal cached payload is sanitized before logs, state, or agent events.

### Image generation — `lib/image_gen/` + `lib/model_provider_client.rb`

**Harness rendering.** The agent supplies the complete renderer prompt. The job snapshots the prompt, selected model and source references. An explicit source list takes precedence over an attached photo. With no list, `edit_source=true` binds the attachment or replied photo. Invalid source counts, unavailable models and missing edits fail without substituting a model or generating from scratch. Opt-in models still require a named request. Prompt composition and edit inference below apply to earlier engines.

**Chat photo references.** When asked to choose images from the conversation, the agent can page through stored photos with `load_messages(photos_only: true)`, inspect candidates with `view_image`, and pass the chosen message IDs in `generate_image(source_message_ids: [...])`. Discovery, preview, and generation resolve images in the current chat and confirmed forum topic, including General. A paid call that selects a photo from a lookup or preview in the same tool batch waits until the model has received those results.

**Searched image references.** When a drawing needs a public image reference, interactive `google_search(media_type: "reference")` downloads up to four validated still images within a turn deadline, subject to a shared 8 MiB byte budget. It returns turn-local IDs to the model. `generate_image(reference_ids: [...])` resolves those IDs inside the runner and snapshots the validated bytes in the image job. When the user explicitly asks to see the source photos as well, only complete, persisted Telegram acknowledgements can supply reference IDs. A later reply to a search result uses its exact Telegram photo in the same chat and topic, including a forum's General topic.

The worker uses those saved bytes or downloads the pinned Telegram photos. Required references must resolve to distinct images and fit the selected provider model after deduplication. Migration 033 supplies a unique per-chat key for each searched-reference output, so a replay reuses the same queued job. Reference jobs never resubmit to the image provider after an accepted attempt. Temporary reference bytes are removed at terminal completion, failure, or cancellation.

For an action that depends on a lookup, the agent supplies `routing.prerequisite` as `web`, `read` or `mixed` and can quote a condition in `routing.lookup_condition`. The runner checks the condition against the original text and verifies evidence before dispatch. The dependency stays attached to that output on retry. Omitted prerequisites default to `none` for independent actions.

For an image edit, the composer receives the visual inputs and the current instruction or explicitly adopted brief. Captions and chat history are excluded from the composition request. A brief that required research reaches the renderer after the runner verifies its supporting passages.

The runner and image handler use the same edit predicate after resolving the image source. When both text and illustrations are requested, the turn keeps the text and reports each confirmed queue receipt. Once a single requested image is queued, the agent removes image generation from the tools for the remainder of the turn. An invalid edit mode leaves an independent text response available.

An original design based on the assistant’s configured identity needs no chat-memory lookup. Reproducing a previously discussed design can require one. For a context-dependent drawing, the agent can supply a visual brief that identifies the subject and describes the design. The composer receives the user request and the agent’s supporting brief separately. Only the validated composition goes to the renderer and caption. If composition fails, a context-dependent brief cannot fall back to the request alone. A verified research brief takes precedence. A precise design without an agent brief keeps the literal directive.

An attached-photo request to set a specific adult age is an edit of that image. A short age-change request without an explicit adult target asks for clarification. V2 queues a validated, locally rate-limited image with its original sources and a due time. Cron retires the legacy image retry intentions to avoid a second paid generation after a manual retry.
Service-adapter layer. The `ImageGenTaskHandler` is provider-agnostic; concrete backends live as `ImageGen::Adapter` subclasses. The active backend is chosen per-request from an agent-selectable **model catalog**, falling back to `Settings.image_gen['provider']` for legacy/no-model tasks.

- **Per-request model selection** — `generate_image` exposes catalog-backed model keys. The original directive determines whether a model was explicitly requested; autonomous selections remain distinguishable. The worker resolves the adapter and provider model ID from `ImageGen::Catalog`; an unavailable explicit model fails instead of switching. Editing with an unsupported explicit model fails; an autonomous choice may switch. The catalog is loaded lazily and supplies the tool schema.

- **Submission uncertainty** — image adapters lack provider idempotency. A durable `submit_in_flight` marker precedes the paid POST and is cleared only with a saved async external ID or cached synchronous result. Ambiguous submit errors and restarts with an unresolved marker end in a typed `submit_outcome_unknown` notice; a new paid attempt requires an explicit user request. Definitive provider 4xx responses are reported as rejections.
- **Multi-image edit + chat-history sourcing** — current/replied photos are captured at enqueue; historical message IDs resolve in the worker within the same chat and confirmed forum topic. At most 24 candidates are accepted before DB lookups and downloads. The worker deduplicates by identity and image bytes, then validates all distinct sources: the shared maximum is 6, Qwen supports 3, and Wan/Flux support 1. An explicit model conflict fails without submitting; an autonomous choice switches to a model that supports every source, or fails if none can. New jobs fail if any requested source is unavailable; legacy jobs may skip missing references if another resolves, but never degrade an edit into text-to-image.

- **Prompt enrichment** — `ImageGenTaskHandler` uses the dedicated multimodal GPT-6.2 Sol composer for new images and edits. `ImageGen::PromptTemplates` keeps precise design briefs faithful, builds expressive scenes around the request, and asks for one concrete visual gag when the user calls for comedy. Exact text edits scope the renderer instruction to the intended replacement and keep the source composition. Requests that also change the background or other parts of the image use the ordinary edit path. Explicit edits require a resolved source before submission. Composer diagnostics distinguish refusals, format and transport failures, and local validation. A structured refusal terminates the attempt. Other composer failures may use a self-contained request, with the resolved subject for reply drawings when available. Submit, poll, and delivery keep their own lifecycle evidence.
- **Generation/acceptance/persistence boundary** — a terminal provider result is first stored in `task.params['delivery_result']` while the task remains pending. Every later handler cycle checks this cache before `external_id`, so a pre-acceptance Telegram failure retries **delivery only** and never submits or polls the paid generation again. Caching the result resets the handler-cycle attempt counter once, separating delivery/persistence retries from provider polling; a generation that succeeds on attempt 59/60 still receives the configured delivery budget. `send_photo` distinguishes `:accepted`, `:retry`, and `:failed` using `TaskDeliveryErrors`: Faraday timeout/connection/SSL failures, Telegram 429/5xx, and malformed/truncated JSON responses are retryable in later TaskRunner cycles (no in-handler `sleep`), while other structured Telegram 4xx responses such as `IMAGE_PROCESS_FAILED` are definitive rejects. Persist sticky `delivery_ambiguous` when an attempt without a receipt may have been accepted. A later 4xx rejection cannot downgrade that uncertainty; only a valid receipt proves delivered, while terminal status after ambiguity stays failed/unknown. Acceptance requires `message_id` to be an actual Ruby `Integer > 0`; numeric strings, zero/negative values, and merely truthy/malformed responses are unconfirmed delivery failures and never create receipts. After confirmed acceptance, a compact `delivery_receipt` (message id, thread id, photo sizes) is persisted before the local `Message` write, and the entire provider `delivery_result` (including signed URL and nested provider payload) is deleted in that same params update. Subsequent cycles reconcile only the safe receipt with `Message.persist_bot_reply` under a bounded `MAX_PERSISTENCE_FAILURES` budget and **never resend or restore the provider result**. An already-persisted row with the task's correlation id (`external_id`, or `image-task:<id>` for synchronous work) also completes the task without a resend. A definitive Telegram rejection with no prior ambiguity sets delivery failed; exhausting ambiguous sends without a receipt sets delivery unknown; `image_persistence_failed` means Telegram accepted the image but local receipt reconciliation was exhausted. Only accepted-and-persisted/reconciled delivery becomes `done`.
- **External exactly-once limit** — this guarantees no resend after a durable receipt, not strict end-to-end exactly-once. If the process dies after Telegram accepts `sendPhoto` but before either the receipt or correlated `Message` row is committed, Telegram provides no idempotency key and the next cycle cannot prove acceptance; a duplicate send remains possible in that narrow crash window.
- **Deterministic image failure notices** — image failures atomically persist the terminal parent state and exactly one parent-keyed notification record. Both `agent_event` and `failure_notice` routes use `ImageFailureNotice.render` with allowlisted stage/reason, parent task ID, and a next step that the bot can actually perform; raw provider diagnostics remain non-authoritative. `submit_outcome_unknown` says the provider may have accepted a paid generation and that manual retry could duplicate work or charges; it invites a retry only with the user's explicit consent. The event route skips context, LLM, and tools for these event kinds; the fallback notice route uses the same text. Both require a strict Telegram `message_id`, persist a compact receipt before `Message.persist_bot_reply`, and retry only local persistence after acceptance. If both notification inserts fail, parent failure rolls back so the work can recover on a later cycle. Events from other features that already notified the user may still carry `user_notified: true`; those are marked done before context/knowledge or LLM/tool work to prevent duplicate replies and side effects.
- **External error and URL hygiene** — provider/Telegram values are untrusted. Adapter resolution, submit failures, poll exceptions/results, delivery/download/tempfile failures, and event-handler failures are sanitized through `Agent::ErrorReporter` before logs, persisted errors, or model-visible summaries. Successful generation logs never print the provider's signed completion URL. The provider result remains temporarily in `delivery_result` only while needed for pre-acceptance delivery; receipt caching deletes it entirely before any persistence reconciliation. Terminal pre-acceptance failures recursively sanitize their cached payload. Missing-URL diagnostics sanitize the entire provider result rather than logging it raw.
- **Recovery notifications are best-effort** — `image_succeeded_after_retries` is emitted only after the image `Message` row and parent task are durably complete. Event creation is rescued and sanitized; failure or rate limiting can drop this secondary informational event but can never roll the terminal parent back to pending/failed or misreport delivery.
- **`ImageGen::Adapter`** (`lib/image_gen/adapter.rb`) — base class. Concrete adapters override `submit(prompt:, input_images:, model:)` (`input_images:` = array of `{data:, media_type:}` edit sources or nil for text-to-image — single-image adapters reject multiple sources; `model:` nil ⇒ adapter's configured default) and `poll_once(external_id)`; `prompt_template(:text_to_image|:edit)` inherits the shared `ImageGen::PromptTemplates`; `name` returns `self.class::NAME`; `synchronous?` defaults `false`.
- **`ImageGen` facade** (`lib/image_gen.rb`) — `ADAPTERS = { 'flux' => FluxAdapter, 'atlas' => AtlasAdapter, 'closerouter' => CloseRouterImgAdapter }.freeze`. Submit-side: `current_adapter` reads `Settings.image_gen['provider']` (used only for legacy/no-model tasks; catalog-keyed tasks call `adapter_for(entry_provider)`). Poll-side: `adapter_for(snapshot)` resolves by the value snapshotted into `task.params['provider']` at submit time, so a config flip mid-flight doesn't reroute polling to a different prediction id space (legacy rows fall back to `current_adapter`).
- **Synchronous adapters** — when `Adapter#synchronous?` returns `true`, `#submit` returns a terminal result Hash (`{url:, completed:true}`) instead of an external_id String. `ImageGenTaskHandler#deliver_sync_result` short-circuits the poll cycle, caches the result, and enters the same delivery state machine as async providers; it does **not** mark the task done before confirmed send + persistence. `#poll_once` raises `NotImplementedError` if reached. Only `CloseRouterImgAdapter` is sync today; Flux + Atlas stay async with the `:pending` / `:poll_error` / `:retry` / `:failed` / `{url:}` poll return contract.
- **`ImageGen::FluxAdapter`** (`lib/image_gen/flux_adapter.rb`) — FLUX 2 via `api.bfl.ai`. Submit POST to `/v1/{model}`, poll GET `/v1/get_result`. Uses `safety_tolerance: 5` and `output_format: 'jpeg'`. Auth header is `x-key`. NOT built on `ModelProviderClient` (different host + auth scheme). Its source-level logging/error paths sanitize model ids, task ids, statuses, response bodies, and transport exceptions through `Agent::ErrorReporter`; provider-returned URLs are never logged raw. Has a one-release back-compat shim that reads top-level `Settings.flux` if `image_gen.providers.flux` is absent — removed once prod settings.yml is migrated.
- **`ImageGen::AtlasAdapter`** (`lib/image_gen/atlas_adapter.rb`) — Atlas Cloud (default t2i: `qwen-image-3.0-pro/text-to-image`, default edit: `qwen-image-3.0-pro/edit`, both configurable; per-request `model:` overrides). Submit POST to `/api/v1/model/generateImage`, poll GET `/api/v1/model/prediction/{id}`. **Request body is FLAT**. **T2I sizing is per-model**: Wan/nano-banana send `{width, height}` integers; Seedream and Qwen Image 3.0 send `{size: 'WIDTH*HEIGHT'}`; GPT Image 2.5 Sunburst sends `{size: 'WIDTHxHEIGHT'}`. The **edit image field is per-model** (getting it wrong makes the model silently ignore the source and regenerate): the **Wan 2.7 and 2.7 Pro endpoints, nano-banana, Seedream and GPT Image families read plural `images: ['data:…', …]`**; **Qwen Image 3.0 reads `reference_image_urls: ['data:…', …]`** and accepts at most three references (the adapter rejects extras). All accept base64 data URIs without an upload step. Atlas's published `input.{...}` example shape silently fails — submit returns 200+id but poll instantly returns masked "Field required" — so we use the flat shape, confirmed via live probe (nano-banana `images` shape confirmed 2026-06-24; Qwen and GPT Image fields/limits verified against Atlas docs 2026-09-22). Status mapping: **non-200 poll → `:poll_error`** (incl. the swallowed `[nil,nil]` SSL/timeout — Atlas's status endpoint 500s persistently for some FAILED predictions, so a non-200 is NOT "processing"), `processing|queued` → `:pending`, `completed|succeeded` → `{url:}`, `failed` → `:failed`, unknown HTTP-200 status → log once + `:pending`. `ImageGenTaskHandler#poll_and_deliver` fails the task (+ notifies) after `MAX_POLL_ERRORS` (5 ≈ 75s) **consecutive** `:poll_error`s (`task.params['poll_errors']`, reset on any healthy poll) instead of spinning to the 60-attempt (~15min) timeout with a misleading "таймаут". Response wraps under `data.{...}`; adapter accepts both wrapped and unwrapped defensively. Submit-response id resolution accepts both `data.id` (canonical) and top-level `id`. Atlas's own warnings and raised response diagnostics sanitize task ids, statuses, errors, and response bodies at source; signed output URLs are never printed raw.
- **`ImageGen::CloseRouterImgAdapter`** (`lib/image_gen/closerouter_adapter.rb`) — CloseRouter Nano Banana Pro (Google) via `api.closerouter.dev`. Default models: `google/nano-banana-pro` (T2I) and `google/nano-banana-pro-edit` (image edit) — two separate model ids, NOT a flag on the base model. **Synchronous**: single `POST /v1/images/generations` returns `{data: [{url: 'https://cdn/...png', ...}]}` directly; adapter extracts `data[0].url` and returns `{url:, completed:true}`. Edit body uses plural `images: ['data:image/<type>;base64,<b64>', …]` (array; Nano Banana Pro combines multiple input images, so all resolved sources are mapped in). `synchronous? = true` so `ImageGenTaskHandler` skips the poll cycle.
- **`ModelProviderClient`** (`lib/model_provider_client.rb`) — generic Bearer+JSON HTTP wrapper (formerly `AtlasClient`; renamed because it's no longer Atlas-specific). Constructor takes a config dict (`api_url`, `api_key`) + `tag:` for greppable logs (`'AtlasImg'`, `'CloseRouterImg'`, future `'CloseRouterVideo'`). Asymmetry: `post` raises on non-2xx (the image handler records a rejection or unknown outcome); `get` returns `[code, body]` and swallows `OpenSSL::SSL::SSLError`/`Net::OpenTimeout`/`Errno::ECONNRESET` as `[nil, nil]` (which the adapter maps to `:poll_error`, absorbed by the handler's consecutive-error tolerance). `post` does NOT swallow SSL errors — preserves FluxAdapter's existing behavior; submit transport failures remain ambiguous and cannot be retried without provider idempotency. The client sanitizes tags, paths, codes, transport errors, and redacted/truncated non-2xx bodies at source via `Agent::ErrorReporter`, including URL removal after base64 redaction.

GPT Image 2.6 Sunburst and MiniMax H3 Image are opt-in Atlas entries. GPT Image 2.6 uses `size: WIDTHxHEIGHT` for generation and `images` for edit inputs. H3 uses `size: WIDTH*HEIGHT` and `reference_images` for edits. This catalog keeps Qwen Image 3 Pro as its default and resolves the unversioned Sunburst name to 2.5. [GPT Image 2.6 edit](https://www.atlascloud.ai/models/openai/gpt-image-2.6-sunburst/edit) · [MiniMax H3 edit](https://www.atlascloud.ai/models/minimax/h3-image/edit)

The shared image prompt composer distinguishes a local edit from a redraw. Local edits preserve the rest of the source. A redraw uses the source as a reference and asks for a visibly different composition unless the user constrained the framing. Switching the renderer does not lock the camera angle. For an authorized edit of a generated reply, the composer can use the user brief linked to its confirmed delivery in the same chat and topic. It carries the earlier visual requirements forward only when the current request continues that brief. The current instruction controls paid authorization, model selection, and any changes.

### Video generation — `lib/video_gen.rb` and `lib/task_handlers/video_gen_handler.rb`

`generate_video` defaults to Wan 3.0 and uses Seedance 2.5 Flash for explicit requests. New jobs store the selected model and older jobs without that field use Seedance. Text describes a new scene, image animates a selected still as the first frame, and reference uses up to three stills and one clip as visual guidance for a new scene. The runner can return mode and reference formatting errors for correction. The tool resolves selected Telegram message IDs from the current or replied-to attachments or from stored photos and clips in the same chat and topic. Media file IDs stay outside model context. Migration 034 stores clip metadata and supplies a per-chat request key that allows a replay to reuse the existing job.

The worker submits one five-second 720p MP4. It downloads Telegram sources internally and polls the Atlas prediction after submission. Wan receives uploaded stills and clips as temporary URLs, with typed references in reference mode. Seedance receives stills as Base64 and uploaded clips as URLs. Input clips can be up to 20 MB. It checkpoints an in-flight submit before the paid call and saves the delivery receipt before writing chat history. Telegram receives the generated MP4 through `sendVideo`. The bot can use that delivered video as a reference later. Deployments opt in with `video_gen.enabled: true` and use `image_gen.providers.atlas` credentials. [Atlas video API](https://www.atlascloud.ai/models/alibaba/wan-3.0/reference-to-video) · [Atlas uploads](https://www.atlascloud.ai/docs/en/upload-files)

For several requested videos, the agent proposes one call per variant in the same tool batch. The agent identifies each output by a unique span in the request or the explicitly adopted earlier brief. The queue key uses that span and the Telegram request ID, so a replay of one variant returns its own receipt. A legacy single-video request retains its message-only key. The chat limit applies to each new job. If the agent cannot produce a valid final reply, the bot reports receipts from this turn and the number of requested clips left unstarted.

### TtsService — `lib/tts_service.rb`
Facade over Polly. `TtsService.speak(text, voice:, speed:, minus:, track_id:)` generates OGG and returns the public URL.

### Polly — `lib/polly.rb`
AWS Polly TTS synthesis (region: `eu-west-1`). Voices: `Maxim` (Russian), `Hans` (German). Post-processes MP3 with FFmpeg to OGG Opus at 32 kbps. Supports karaoke mode: mixes speech over an MP3 backing track from `lib/samples/`.

### Gogolmogol — `lib/gogolmogol.rb`
Google Custom Search API. Constructor takes `media_type:` (`'text'`/`'photo'`/`'gif'`), selected explicitly by the caller. `search_results(limit:)` returns `{title:, link:, snippet:}` hashes. `download_results(limit:)` downloads result links to Tempfiles and returns `{tmp:, mime:, link:}`. The caller owns cleanup. The fallback uses `WebSearch::PublicFetch.image` with a 10-second deadline per link. It checks public addresses at each hop, limits redirects to two and accepts only supported image signatures up to 8 MiB. The HTTP client sets `safe=off`, and the configured CSE engine applies its own rules. Each failed API attempt logs media type, attempt number, HTTP status, latency, and an allowlisted Google error reason or exception class. The client tries the next key on failure. A successful empty response stays empty, and exhausting the pool raises a sanitized search error into the agent loop.

For `photo`/`gif`, the agent tool performs Telegram delivery and returns a machine-readable text envelope: `[media_delivery status=sent|partial|failed|sent_untracked kind=... sent_count=N accepted_count=N persisted_count=P rejected_count=R ambiguous_count=A requested_count=M]`. `accepted_count`/legacy `sent_count` count only responses whose Telegram `message_id` is an actual Ruby `Integer > 0`; `persisted_count` counts local bot rows, `rejected_count` counts explicit Telegram rejection, and `ambiguous_count` counts requests whose delivery cannot safely be inferred. Numeric strings, zero/negative values, and truthy/malformed elements remain unconfirmed. A `sendMediaGroup` acknowledgement is accepted only when it has exactly the requested number of distinct positive Integer message ids. Short, sparse, malformed, or duplicate group replies are wholly ambiguous: no subset is persisted, no source URLs are exposed as retryable, and the agent is told not to resend because the whole atomic group may already be visible. Timeout, EOF, connection reset, and unknown transport/HTTP exceptions after either `sendMediaGroup` or an individual `sendAnimation` use the same no-resend classification because Telegram may have accepted the request before the client lost confirmation. Only explicit Telegram rejection such as `IMAGE_PROCESS_FAILED`/`Bad Request` or another definite non-transient 4xx may expose that item's fallback URL. GIF batches preserve confirmed/persisted, rejected, and ambiguous counts independently; any ambiguity makes the overall status `sent_untracked`, while `partial` means confirmed accepts plus definite rejects only. Persistence checks for an existing `(chat_id, message_id)` row and retries the DB write once, never resending accepted media. The originating `forum_thread_id` is passed both to Telegram and as an explicit persistence fallback when a response omits its thread id. Confirmed-but-unpersisted media also use `sent_untracked`. All exception details exposed in the envelope or logs are sanitized through `Agent::ErrorReporter`.

The runner strips lookup boilerplate when binding photo queries to the requested subjects. The agent can correct a rejected query using the original subjects in the tool result. After definite Telegram rejection, the tool records HTTP(S) fallback URLs with the runner, which includes them in the final reply even if the model omits them.

### Background web search

History reads order messages by timestamp and database row ID so a page boundary can fall between messages saved at the same instant. The runner passes complete history results of up to 16,000 characters to the model. For larger windows it reports that the messages were unread and requests a smaller page.

In groups, a leading @username addressing someone else takes precedence over an implicit reply to the bot. For song creation the routing checks use the brief before a marked lyrics section, while the composer receives the full input. A failed standalone composition returns the tool’s own explanation. Once Suno confirms a job ID for a standalone composition command with optional style metadata and supplied lyrics, the runner returns the queue receipt immediately. Compound requests continue through the tool loop. Explicit requests to answer without web search exclude both web tools for that turn. Informal recaps such as “последних 200+ сообщений” use the archive window and show the actual number checked.

With `chat_gpt.parallel_reads` enabled, a user turn can run independent current-weather, public-page, and text web searches together. The model must supply distinct call IDs and distinct registered operation keys in one batch. Single calls, duplicate targets, mixed batches with other tools, and synthetic events use the existing serial path. The runner validates arguments before starting the workers. Workers receive frozen arguments and a private page-evidence collector. The runner applies results in proposal order, including a result for each failed or invalid call, and continues the same conversation. Telegram delivery stays with the original turn.

`Agent::ParallelReads` admits two reads per turn and four across the process, with a 12-second shared execution window. Stop and timeout discard late results. A slow read retains its worker slot until its bounded transport returns. No interactive branch creates a task row. Disable the setting to return to serial execution.

A batch can also include one paid `hindsight_recall` for the enrolled chat. The agent supplies `routing.public_query` for a mixed memory and web lookup. The runner requires a literal excerpt of the request and substitutes it for the outbound search query. The read-only memory worker exposes `recall.sock` inside the existing shared exchange directory, checks enrollment and expiry, and runs its ordinary grounded lookup. The bot checks source fingerprints against live SQLite facts on receipt and before releasing the answer. Recall batches have a 60-second deadline. Mixed reads return through the original agent turn, including partial failures and repeated Recall proposals. Standalone queued Recall and Reflect remain available. Roll out the worker before the bot to enable the socket.

Independent actions can proceed while a separate research question awaits evidence. Native rule actions bind an explicit rule ID or a same-topic bot reply to the chat's current rule before execution. The rule handler enforces ownership and admin rights. Rule IDs increase monotonically within each chat.

`Agent::ReadDependencies` keeps bounded, turn-local passages from completed reads. A single semantic check compares the actual action arguments with the scoped request and relevant passages. A mixed prerequisite requires citations from public sources and internal reads. The runner validates citation indexes or literal excerpts against the sources it returned. For web claims, search results discover candidate pages and only opened pages can supply evidence. Unmet prerequisites give the agent the missing detail to address. The runner preserves independent answers and receipts.

Image jobs send the verified brief verbatim. Suno receives the saved passages during composition and verifies the finished title, lyrics and other submission fields. Retries reuse that exact payload. If the provider might have accepted a song submission without returning a job ID, the worker reports the uncertain result and avoids an automatic resubmission. Before starting a paid job that cites Hindsight, the worker checks the cited fact IDs and digests against live SQLite facts for the same chat. A deleted or changed cited fact prevents submission.

The read-only `calculate` tool uses decimal arithmetic after the agent aligns units, currency and period. A text search can request the Brave News index for individual articles and a page-age filter. An empty news index or a plan that lacks the endpoint falls back to web search within the same request deadline.

The agent reads public pages and searches within its current tool loop. For a question about a supplied link, it can open that URL with `fetch_page`. URLs must come from the request, its same-topic reply target, or actual search results from this turn. `WebSearch::PublicFetch` validates public addresses at each redirect, pins the connection address, and bounds response size and elapsed time. The tool returns the URL and readable page text to the agent. A direct draft about a linked page is withheld until the runner checks the source. Search snippets discover candidate URLs. Legacy requires a fetched page for time-sensitive price checks.

**Progressive page reads.** The same `fetch_page(url)` negotiates Markdown, HTML and plain text in one request. `lib/web_search/page.rb` removes Markdown frontmatter without loading YAML. For HTML it compares visible text with [Schema.org post data](https://schema.org/SocialMediaPosting) in JSON-LD, including `mainEntity` and `@graph`. Empty application roots, explicit progress indicators and metadata previews cannot establish successful retrieval. A substantive main section takes precedence over unrelated application state.

When only links or an empty shell remain, `lib/web_search/embedded_content.rb` reads selected document fields from [Next.js Pages Router data](https://nextjs.org/docs/messages/large-page-data), Nuxt data tables, an Apollo root article or post, and explicit JSON article records. It can read literal JSON assignments including lists of tagged, authored entries. It never evaluates code, expands arbitrary reference graphs, follows application URLs or returns the state object. Unsupported payloads and data loaded only after interaction may remain unreadable. Interactive results are bounded to 15,000 characters for non-X reads.

**Optional external rendering.** The interactive tool alone passes `web_search.cloudflare` to PublicFetch. Disabled by default. To enable it, copy the commented settings from `config/settings.template.yml` to the gitignored `config/settings.yml` and set `enabled`, a 32-digit hexadecimal `account_id`, a Browser Run `api_token` and exact lowercase `allowed_hosts`. Restart after changing settings. This is independent of the Brave Search key. Only list public hosts where disclosing the full URL path to Cloudflare is acceptable. Paths themselves can contain secrets. Requests can incur provider charges.

After an HTTP 200 HTML response containing only an empty document, shell or preview, PublicFetch can send one [Cloudflare Browser Run Markdown request](https://developers.cloudflare.com/browser-run/quick-actions/markdown-endpoint/) with `networkidle2` under the original six-second deadline. Only direct HTTPS URLs without queries, fragments or redirects qualify. Blocked DNS, HTTP errors, oversized responses, images, X lookups and background research never trigger this fallback. The bot pins the Cloudflare API connection and never follows API redirects. Cloudflare controls browser navigation and subrequests. A reported origin error, redirect, changed final URL, empty body, timeout or provider failure leaves the local result intact.

For recognized X and Twitter status URLs, including redirect targets, PublicFetch sends only the numeric post ID to [FxTwitter](https://github.com/FxEmbed/FxEmbed/blob/main/docs/specs/fxtwitter-openapi.json) over HTTPS. It checks the returned ID and type, reads post text or article blocks and caps text at 32,000 characters. All reads share the original six-second deadline and a 1 MiB response limit per request. Equivalent status URLs and fragment variants resolve to the original authorized source for tracking and citations. Arbitrary mirrors are outside this authorization.

The tool returns JSON with the original URL, status, reader, optional reason and page text. A denied read makes no request. An unavailable read provides no text. Preview-only and provider-truncated results are partial and excluded from evidence. A local size limit reports a partial excerpt. Serial and parallel transports preserve complete JSON, including long posts. An empty search provides no evidence about indexing.

**Fetcher selection.** [Mozilla Readability](https://github.com/mozilla/readability) (JavaScript), [Ruby Readability](https://github.com/cantino/ruby-readability) and [Trafilatura](https://github.com/adbar/trafilatura) (Python) extract content already present in documents. For the reported X link, [Jina Reader](https://github.com/jina-ai/reader) returned a login page and the embed returned a preview. FxTwitter returned all 2,660 characters. We kept retrieval in the existing pinned HTTP client and parsed documents locally with Nokogiri. This avoids passing arbitrary chat links to an external renderer.

With `web_search.enabled` and a configured key, `google_search` uses Brave for text and photos. Text results contain titles, excerpts and links. The agent can open a result or refine the search, then deliver its answer through the original reply. With Brave enabled, GIF discovery uses Google and downloads use the same validated public fetcher under one deadline. Identical media searches reuse their delivery outcome within the turn, including ambiguous Telegram acknowledgements. Media delivery returns its Telegram acknowledgement to the calling tool. Already queued web searches from earlier releases retain their worker and delivery handler.

Short proof requests use a public claim from the same-topic reply. Local nickname lookups and private conversation evidence stay within the chat. For an explicitly requested public nickname lookup, the runner restricts the outbound search to the supplied nickname. It asks for a public name or link before looking for a photo of a chat member.

### ServiceHttp — `lib/service_http.rb`
Radio listener counts, horoscopes and weather use Faraday GET requests. Open and read timeouts default to 10 seconds each. Weather uses 3 and 5 seconds respectively and defaults to HTTPS. Follow up to ten same-origin redirects or upgrades to HTTPS on the same host. An unsuccessful status raises a status-only error. Search result URLs use `WebSearch::PublicFetch`.

### Horoscope — `lib/horoscope.rb`
The agent tool and voice command use `predict!`. It picks one of today's nonempty Newsler forecasts by username hash and day, then prefixes the name locally. An unavailable or empty page returns a short fallback. `get_sexy(sign)` looks up a Russian sign on the separate erotic page. Both requests use HTTPS with 3-second open and 5-second read timeouts. Neither sends the name or sign to Newsler.

### Chat verification and provider failures

For a local quotation, the runner labels the containing Telegram message and its sender, including when that sender quoted someone else. When a user asks for an explanation alongside a quotation, the runner returns the sourced passage and the explanation in separate paragraphs. It excludes forwarded messages and the current request. For public quotations the legacy runner returns the retrieved passage and link, omitting any speaker claim added by the model. Casual mentions of dates and discussion of a quote do not by themselves require a search. The web worker returns supported passages and links directly, or search links when no passage answers the question. In the legacy runner each clause requiring factual verification needs a linked result that contains its subject and the requested kind of information. The search query must match the subject, and it can omit terms for the kind of information if a source supplies them. The runner can request one reformulation for an unsupported clause while room remains in the two-query budget. For mixed media-search and factual requests, photo delivery establishes the media outcome and the factual clause requires its own text evidence. HTTP 402 from an agent model returns a deterministic balance message and skips the recursive model-based error event. A confirmed tool acknowledgement still takes precedence if the balance error arrives after an action.

`ListenSupervisor` resumes polling on the current client after transient Telegram, TLS, or SOCKS failures, preserving its offset and skipping repeated startup work. Telegram 429 responses use the supplied `retry_after` when available. Exceptions from update dispatch still propagate to the outer supervisor.

Generated photos and fallback documents carry only 🎨 or 🏆 for awards. The persisted message uses the same marker. Task data retains the prompt for rendering and diagnostics. After a definitive Telegram photo-processing rejection, the image worker can deliver the original downloaded bytes once as an image document. It keeps the same chat, topic, and caption. A durable fallback marker prevents replay after restart without a receipt, and the document's file ID supports replies and image reuse.

### Weather — `lib/weather.rb`
OpenWeatherMap JSON API. Returns temperature, wind speed, cloud cover for a given city.

### ReplyMaster — `lib/reply_master.rb`
Loads `config/replies/*.yml`. Each entry has a regex trigger and a list of response templates. Randomly selects responses. Also pulls user-saved `phrases` from the DB for personalized insult replies. The committed `replies.trigger_replies_enabled: false` kill switch currently disables both unsolicited paths (YAML regex matches and the 1% random saved-phrase fallback); `FallbackReply` remains the registry's structural catch-all and returns `CommandResult.none`. Explicit `бот ты/вы …` phrase collection, `бот топ`, and the agent's `get_random_phrase` tool are unaffected. Set the flag to `true` and restart to restore the legacy behavior.

### Dice — `lib/dice.rb`
Rolls 2 dice for user and 2 for bot, determines winner, returns templated response from `config/lib/dice.yml`.

### Admin menu — `lib/admin_menu/` + `lib/bot_dispatcher.rb`
Inline-keyboard menu in the super-admin's private chat for runtime bot administration (no SSH or YAML edits required for routine config). Triggered by `/admin` or `бот меню`; gated on `Settings.auth['super_admin_uids']`.
- **Incoming Telegram rich messages** — `lib/telegram_rich_input.rb` converts visible rich text and nested lists to plain text in `BotDispatcher` before routing and persistence, including reply targets. Keep native text and captions authoritative. Preserve quote and code delimiters so examples do not trigger commands.
- **`BotDispatcher`** (`lib/bot_dispatcher.rb`) — entry from `bot.listen`. Note: `bot.listen` (gem 2.7.0) yields `update.current_message` directly (the inner `Message` / `CallbackQuery` / `EditedMessage` / etc.), NOT the wrapper `Update`. `BotDispatcher.dispatch` does `case update when Message ... when CallbackQuery ... else log` — anything else is silently logged as ignored; add new `when` branches there to handle additional update types. Dispatches `Message` → `MessageResponder`, `CallbackQuery` → `AdminMenu::CallbackHandler` (via `handle_callback`, which rescues and logs — the handler has no top-level rescue, and an escaping error used to bounce the whole listen loop through the crash-retry). Owns the chat-allowlist check including the implicit-auth bypass for super-admins in private chat.
- **`AdminMenu::Session`** (`lib/admin_menu/session.rb`) — Mutex-guarded in-memory state per super-admin uid. Lost on restart (acceptable — sessions are short). `awaiting_input?` has a built-in 5-min TTL; stale sessions auto-clear on access.
- **`AdminMenu::Views`** (`lib/admin_menu/views.rb`) — view builders. Each method returns `{ text:, reply_markup: }`. Plain text + emoji only — no `parse_mode` (chat titles can contain Markdown-active characters that would break renders).
- **`AdminMenu::Router`** (`lib/admin_menu/router.rb`) — parses `adm:<view>[:<param>...]` callback_data into `Action` structs (`render` / `mutate` / `await_input` / `close` / `unknown`).
- **`AdminMenu::CallbackHandler`** (`lib/admin_menu/callback_handler.rb`) — invoked from `BotDispatcher`. Permission-checks against `super_admin_uids`, performs DB mutations, calls `editMessageText` to update the menu in place, dismisses the loading spinner via `answerCallbackQuery`. Includes guards: refuse to deauthorize a super-admin's own private chat; refuse to demote a super-admin's `users.role`; show a confirmation sub-view before deauthorizing the LAST authorized chat.
- **`AdminMenu::TextInputHandler`** (`lib/admin_menu/text_input_handler.rb`) — invoked from `MessageResponder#maybe_handle_admin_input` when the super-admin types free text and `Session.awaiting_input?` is true. Validates input (rate-limit edits: `max,window_minutes` both positive integers), calls `Chat#update_rate_limits!`, redraws the menu. Bypasses on `/cancel`, any `/`-prefix command, or `бот`/`жпт`/`балаболь`-prefix agent triggers.
- **`Commands::AdminMenuOpen`** (`lib/commands/admin_menu_open.rb`) — registered first in `Commands::REGISTRY`. `match?` returns true ONLY for super-admin in private chat with text `/admin` or `бот меню` — preserves existing behavior in all other contexts (e.g. `бот меню` in groups still routes to `GptChat` / Agent).

**Engine selection.** The chat card shows the current [agent engine](#interactive-engine-v2). The callback `adm:chat_engine:<chat_id>:<legacy|v2>` updates the existing chat only. Authorization and rate limits stay unchanged.

**Open-profile / open-chat links.** `chat_detail` and `user_detail` include a Telegram deep-link **url button** (`Views.link_btn`) so a super-admin can jump straight to the profile or chat. Users and **private** chats link via `tg://user?id=<uid>` (a private chat's `chat_id` is the user's uid — no API call, always present). Groups/channels have no id-based deep link, so `chat_open_button` best-effort-fetches a public `https://t.me/<username>` (or the primary `invite_link`) via `getChat` — **authorized rows only** (same single-threaded-loop rationale as the title self-heal below), and shows no button when nothing is linkable (typical for private groups). `@chat_link_cache` caching is **selective** (mirrors `refresh_titles!`'s definitive-vs-transient split): stable `@username` results and genuine misses are cached; a revocable `invite_link` is returned live and never cached (so a rotated invite self-heals); a permanent `chat not found` is cached but transient errors (429/network/proxy) are retried on the next open. `chat_detail` gained an `api:` param, threaded from both `CallbackHandler.render` and `post_mutation_view` so the link survives a toggle redraw.

**Access-request profile inspection.** Each super-admin notification created by `AccessRequest.notify_admins` has a non-mutating `👤 Открыть профиль` URL button (`tg://user?id=<uid>`) above the accept/decline callback row. The admin can inspect the requester without changing authorization; only the separate ✅/❌ buttons resolve the request.

**Chat labels & title self-heal.** Legacy config-seeded rows carry the literal title `"unknown"` — `Views.unknown_title?` treats it like an empty title and every render falls back to the chat_id, so buttons are always identifiable. The Чаты list orders `authorized DESC, last_seen_at DESC` (live chats on page 1, dead legacy rows sink to the tail) and, on each page render, backfills unknown titles via `getChat` (`Views.refresh_titles!` — **authorized rows only**, because these calls run synchronously inside `bot.listen`'s single-threaded loop). Failures never retry on every render (verified on prod: each `getChat` 400 on a dead-but-still-authorized row cost ~1s of whole-bot stall, repeating per page view): a definitive `Bad Request: chat not found` persists a `💀 <chat_id>` title — a visible dead-row marker that's never re-fetched and gets overwritten by `touch_seen` if the chat ever comes back with a derivable name (groups always have one); any other error goes into an in-process negative cache (retried only after a restart). `Chat.sync_from_config!` ignores `name: unknown` config entries (`Chat.unknown_title?`) so a restart can't re-clobber a backfilled real title. `Chat.label_from_telegram` (models/chat.rb) is the shared label rule — group `title`, else private-chat `first_name last_name`, else `@username` — used both by the backfill and by `BotDispatcher` when calling `Chat.touch_seen` (Telegram private chats have no `.title`, so without this their rows would stay nameless forever).

**`/start` access requests — `lib/access_request.rb`.** Unauthorized chats are still silently dropped, with one exception: `/start` (optionally `/start@botname`) in an unauthorized **private** chat files an access request. Flow: `BotDispatcher`'s unauthorized branch → `AccessRequest.maybe_handle` → creates the `chats` row (`authorized: false`, titled via `label_from_telegram`), replies «заявка отправлена», and DMs every super-admin a notification with inline `✅ Принять / ❌ Отклонить` buttons (`adm:req_accept:<id>` / `adm:req_decline:<id>`, routed through the standard admin-menu callback machinery). Accept → `authorized: true` + «Доступ открыт ✅» to the requester; decline → row stays unauthorized + «В доступе отказано ❌». The notification message is edited in place to show the verdict (`Views.request_resolved`). Anti-spam: an existing row (pending or declined) → "заявка уже на рассмотрении" reply with NO admin re-notification; group chats never trigger requests (group authorization stays a deliberate menu act).

**Unauthorized-group recording — `BotDispatcher#handle_message`.** Group authorization is a deliberate menu act, but the menu can only act on chats that already have a `chats` row — and until this fix a group the bot was added to never got one (`touch_seen` ran only *after* the auth check passed, and groups never file `/start` requests), so a fresh group was invisible in `/admin` and could only be authorized by config-seed + restart. The unauthorized branch now records **non-private** chats via `Chat.touch_seen` (right after `AccessRequest.maybe_handle`, so the `/start` anti-spam `already_filed` check still sees pre-existing state): the row lands `authorized: false` and surfaces in the Чаты list as `✗ <title>`, ready for the Авторизовать toggle — **no admin notification** (recording ≠ access request). Private chats are skipped here (their row is owned by the `/start` flow; recording every unauthorized DM would be a table-growth vector). `touch_seen` sets `authorized: false` only on brand-new rows, so recording can never flip an already-authorized chat.

---

## External Services

| Service | Protocol | Auth |
|---------|----------|------|
| Telegram Bot API | HTTPS long-polling | Bot token |
| Liquidsoap Radio Server | Raw TCP socket | None (localhost) |
| Anthropic / OpenAI-compatible API | HTTPS/HTTParty | x-api-key / Bearer token |
| OpenAI Embeddings API | HTTPS/HTTParty | Bearer token |
| AWS Polly | AWS SDK | Access key + secret |
| Google Custom Search | REST | API key + CX key |
| OpenWeatherMap | REST | API key |
| www.newsler.ru | HTTPS daily and erotic horoscopes | None |
| lenta.ru | RSS | None |
| Suno AI (sunoapi.org) | REST/HTTParty | Bearer token |
| FLUX 2 (api.bfl.ai) | REST/HTTParty | x-key header |
| Atlas Cloud (api.atlascloud.ai) | REST via ModelProviderClient | Bearer token |
| CloseRouter (api.closerouter.dev) | REST via ModelProviderClient (image gen) + GptMaster openai-compat (LLMs) | Bearer token |

---

## Command Reference

### Radio commands (prefix `!`)
| Command | Description |
|---------|-------------|
| `!заказ / !request [track]` | Request a track (rate-limited for `new` users) |
| `!поиск / !search [query]` | Search track database |
| `!трек / !track` | Current playing track |
| `!queue / !очередь` | Request queue |
| `!слушатели / !listeners` | Listener count |
| `!убрать ID` | Remove from queue (admin only) |
| `!remaining / !осталось` | Time remaining on current track |
| `!история / !history` | Recently played |
| `!топ ID` | Move track to top of queue |
| `!мета / !meta` | Track metadata |
| `!статистика [день/неделя/месяц]` | Play statistics graph |
| `!новости / !news` | News from Lenta RSS |
| `!кости / !bones` | Dice game |
| `!погода city[,country]` | Weather |

### Task Queue
| Command | Description |
|---------|-------------|
| `бот задачи` | Show last 10 background tasks for the current chat |
| `бот отмени задачу #N` | Cancel the caller's queued image task before it starts |

### AI / Text
| Command | Description |
|---------|-------------|
| `бот <text>` | GPT response (default model, with chat context + knowledge) |
| `жпт <text>` / `балаболь <text>` | GPT response (alternative triggers) |
| `бот почему/как/зачем... <text>` | GPT question matcher |
| `бот запомни <content>` | Add fact to knowledge base (admin only) |
| `бот знания` | List all knowledge base entries with IDs |
| `бот забудь <id>` | Soft-delete a knowledge base entry (admin only) — recoverable |
| `бот верни <id>` | Restore a soft-deleted fact (admin only). Refuses on a merged source unless followed by `точно` |
| `бот ревизия знаний` | Queue the LLM dedup sweep for this chat (admin only). `бот сожми знания` is a synonym |

### Voice TTS
| Command | Description |
|---------|-------------|
| `ублюдки / бот скажи [ганс] [минус] [track#] [text]` | Text-to-speech (Maxim or Hans voice, optional karaoke) |
| `бобёр [минус] [track#]` | Random phrase as TTS |

### Translation (inline by agent)
No dedicated command, no tool. Users say `бот переведи на немецкий: …` or use slang aliases (`пиздани` → ukrainian, `бульбани` → belarusian, `шпрехни` → german, `пшекни` → polish, `блгрни` → bulgarian, `татарни` → tatar, `казахни` → kazakh, `грекни` → greek, `сербни` → serbian) and the selected engine translates inline in a single LLM turn — the `agent_prompt` in `config/settings.common.yml` enumerates the slang aliases and instructs the agent to return only the raw translation without persona wrapping. DeepSeek V4.1 Flash speaks all those languages natively, so routing through a tool would just add round-trips for zero benefit.

### Info / Entertainment
| Command | Description |
|---------|-------------|
| `бот топ` | User phrase leaderboard |
| `бот чо нового / новости` | Latest news (RSS) |
| `бот правила` | Rules-war constitution lister («📜 УСТАВ ЧАТА») — deterministic, no LLM |
| `бот цитата` | Quote of the day — random top-reacted human message of the last 30 days |
| `бот итоги` | Chat Wrapped on demand (read-only — never triggers «Революция») |
| `!помощь / !help` | Command list |

Setting/repealing/challenging rules and handing out awards go through the
agent (`set_rule` / `repeal_rule` / `challenge_rule` / `court_rule` /
`make_award` tools) — e.g. «бот поставь правило …», «бот оспорь r-003»,
«бот награди Катю за …».

Horoscopes, Google search, image search, gif search — no direct command.
The agent (via `бот <anything>` → `GptChat`) handles them through its
`horoscope`, `google_search`, and `generate_image` tools and can compose
multiple tools in a single turn (e.g. "бот найди новости и нарисуй" →
`google_search` then `generate_image`).

---

## Development Guide

How-to recipes for common changes. Area-specific trap knowledge lives in `.claude/rules/*.md` (auto-loaded by Claude Code when working with matching files).

### How to add a new command

1. **Create the command class** in `lib/commands/my_command.rb`:
   ```ruby
   module Commands
     class MyCommand < Base
       PATTERN = /^бот мояфича (.+)/i

       def match?
         cmd =~ PATTERN
       end

       def execute
         text = cmd.match(PATTERN)[1]
         CommandResult.text("result: #{text}")
       end
     end
   end
   ```

2. **Require it** in `lib/message_responder.rb`:
   ```ruby
   require './lib/commands/my_command'
   ```

3. **Add it to the registry** in `lib/commands/registry.rb` at the correct position (order = priority):
   ```ruby
   REGISTRY = [
     ...,
     MyCommand,
     FallbackReply,   # always last
   ].freeze
   ```

4. **Add config** to `config/settings.yml` if the feature needs API keys or parameters.

5. **Update `lib/commands/help.rb`** so users can discover the command.

6. **Update docs** — this file's command reference; the matching `.claude/rules/*.md` if the change touches a documented invariant; CLAUDE.md tables if entry points changed.

### Key code patterns

**Building a reply:**
```ruby
CommandResult.text("message")
CommandResult.sticker(STICKER_ID)
CommandResult.image("https://...")
CommandResult.voice(file_or_url)
CommandResult.audio(url, title: "...", performer: "...")  # :audio (MP3 with metadata)
CommandResult.none   # handled silently, no reply sent
```

**Accessing context inside a command** (all ctx fields are delegated in `Commands::Base`):
```ruby
cmd        # downcased message text (String or nil)
user       # User ActiveRecord instance
chat_id    # Telegram chat ID
radio      # Radio instance (lazy TCP)
message    # raw Telegram::Bot::Types::Message
bot        # Telegram bot client
reply_master  # ReplyMaster instance
```

**Chat commands route through the selected agent.** `GptChat` uses the default runner or [V2](#interactive-engine-v2) according to chat enrollment. Triggers include `бот …`, `жпт …`, `балаболь …`, a Telegram reply to a bot message or non-slash text in **private chats** (`GptChat#private_no_prefix?`). Phrase collection (`maybe_save_phrase`) only fires on explicitly addressed messages.

**Calling GPT for a one-off task (no chat context):**
```ruby
PROMPT = 'Do something with: {REQUEST}'
CommandResult.text(GptMaster.ask(text, prompt: PROMPT, setting: 'agent',
                                  chat_id: chat_id, purpose: 'my_new_purpose'))
```
Always pass `setting:` explicitly (see GptMaster) and pick a short snake_case `purpose` label so `бот затраты` can attribute costs.

**Text-to-speech:**
```ruby
url = TtsService.speak(text, voice: 'Maxim', speed: nil, minus: false, track_id: nil)
CommandResult.voice(url)
```

**Calling the radio server** (TCP connects lazily on first call):
```ruby
radio.current_track
radio.search(query)
radio.request(track_id, user)
```

**Current user fields:**
```ruby
user.role              # 'new', 'member', 'admin'
user.uid               # Telegram ID
user.last_order        # Time of last track request
```

### Adding new settings

Add a top-level group to `config/settings.yml` (secrets) or `config/settings.common.yml` (non-secret defaults):
```yaml
my_feature:
  api_key: xxx
  some_param: value
```

Access in code (`method_missing` in `Settings` handles it automatically):
```ruby
Settings.my_feature['api_key']
```

If the group is **required for the app to boot**, also add the key to `REQUIRED_KEYS` in `lib/settings.rb` — the deep-merge validator rejects unknown required groups otherwise. Optional groups (e.g. `digests`) stay out of `REQUIRED_KEYS` deliberately.

### Adding a rake task

Tasks live in the single top-level `Rakefile` (there is no `lib/tasks/`). Anything touching app code needs the boot preamble — and `LOGGER` too if the code it calls logs, since only `lib/bot.rb` assigns it in normal operation:

```ruby
namespace :knowledge do
  desc "What it does (ENV_VAR=default, OTHER=optional)"
  task :thing do
    require './config/boot'
    config = AppConfigurator.new
    config.configure
    LOGGER = config.logger unless defined?(LOGGER)

    chat_ids = ENV['CHAT_ID'] ? [ENV['CHAT_ID'].to_i] : Knowledge.live.distinct.pluck(:chat_id)
    chat_ids.each { |cid| puts "chat #{cid}: ..." }
  end
end
```

Conventions: options come from `ENV`, progress goes to `puts`, and a `desc` line is mandatory (it is the only place the options are documented). Destructive tasks must **refuse and exit 1** rather than prompt — see `knowledge:drop_legacy_embeddings`. Batch anything that writes, and prefer `update_all` when the change doesn't affect vectors, so `EmbeddingCache` isn't invalidated once per row. Remember `after_commit` fires only in the rake process: if a task mutates `knowledge`, print a reminder to restart the bot.

### Database changes

Create a migration file (sequential number prefix). ActiveRecord is 8.1 — use `Migration[8.1]` for new migrations:
```ruby
# db/migrate/023_add_something.rb
class AddSomething < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :new_field, :string
  end
end
```

Run with:
```bash
bundle exec rake db:migrate
```

(In Docker, the entrypoint runs migrations automatically on every start.) Update the relevant model in `models/` and the schema table in this file.

---

## Configuration

Settings are split into two files, deep-merged (`settings.yml` overrides `settings.common.yml`):
- `config/settings.common.yml` — non-secret defaults (prompts, models, URLs); committed to git
- `config/settings.yml` — secrets & overrides (API keys, chat IDs); gitignored

Set `REFUSELESS_API_KEY` in the gitignored project `.env`. Compose passes this variable to the bot at runtime. Standalone Ruby reads the literal assignment from the same file when the process variable is blank. The environment takes precedence over a YAML key. Recreate the container after key changes. Existing provider and model overrides for `agent` and `agent_vision` must be updated together to switch a deployment.

Key setting groups:

```yaml
telegram:
  token: ...
auth:
  chat_ids: [...]          # Whitelisted chat IDs
  audio_chat_ids: [...]    # Chats where voice messages are processed
proxy:
  enabled: true/false
  host: ...
  port: ...
  user: ...
  password: ...
chat_gpt:
  providers:
    anthropic:
      api_key: sk-ant-...
      api_type: anthropic         # 'anthropic' or 'openai'
      api_url: https://api.anthropic.com/v1/messages  # optional, has defaults
    openai:
      api_key: sk-...
      api_type: openai
    refuseless:
      api_type: openai
      api_url: https://api.refuseless.com/v1/chat/completions
    deepseek:
      api_key: sk-...
      api_type: openai
      api_url: https://api.deepseek.com/v1/chat/completions
  settings:
    # `main` was deprecated 2026-04 — every consumer now passes setting:
    # explicitly. The kwarg default in GptMaster.new/.ask still says 'main'
    # so any forgotten caller fails loudly with `Unknown chat_gpt setting:
    # main` at first call rather than silently picking some other model.
    agent:                        # Agent tool loop + general text work
      provider: refuseless
      model: deepseek-v4.1-flash-abliterated
      max_tokens: 4096
      thinking: { type: disabled }
    image_prompt:                 # bounded T2I/edit prompt composition
      provider: openai
      model: gpt-6.2-sol
      completion_options:
        openai:
          max_completion_tokens: 2048
          reasoning_effort: low
    agent_vision:                 # Agent::Turn picks this when @image is attached
      provider: refuseless
      model: deepseek-v4.1-flash-abliterated
      max_tokens: 4096
      thinking: { type: disabled }
    knowledge:                    # KnowledgeBase extract + compact (background, frequent)
      provider: deepseek
      model: deepseek-flash
      max_tokens: 32000
    lyrics:                       # suno_handler song lyrics generation
      provider: openai
      model: gpt-6.2-sol
      completion_options:
        openai:
          max_completion_tokens: 16000
          reasoning_effort: low
    knowledge_review:             # small-cluster dedup judge
      provider: deepseek
      model: deepseek-flash
    embedder:                     # EmbeddingService — text→vector
      provider: openai
      model: text-embedding-3-small
  pricing:                        # USD per 1M tokens; used by ApiUsage.compute_cost
    gpt-6.2-sol:
      input: 2
      output: 10
      cache_read: 0.10
      cache_write: 2.50
    claude-sonnet-5:
      input: 2
      output: 10
      cache_read: 0.20
      cache_write: 2.50
    claude-sonnet-4-6:
      input: 3
      output: 15
      cache_read: 0.30
      cache_write: 3.75
    claude-opus-4-7:
      input: 15
      output: 75
      cache_read: 1.50
      cache_write: 18.75
  context_messages_size: 30
  agent_v2_history_chars: 3200
  agent_prompt: "...{CACHE_BREAK}...{KNOWLEDGE}...{CONTEXT}...{REQUEST}..."
knowledge:
  top_k: 3            # facts to inject per GPT call
  extract_every: 50   # auto-extract after every N user messages per chat
  dual_write_legacy: false # also write the legacy JSON embedding column (was the rollback path for 023; off since 2026-09)
  batch_dedup_threshold: 0.50  # same-batch duplicates at or above this cosine go to the judge before saving; null disables
  compact_at: 500          # queue a review once the fact count reaches this
  compact_threshold: 0.66  # G1: raw cosine. Measured max pairwise similarity is 0.6994
  compact_min_pairwise: 0.62
  subject_threshold: 0.42  # G2: per-person centroid-removed residual space
  subject_min_pairwise: 0.38
  subject_min_facts: 20    # below this a bucket centroid is noise
  subject_min_residual: 0.0
  max_cluster: 8
  review:
    enabled: true
    utc_offset: 3
    review_min_facts: 200      # skip small chats entirely
    ttl_days: 30               # don't re-judge a fact within this window
    max_chunks_per_run: 60
    min_age_days: 3            # younger facts are not candidates yet (left unstamped)
    max_delete_per_day: 5      # ramp step 1; -> 40 (above the ~34/day inflow) at steady state
    max_delete_pct: 2
    max_merge_per_run: 40
    purge_after_days: 30
    # subject_aliases lives ONLY in the gitignored config/settings.yml -- it maps
    # uids to the names people are called by, which is personal data.
suno:
  api_url: https://api.sunoapi.org
  api_key: ...
  model: V6_1_WILD
  models: [V6_1_WILD, V6_1, V6_WILD, V6, V5_5]
flux:
  api_url: https://api.bfl.ai     # legacy top-level block (read by FluxAdapter back-compat shim)
  api_key: ...
  model: flux-2-pro
image_gen:
  provider: atlas                 # adapter for legacy/no-model tasks ('atlas' | 'flux' | 'closerouter')
  default_model: qwen-image-3-pro # catalog key used when agent omits/sends unknown model
  providers:
    atlas:
      api_url: https://api.atlascloud.ai
      api_key: ...
      text_to_image_model: qwen-image-3.0-pro/text-to-image
      image_edit_model:    qwen-image-3.0-pro/edit
      width:  1024
      height: 1024
    flux:
      api_url: https://api.bfl.ai
      api_key: ...
      model: flux-2-pro
  models:                         # agent-selectable catalog (ImageGen::Catalog); KEY = generate_image(model:) enum value
    nano-banana-2: { provider: atlas, t2i: google/nano-banana-2/text-to-image, edit: google/nano-banana-2/edit, desc: '...' }
    wan-2.7:       { provider: atlas, t2i: alibaba/wan-2.7-pro/text-to-image,  edit: alibaba/wan-2.7/image-edit, desc: '...' }
    seedream-5-pro: { provider: atlas, t2i: bytedance/seedream-v5.0-pro/text-to-image, edit: bytedance/seedream-v5.0-pro/edit, multi_image: true, desc: '...' }
    qwen-image-3-pro: { provider: atlas, t2i: qwen-image-3.0-pro/text-to-image, edit: qwen-image-3.0-pro/edit, multi_image: true, desc: '...' }
    gpt-image-2.5-sunburst: { provider: atlas, t2i: openai/gpt-image-2.5-sunburst/text-to-image, edit: openai/gpt-image-2.5-sunburst/edit, multi_image: true, desc: '...' }
    nano-banana-pro: { provider: closerouter, t2i: google/nano-banana-pro, edit: google/nano-banana-pro-edit, desc: '...' }
    flux-2-pro:    { provider: flux,  t2i: flux-2-pro, edit: flux-2-pro, desc: '...' }
digests:                    # scheduled auto-posts (CronScheduler#maybe_fire_digests)
  enabled: true             # optional group — deliberately NOT in Settings::REQUIRED_KEYS
  chat_id:                  # env-specific: set in settings.yml on prod (edit in place, never scp); nil = no-op
  utc_offset: 3             # Europe/Moscow (no DST); schedule times are local
  news:    { hour: 9,  minute: 0 }            # reserved — not fired yet (no daily_news handler)
  wrapped: { wday: 0, hour: 18, minute: 0 }   # weekly Chat Wrapped; 0 = Sunday
replies:
  admin_denied:            # random denial messages for unauthorized admin commands
    - "а ты кто такой вообще?!"
    - "только для своих, брат"
    - ...
weather:
  api_url: ...
  api_key: ...
google:
  - api_key: ...
    cx_key: ...
aws:
  key_id: ...
  access_key: ...
translator:
  # legacy key — kept in settings but Yandex is no longer used
logging:
  path: log/bot.log   # relative to project root
  level: debug        # debug | info | warn | error
  max_size_mb: 100    # rotate when file exceeds this size
  keep_files: 5       # number of rotated files to keep
```

---

## Logging

All output is unified in a single log file configured via `settings.yml`:

| Source | Destination |
|--------|-------------|
| App logger (`LOGGER`) | `log/bot.log` |
| Telegram client | `log/bot.log` |
| ActiveRecord SQL | `log/bot.log` |
| LLM request/response dumps | `log/gpt.log` |
| Knowledge compaction (`COMPACT_LOGGER`) | `log/knowledge_compact.log` |

**`gpt.log`** — NDJSON dump of enabled LLM requests and responses (system prompt, messages, tool names, raw response, stop reason, usage). Interactive agent traces include web tool calls, raw queries, URLs with query strings, and page results in subsequent model inputs. Agent provider error bodies stay out of the application log. Dependency reviews remain excluded. Image payloads are replaced with size markers. Treat logs as private chat data. One JSON object per line, rotation 5×50MB. Useful for reconstructing exactly what the model saw and said when debugging odd replies. Query with `jq`, e.g. `jq 'select(.chat==-1001273623296 and .purpose=="agent")' log/gpt.log`. Disable via `Settings.chat_gpt['debug_log'] = false`.

**`knowledge_compact.log`** — per-run knowledge-compaction traces (cluster before/after).

`AppConfigurator#setup_logging` runs first in `configure`, builds the loggers from settings, and passes the main logger to `DatabaseConnector`. The global `LOGGER` and `COMPACT_LOGGER` constants are assigned in `bot.rb` after `configure` returns.

**Chat-id prefix convention.** Every per-message / per-chat / per-task log line is prefixed with `[chat=<id>]` so one grep reconstructs the full timeline for a single chat (e.g. `grep 'chat=-1001273623296' log/bot.log`). Agent turns carry an additional `[AGENT]` tag. Generic / singleton services without chat context (radio socket, FluxAdapter, ModelProviderClient, SunoClient, Gogolmogol, Polly, etc.) intentionally log without the prefix — their per-call context is already surrounded by chat-tagged lines from the caller.

Log rotation: size-based — rotates at `max_size_mb`, keeps `keep_files` old files (e.g. `bot.log.0`, `bot.log.1`). The `log/` directory is created automatically at startup.

---

## Deployment

- **Ruby:** 4.0.10 with Bundler 4.1.4. The Docker command enables YJIT for the long-running bot only. Migrations use the default interpreter.
- **Production runs in Docker:** `docker compose up -d --build`; the entrypoint runs `rake db:migrate` then execs the bot as PID 1. `restart: unless-stopped` handles crashes (the bot's own `ListenSupervisor` loop also retries within the process). Deploy from local: `make deploy`. Production mounts `config/settings.yml` at runtime. The Docker build excludes that file and its backups. See CLAUDE.md for the full run/deploy procedure.
- **Local non-Docker runs only:** `daemons` gem via `./bin/bot start|stop|restart|status` — PID file in `pids/42fm_bot.pid`. `:monitor => false` — the bot's own `ListenSupervisor` retry loop handles restarts (never set `:monitor => true`; it spawns a second bot process causing duplicate responses).
- **SOCKS proxy:** configured in `settings.yml`, applied globally in `AppConfigurator#setup_proxy` via `socksify` (patches TCP sockets for Telegram polling, GPT calls and other HTTP traffic). `config/boot.rb` must require `socksify` before any HTTP dependencies: Net::HTTP caches native `open_timeout` support when loaded, and loading it first leaves SOCKS handshake reads outside its timeout guard, potentially freezing the listener indefinitely. Telegram polling can immediately reconnect once after a connection setup failure and backs off on repeats. It retains the current offset and honors Telegram rate limits. File lookups retry a connection setup failure once. The exact host `www.newsler.ru` connects directly because its SOCKS handshake times out. Loading the patch alone does not enable proxy routing; `setup_proxy` still supplies the configured server and credentials. `test/proxy_boot_test.rb` runs the real boot sequence in a fresh process against a silent loopback SOCKS server and requires `Net::OpenTimeout`.

---

## Operations

Run the 32-case production quality gate with `bundle exec ruby test/production_agent_quality_eval_test.rb`. The gate also runs under `make test`. Run the paired live canary from each revision with `bundle exec ruby bin/agent-quality-canary` or pass the absolute script path when running from an archived worktree. It uses synthetic prompts with isolated task storage, simulated Telegram, and only the configured chat model live.

For video routing, run `bundle exec ruby bin/agent-quality-canary --case video_photo_reference --trials 1` with video enabled. The model chooses the tool and input mode. The check requires one local queued reference job using the synthetic photo and a reply that identifies that job. Atlas generation and Telegram delivery are outside this canary.

### Knowledge embedding storage — backfill and cutover

Migration 023 added `knowledge.embedding_blob` (packed float32). New facts are written to **both** columns while `knowledge.dual_write_legacy` is true, which is what makes a `git revert` of the deploy safe. The cutover to blob-only is a separate, deliberate, partly-irreversible sequence — run it in this order:

```bash
docker compose exec bot bundle exec rake knowledge:pack_embeddings   # batched, resumable, safe on a live bot
docker compose exec bot bundle exec rake knowledge:verify_embeddings # must print PASS
```

`pack_embeddings` uses `update_all`, so the running bot's `EmbeddingCache` is untouched and **no restart is needed** — the vector values don't change, only their storage. Rows whose legacy JSON won't parse are skipped and listed; they keep their JSON.

Only once `verify_embeddings` passes and the cache has run clean for a few days:

1. ssh in, set `knowledge: {dual_write_legacy: false}` in `config/settings.yml` (never scp it — see the rules in CLAUDE.md), restart the bot.
2. `rake knowledge:drop_legacy_embeddings` — refuses while any row still has JSON but no usable blob, and refuses while `dual_write_legacy` is still on.
3. Stop the bot, `sqlite3 db/bot.db 'VACUUM;'` (reclaims ~170 MB; needs ~2× the DB size free), start it again.

**Rollback**: before the cutover, `git revert` alone is sufficient — the legacy column is still populated. After the cutover, run `rake knowledge:unpack_embeddings` first to rebuild the JSON column, then revert.

| Task | Purpose |
|------|---------|
| `knowledge:pack_embeddings [BATCH=200] [CHAT_ID=]` | Backfill `embedding_blob` from legacy JSON. Resumable and idempotent |
| `knowledge:verify_embeddings [SAMPLE=200]` | Compare both columns elementwise; PASS/FAIL, exits non-zero on mismatch |
| `knowledge:unpack_embeddings` | Inverse — rebuild JSON from blobs. The post-cutover rollback path |
| `knowledge:drop_legacy_embeddings [BATCH=500]` | Clear the legacy column. Destructive; guarded twice |
| `knowledge:analyze [CHAT_ID=] [TOP=20]` | Pairwise similarity histogram + top near-pairs (pure Ruby, O(n²) — will not finish on a chat with thousands of facts) |
| `knowledge:backfill_subjects [CHAT_ID=] [DRY_RUN=1]` | Populate `knowledge_subjects` from the curated `knowledge.subject_aliases` map. Deletes and re-derives only its own `source: 'backfill'` rows, so fixing a wrong alias is corrective, not additive |
| `knowledge:cluster_preview [CHAT_ID=] [SUBJECT_THRESHOLD=] [THRESHOLD=] [SHOW=8]` | Run both candidate generators with **no LLM calls and no writes**. Prints cluster counts, a size histogram, the residual-norm distribution (for choosing `subject_min_residual`) and random samples. Calibrate every threshold here |
| `knowledge:review [CHAT_ID=] [DRY_RUN=1] [MAX_CHUNKS=]` | Run the dedup sweep. `DRY_RUN=1` judges and reports `would_merge`/`would_remove` without writing. **Restart the bot afterwards** — `after_commit` cache invalidation only fires in the writing process |
| `knowledge:purge_deleted` | Hard-delete tombstones older than `review.purge_after_days`, protecting sources of merges still inside the rollback window |
| `knowledge:reset_reviewed [CHAT_ID=] [DRY_RUN=1]` | Clear `reviewed_at` so facts become review candidates again (merged facts keep their stamp). Deletes nothing; costs only re-judging. Use after changing thresholds or the judge prompt |
| `knowledge:rollback_merges SINCE=...` | Undo review merges: hard-delete the merged facts and restore their sources. Run **before** reverting Deploy 2 code |
| `knowledge:compact` | Removed — exits 1 pointing at `knowledge:review` |

### Backing up the prod DB

```bash
make backup                    # keeps 5 newest snapshots on prod host (default)
make backup BACKUP_KEEP=10     # keep 10 newest
```

Runs [bin/backup.sh](../bin/backup.sh) remotely via `ssh bash -exs`. Uses SQLite's online backup API (`sqlite3 db/bot.db ".backup db/bot.db.bak-<utc_ts>"`), so the snapshot is consistent **even in WAL mode under concurrent writes** — a plain `cp` would miss writes still sitting in the `-wal` file. The resulting `.bak` is a standalone SQLite DB; no `-wal` or `-shm` sidecars needed. After writing, it prunes older snapshots so only the most recent N remain.

**When to run:** before a deploy that includes a new migration under `db/migrate/`. Code-only deploys don't touch schema or data, so no backup.

**Restoring** (if a migration or deploy goes bad):
```bash
ssh $DEPLOY_HOST 'cd ~/bot && docker compose down && \
  cp db/bot.db.bak-<ts> db/bot.db && \
  git reset --hard <previous-sha> && docker compose up -d --build'
```

## Telegram Mini App: PIDOR QUEST

`mini_apps/pidor_quest/` is a standalone static Canvas 2D game based on the generated arcade screenshot and game concept in `claude_cook`. `index.html`/`style.css` provide the square arcade layout and touch controls; `app.js` owns rendering, input, Telegram WebApp lifecycle, optional sound/haptics and personal best storage; `engine.js` owns physics, four stages, five hero perks, beaver sign-gnawing, Krtek chase, enemies, bosses and scoring. `animation.js` selects movement poses; `sprites.js` draws the generated animation atlases with stable per-row scale and mirroring. Animation uses gameplay time and freezes on pause. Cosmetic Polish swear signs appear periodically and after beaver events; they do not affect collisions. The contract-carrying Krtek patrols with stationary pauses; the chase drone pursues and shoots aimed projectiles. Hero frames use connected silhouette bounds to avoid clipping hair/feet. Pipe rendering exactly matches split rim/stem collision geometry. `engine.test.js` and `animation.test.js` run independently with Node's built-in test runner. `assets/sprites-v1.png` supplies a transparent sprite atlas; `assets/bricks-v1.png` supplies terrain detail; generation prompts are saved in `assets/prompts.md`. The original reference supplies the pink button image. Source message anchors and visual reference are documented in `context.md`/`reference.jpg`.

The game runs in a regular browser or Telegram Mini App, has no backend or bot token, and writes only a device-local best score and hero selection. It does not change bot dispatch, Telegram message persistence or the database. The optional `compose.yml` serves only the public game files with nginx on loopback port 8042, independently of the radio bot. A public HTTPS reverse proxy and BotFather Main Mini App/menu configuration are required for a Telegram launch. Production publishing is a separate authorized deploy. Local preview and launch instructions: `mini_apps/pidor_quest/README.md`.


Товарищ майор впервые приходит через 14 секунд, затем повторно через 22–30 секунд. У него четыре анимированные позы; он выдаёт две летящие повестки на СВО и уходит. Попадание замедляет героя на 2.5 секунды без потери здоровья; щит отклоняет бумагу.

Production (2026-10-07): https://bot.s-dev.io/pidor-quest/, served by a separate `pidor-quest-game-web-1` Caddy container from `/home/bot/miniapps/pidor-quest/public`. `compose.production.yml` and `Caddyfile` describe hosting; Caddy persists and automatically renews the TLS certificate. The default private-chat menu of `@dj_zhyazlya_bot` launches this URL as a Web App. BotFather Main Mini App is enabled (verified via `getMe.has_main_web_app`). The launch button in `claude_cook` message 609410 uses `https://t.me/dj_zhyazlya_bot?startapp=pidor_quest` to open the Mini App within Telegram. Game release is uploaded directly, without a bot restart, migrations, commit or push. Subsequent deploys must refresh the public static files; `make deploy` only deploys the radio bot.


Cosmic campaign (published 2026-10-08): three stages after Samokhvalov — Куб первого контакта, Измерение щупалец, Гиперкуб вторжения. `cube.js` projects the live world texture onto cube faces, rotates around X/Y/Z using gameplay time, and keeps a readable unrotated inset. Physics stays in world coordinates; HUD/touch controls remain fixed; pause stops cube rotation. Alien/tentacle patrols fire aimed rays, portals spawn reinforcements every 3.5–5 seconds, capped at twelve living aliens. Each stage ends with an animated UFO boss. Assets and exact built-in imagegen prompt: `assets/aliens-animation-v1.png`, `assets/aliens-animation-prompt.md`. Production cosmic release includes `cube.js` alongside app/engine/sprites; HTTPS file hashes verified after upload.

КЛОД и пони — NPC, а не выбираемые игроки. Доступны только пять героев чата (Anton, Alexey, nanomechanic, Дмитрий, Катерина); старые сохранённые выборы КЛОДА/пони автоматически заменяются на Anton. КЛОД в виде логотипа следует над героем и автоматически генерирует три временных союзника через 2 секунды после начала уровня, затем каждые 10 секунд. Генерация не использует кнопку/кулдаун игрока и сохраняет союзных пони. Все шесть пони появляются на каждом уровне: три союзника и три противника, роли чередуются между уровнями. Союзники используют физику помощников, атакуют врагов и применяют магию/конфетти/лечение; противники патрулируют твёрдый участок, блокируются трубами, стреляют и получают урон от игрока. Над пони отображается сторона. Анимации используют `ponies-animation-v1.png`, КЛОД — `claude-logo.svg`.

NPC role correction published 2026-10-08: Clod and ponies removed from playable selection; autonomous NPC generation, friendly/hostile ponies and fallback for old saved selections are live. Public app/engine/sprite files verified against local SHA-256 hashes.

Local cube demonstration: `http://127.0.0.1:8042/?cube-demo` auto-starts a cosmic stage with buttons for stages 5–7, invulnerable player, visible UFO/ponies/aliens and no major interruptions. It reuses the actual engine, sprites and cube renderer. Enabled only on localhost/127.0.0.1; demo scores do not update the personal best. No production deployment is needed for this viewer.

Дополнение кампании Pidor Quest: после кубических уровней 5–7 добавлены уровни 8–10 с картами 7600/9400/11200 единиц. `mini_apps/pidor_quest/world3d.js` реализует WebGL-проекцию и складывание геометрии, `inception-scene.js` рендерит объёмные здания, дорогу, трубы, анимированные персонажи и сферическое текстурированное окружение. Движение и столкновения сохраняют платформерную физику. `Quest.populateDream/updateDream` управляют порталами, лечащими грибами, подбрасывающими унитазами и стреляющими глазами. Локальный `?inception-demo` позволяет проверить уровни 8–10; существующий `?cube-demo` сохраняет уровни 5–7.

Pidor Quest: `Quest.registerBounce/resetBounceCombo` учитывают воздушные серии отскоков от разных бобров (включая босса) и stomp-ударов по кротам. Бонус со второго попадания: `(bounceCombo - 1) * 50` поверх базовой награды. Set целей предотвращает повторное начисление за одного противника. Приземление на любую поверхность, урон, падение и загрузка уровня сбрасывают серию. Защищённый щитом контакт её сохраняет. Событие `combo` и Canvas HUD показывают размер серии и последний бонус.

Pidor Quest: `generateHelpers` создаёт три временных союзных пони с `generated:true`, переключая тройки из `PONY_NPCS`; повторный призыв удаляет только предыдущую генерацию. Кроты/бобры исключены из помощников Клода. `populateStreet/updateStreet` добавляют нейтральных патрулирующих жителей и фоновые БПЛА; жители ограничены своей площадкой и направляют взгляд на ближайший дрон. `drawStreetPerson` рисует отдельно шагающие ноги и корпус с наклоном 45°; обе сцены (2D и WebGL) используют этот рендерер.

Баланс Pidor Quest: `hitByHelper` централизует урон союзников (0.25), общий cooldown цели и суммарный бюджет 70% исходного HP обычного врага / 20% HP босса. Пони не добивают противника, `helperMagic` использует тот же путь. Атаки привязаны к близости игрока. `loadLevel` добавляет 12 патрулей обычным картам, 4 кубическим и 6 большим 3D-картам, размещая их на твёрдых площадках; лимиты космических подкреплений 16/24.


### Reply handling across chats

Hindsight receives the user question with the bot invocation removed. Recall can request the replied-to message as a search hint when the question depends on it. For questions about the author, the worker verifies the Telegram reply in the same chat and thread, ranks live facts linked to the author’s account, and checks its answer against the original question. General profiles draw on the first eight query matches, additional distinct topics sampled across the author’s linked records, and any remaining ranked matches that fit the 24-candidate limit. They are assembled from individually checked claims and cite only the facts behind the retained claims. When the verified profile exceeds the Telegram answer budget, the worker keeps complete claims that fit within 55 words and 510 characters. Specific questions about a participant use ordinary grounded Recall.

For a named profile, Recall uses the original question to identify the requested person. A reply to a bot message can identify its recipient through the same-chat, same-topic reply chain. If the recipient's linked records yield no supported claims, the worker checks live mentions of the requested name. An explicit Telegram handle in a named profile request selects a unique username observed in that chat before nickname retrieval. A Latin stage name can lead to another lookup; account expansion requires a cited link to an actual @handle in the source text. Nickname resolution follows up to three identity links in live chat records. Each link needs a source containing both names and a separate verification against the candidate facts. The worker searches Cyrillic stem variants for conflicting records at each intermediate name and abstains if the literal match set exceeds 24 records. For a verified nickname, the worker also checks live mentions of the resolved account if linked records yield no supported claims. The profile shortlist prioritizes distinct topics, then fills remaining slots from the same member’s records. A successful lookup cites every identity link and the profile facts. When a nickname remains unresolved, the worker signals that it needs a profile subject. Telegram asks for the member’s handle or a dossier request in reply to their message. An explicit handle without a unique chat member prompts only for a reply to that person. If the conversational agent selects a named profile for a handle-only reply, the worker resolves that handle directly in the same chat.

When the agent requests both Recall and SQLite on its first iteration, a successfully queued simple Recall can satisfy an identical SQLite query with default options. A rewritten query or a paginated search remains a separate tool call.

On graceful shutdown, the bot gives active Telegram reply deliveries up to eight seconds to finish their final edit and persist the receipt. During that interval the workers skip remaining animation frames.

General reply handling runs in every chat independently of Hindsight enrollment. A short request to verify an earlier web result, or to change its sources, can reuse that job’s search subject and original question. This requires a delivered search job with a matching Telegram receipt in the same chat and forum topic. The previous answer and fetched pages are not copied into the next job. The runner also keeps clear private staffing questions local when illness is a time qualifier. Ambiguous illness-related queries can use a three-second intent check before any web search. If that check fails, the bot asks which subject the user meant.

A question about a detail in a replied-to picture uses that picture’s pixels. If needed, the runner requests the same message through `view_image`. If it cannot retrieve the pixels, it says so. A request to change a song’s musical arrangement while keeping its words can resolve the source through the original queue receipt. Replies to existing revision offers can still reuse the earlier brief and job key. An unsupported definition in Recall asks for the phrase where the user encountered the term.

The bot handles explicit requests about the last 1–300 saved messages locally before loading the agent context. Ordinary groups include all reply roots, while forum requests are restricted to the current topic, including General. The recent window uses insertion order and excludes the request itself. A year-ago recap uses the Moscow calendar day and reports the total saved that day and any 300-row cap. Word counts match complete words or phrases without case sensitivity. Profanity counts are exact only for the stated lexical rule. The on-server recap selects representative excerpts from the window and labels them as excerpts.

If the DeepSeek grounding endpoint rejects a paid request with HTTP 402, the skills worker records the time in the enrolled chat’s private exchange directory. The agent leaves Recall and Reflect out of its tool list for five minutes and continues to offer SQLite knowledge search. The marker has no effect on other chats or on delivery of an answer the worker has already verified.


Direct user-initiated agent turns identify the requester by the same Telegram account UID used in history rows, independently of display names and message IDs. Posts on behalf of a chat and scheduled events omit the requester UID.
