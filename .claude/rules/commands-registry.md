---
paths:
  - "lib/commands/registry.rb"
  - "lib/commands/base.rb"
  - "lib/commands/fallback_reply.rb"
  - "lib/commands/gpt_chat.rb"
  - "lib/commands/bober_voice.rb"
  - "lib/commands/tts_voice.rb"
  - "lib/commands/help.rb"
  - "lib/polly.rb"
  - "lib/tts_service.rb"
---

# Command registry / dispatch order / TTS gotchas

- Harness uses `Commands.registry_for(ctx)` before calling command matchers. Require the exact command to occupy the complete message. Unverified and forwarded turns bypass direct commands. Keep owner and topic predicates on queue listings and pending audio follow-ups.

Reference: `docs/architecture.md` § Commands::REGISTRY / § Development Guide (how to add a command).

- Keep `GptChat` after specific bot commands. It recognizes the `бот` and `!бот` address prefixes and acknowledges standalone calls without invoking the agent.
- `FallbackReply` must always be last in `REGISTRY` — it matches almost anything. `GptChat`'s pattern is also broad — keep more specific commands above it. `replies.trigger_replies_enabled: false` makes `ReplyMaster` return nil (disabling both YAML regex replies and its 1% saved-phrase fallback) without removing this structural catch-all; explicit phrase capture, `бот топ`, and `get_random_phrase` stay enabled.
- **Private chats need no prefix** — `GptChat#private_no_prefix?` matches ANY non-slash text when `message.chat.type == 'private'` (slash commands fall through to `FallbackReply` instead of burning an LLM call). Consequences, all deliberate: (a) `FallbackReply`/ReplyMaster Easter eggs are shadowed in DMs for plain text; (b) **`BoberVoice`/`TtsVoice` keep winning in DMs** — their unprefixed PATTERNs (`боб(е|ё)р` — unanchored, matches anywhere in a sentence; `ублюдки …` — start-anchored) sit above `GptChat` in the registry, so DM «у меня бобёр живёт» triggers the voice egg, not the agent (pinned by `test/gpt_chat_test.rb`); (c) the **Phrase egg is prefix-gated** — `maybe_save_phrase` runs only when the message was explicitly addressed (PATTERN matched or reply-to-bot), so bare DM «ты …»/«вы …» small talk is NOT harvested; (d) a super-admin with an armed admin-menu `awaiting_input` session has plain DM text eaten by the menu, not the agent (escape: `/cancel`, any `/`-command, or a `бот`/`жпт` prefix; 5-min TTL); (e) every plain-text DM now costs an agent LLM call + the `get_relevant_knowledge` embedding lookup. Bare DM text reaches the agent downcased (same as the reply-to-bot path).
- Admin-only commands use `return admin_denied unless admin?` from `Commands::Base`; agent tools check `@user.role` — both pull denial messages from `Settings.replies['admin_denied']` in `settings.common.yml`
- `ffmpeg` and `opusenc` (from `opus-tools`) must be installed for TTS to work — both are included in the Docker image
