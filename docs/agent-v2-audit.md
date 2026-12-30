# V2 audit evidence and file index

[Removal plan](agent-v2-separation-plan.md) · 30 December 2026 · baseline `769f45d`

## What was measured

Ruby 4.0.10 parsed the 164 explicitly listed files below with Prism. They contain 23,491 physical lines and 610 regular expression literals. These counts describe the search area. They include protocol syntax, rendering, comments in line totals, unregistered commands and paths only used by legacy. They exclude generated expressions constructed from strings, prompt text in YAML and plain string comparisons. A match count cannot measure the number of bugs or how often a decision fires.

Two synthetic suites ran in separate processes with `TEST_AGENT_ENGINE=v2`, seed 41872. The V2 suite ran 74 tests and 559 assertions. The shared agent suite ran 385 tests and 1,641 assertions. Both passed. A Ruby TracePoint recorded calls defined on `Agent::Turn` for the same V2 receiver between entry to and return from `run`. It saw 168 distinct definitions in the first suite, 205 in the second, and 205 across both. This excludes fixture calls to private helpers outside the loop, construction, final Telegram cleanup after return and C-level accessors. Test doubles can reach paths that a production provider would rarely choose.

Introspection found 225 directly defined instance methods including two generated readers. V2 resolves 208 to the base class and 17 to its own class or included modules. Twelve of the 17 overrides reached the base implementation inside `run`. Construction also calls `super` outside the measurement. The base has 223 Ruby method definitions and references 141 distinct instance-variable names. Counts are independent of whether a particular branch within a method ran.

| Group | Files | Lines | Regex literals |
|---|---:|---:|---:|
| Shared turn | 19 | 4,104 | 218 |
| V2 | 13 | 1,223 | 13 |
| Legacy loop | 1 | 95 | 0 |
| Entry and context | 7 | 1,361 | 48 |
| Other commands and dispatch | 35 | 1,129 | 62 |
| Registry, tools and prerequisites | 31 | 3,293 | 34 |
| Media adapters, composers and workers | 21 | 6,141 | 154 |
| Provider and Telegram delivery | 17 | 3,087 | 25 |
| Memory, research, jobs and supporting services | 20 | 3,058 | 56 |

## Where V2 still calls through

| V2 owner | Base method reached inside run | Base method outside the trace or replaced |
|---|---|---|
| `AgentV2::Context` | `build_initial_content`, `prompt_context` | `prompt_for?` |
| `AgentV2::Engine` | `append_trusted_task_ids`, `check_availability`, `discard_stale_recall`, `integrity_violation?`, `invoke_handler`, `live_answer_allowed?` | `initialize`, `tool_definitions` |
| `AgentV2::Routing` | `factual_clauses_for_evidence`, `proof_followup?`, `search_outcome`, `turn_route` | `model_web_answer?`, `record_text_search` |

## Reading the index

Each path opens the file in the checkout. The numbers in **Regex lines** are definition start lines at the baseline. A multiplier marks multiple literals starting on one line. **Seen** counts distinct shared method bodies entered during V2 runs, divided by directly defined methods in that file. Other groups received static indexing only in this table. The plan links the highest-impact decisions to their removal steps.

### Shared turn

Split these responsibilities file by file. The last column names every shared Ruby method missed by the in-run trace, including methods exercised outside the loop. A blank entry means the trace hit every definition in that file.

| File | Regex lines | Seen | Outside in-run trace |
|---|---|---:|---|
| [lib/agent/turn.rb](../lib/agent/turn.rb) | 48, 49, 50, 51, 52, 53, 54, 56, 65, 66, 67, 69, 70, 71, 72, 73, 74, 75, 76, 112, 244, 245, 247, 253 | 1/7 | `can_view_image?`, `deferred_recall_receipt`, `initialize`, `last_turn_metrics`, `pick_setting`, `telegram_answer` |
| [lib/agent/turn/batches.rb](../lib/agent/turn/batches.rb) | — | 5/5 | — |
| [lib/agent/turn/citation.rb](../lib/agent/turn/citation.rb) | 11, 16, 20, 24, 41, 45, 53, 57, 67 | 10/11 | `sourced_quote_companion` |
| [lib/agent/turn/context.rb](../lib/agent/turn/context.rb) | — | 6/8 | `audio_uploader_display`, `prompt_for?` |
| [lib/agent/turn/delivery.rb](../lib/agent/turn/delivery.rb) | 6, 10, 11, 43, 48, 51, 55, 58 | 2/3 | `queued_job_acknowledgement?` |
| [lib/agent/turn/draft_review.rb](../lib/agent/turn/draft_review.rb) | — | 7/7 | — |
| [lib/agent/turn/evidence.rb](../lib/agent/turn/evidence.rb) | 121, 134, 136, 146, 147, 148, 160, 161, 162, 163, 190, 191, 247, 253, 254, 255, 273, 289 | 15/16 | `states_from_task` |
| [lib/agent/turn/finalization.rb](../lib/agent/turn/finalization.rb) | 43, 62, 209, 212 | 14/14 | — |
| [lib/agent/turn/integrity.rb](../lib/agent/turn/integrity.rb) | 8, 9, 10, 11, 12, 13, 14, 22, 51, 81 | 8/8 | — |
| [lib/agent/turn/metrics.rb](../lib/agent/turn/metrics.rb) | — | 7/7 | — |
| [lib/agent/turn/parallel.rb](../lib/agent/turn/parallel.rb) | 165 | 7/7 | — |
| [lib/agent/turn/preparation.rb](../lib/agent/turn/preparation.rb) | — | 3/4 | `tool_definitions` |
| [lib/agent/turn/provider.rb](../lib/agent/turn/provider.rb) | 136 | 15/17 | `recover_visible_image_answer`, `safe_live_answer` |
| [lib/agent/turn/requests.rb](../lib/agent/turn/requests.rb) | 11, 13, 36, 38, 60, 61, 113, 123×2, 124, 125, 132, 136, 138, 139, 140, 141, 143, 144, 146, 147, 151, 152, 155, 168, 177, 178, 179, 180, 186 | 18/18 | — |
| [lib/agent/turn/research.rb](../lib/agent/turn/research.rb) | 9, 11×2, 12×2, 13, 20, 21×2, 25, 27, 33, 38×2, 39, 40, 51, 52, 53, 58, 59, 60, 61×2, 74, 75, 78, 80, 117, 124×2, 137, 148, 149, 151, 154, 155, 157, 174, 176, 177, 178×2, 185, 191, 211×2, 212×2, 213×2, 214×2, 215×2, 216, 226 | 15/19 | `information_need_pattern`, `model_web_answer?`, `record_text_search`, `search_subject` |
| [lib/agent/turn/search.rb](../lib/agent/turn/search.rb) | 13, 14, 52, 63, 72, 73, 88, 106, 185, 196×2, 199, 205, 211, 213, 214, 222, 223, 257 | 26/28 | `formatted_statistic`, `statistic_value_present?` |
| [lib/agent/turn/tool_execution.rb](../lib/agent/turn/tool_execution.rb) | 397, 410, 504, 505, 506, 507 | 15/15 | — |
| [lib/agent/turn/tool_results.rb](../lib/agent/turn/tool_results.rb) | — | 6/6 | — |
| [lib/agent/turn/vision.rb](../lib/agent/turn/vision.rb) | 133, 134, 135, 136, 140, 142×3, 146, 147, 149×2, 150×2, 158, 171, 172, 234, 236, 242, 267, 268, 269, 270, 275, 284, 298, 299, 300, 301, 302 | 25/25 | — |

### V2

Retain provider normalization, schemas, scoped memory handles and durable scheduling. Remove natural-language routing, consent and output judgments. A file with zero literals can still own an override.

| File | Regex lines |
|---|---|
| [lib/agent_v2.rb](../lib/agent_v2.rb) | 296, 305, 315 |
| [lib/agent_v2/context.rb](../lib/agent_v2/context.rb) | — |
| [lib/agent_v2/conversation.rb](../lib/agent_v2/conversation.rb) | 28, 29 |
| [lib/agent_v2/cover_revision.rb](../lib/agent_v2/cover_revision.rb) | 7, 12, 14, 30, 38, 85, 104 |
| [lib/agent_v2/discovery.rb](../lib/agent_v2/discovery.rb) | — |
| [lib/agent_v2/media_queue.rb](../lib/agent_v2/media_queue.rb) | — |
| [lib/agent_v2/memory.rb](../lib/agent_v2/memory.rb) | — |
| [lib/agent_v2/route.rb](../lib/agent_v2/route.rb) | — |
| [lib/agent_v2/routing.rb](../lib/agent_v2/routing.rb) | — |
| [lib/agent_v2/skills.rb](../lib/agent_v2/skills.rb) | — |
| [lib/agent_v2/telegram.rb](../lib/agent_v2/telegram.rb) | 22 |
| [lib/agent_v2/tools.rb](../lib/agent_v2/tools.rb) | — |
| [lib/agent_v2/wakeup.rb](../lib/agent_v2/wakeup.rb) | — |

### Legacy loop

Leave the legacy loop isolated for rollback. Its small size is misleading because it shares the turn implementation above.

| File | Regex lines |
|---|---|
| [lib/agent/runner.rb](../lib/agent/runner.rb) | — |

### Entry and context

Move pre-model interpretation out of the adapters. Keep validated Telegram identity, topic, reply chain, source metadata and exact control syntax. GptQuestion is outside the current command registry.

| File | Regex lines |
|---|---|
| [lib/chat_context.rb](../lib/chat_context.rb) | 4, 5 |
| [lib/chat_context/local_lookup.rb](../lib/chat_context/local_lookup.rb) | 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 42, 44, 49, 52, 58, 59, 62, 65, 84, 85, 88, 89, 104, 108, 115, 116, 117×2 |
| [lib/commands/gpt_chat.rb](../lib/commands/gpt_chat.rb) | 16, 17, 48, 253, 254, 258, 323 |
| [lib/commands/gpt_helpers.rb](../lib/commands/gpt_helpers.rb) | — |
| [lib/commands/gpt_question.rb](../lib/commands/gpt_question.rb) | 9 |
| [lib/commands/registry.rb](../lib/commands/registry.rb) | — |
| [lib/message_responder.rb](../lib/message_responder.rb) | — |

### Other commands and dispatch

Check exact command grammar, anchoring across newlines, handler ordering and permission checks separately. Keep deterministic commands and callback tokens. Treat chat history summaries as a tool the model can request.

| File | Regex lines |
|---|---|
| [lib/bot_dispatcher.rb](../lib/bot_dispatcher.rb) | 30, 119 |
| [lib/chat_history_window.rb](../lib/chat_history_window.rb) | 11, 12, 13, 14, 16, 21, 27, 31, 32, 33, 40, 45, 49, 79, 82, 94×3, 95, 96, 114 |
| [lib/commands/admin_menu_open.rb](../lib/commands/admin_menu_open.rb) | 3 |
| [lib/commands/base.rb](../lib/commands/base.rb) | — |
| [lib/commands/bober_voice.rb](../lib/commands/bober_voice.rb) | 3 |
| [lib/commands/cost_report.rb](../lib/commands/cost_report.rb) | 3 |
| [lib/commands/dice.rb](../lib/commands/dice.rb) | 3 |
| [lib/commands/fallback_reply.rb](../lib/commands/fallback_reply.rb) | — |
| [lib/commands/help.rb](../lib/commands/help.rb) | 3 |
| [lib/commands/history.rb](../lib/commands/history.rb) | 3 |
| [lib/commands/knowledge_add.rb](../lib/commands/knowledge_add.rb) | 3, 13 |
| [lib/commands/knowledge_delete.rb](../lib/commands/knowledge_delete.rb) | 3 |
| [lib/commands/knowledge_list.rb](../lib/commands/knowledge_list.rb) | 3, 14 |
| [lib/commands/knowledge_restore.rb](../lib/commands/knowledge_restore.rb) | 3 |
| [lib/commands/knowledge_review.rb](../lib/commands/knowledge_review.rb) | 3 |
| [lib/commands/listeners.rb](../lib/commands/listeners.rb) | 3 |
| [lib/commands/meta.rb](../lib/commands/meta.rb) | 3 |
| [lib/commands/news.rb](../lib/commands/news.rb) | 3, 11, 13 |
| [lib/commands/order_block.rb](../lib/commands/order_block.rb) | 3 |
| [lib/commands/order_request.rb](../lib/commands/order_request.rb) | 3 |
| [lib/commands/phrase_top.rb](../lib/commands/phrase_top.rb) | 3 |
| [lib/commands/quote.rb](../lib/commands/quote.rb) | 6 |
| [lib/commands/radio_queue.rb](../lib/commands/radio_queue.rb) | 3 |
| [lib/commands/radio_search.rb](../lib/commands/radio_search.rb) | 3 |
| [lib/commands/radio_top.rb](../lib/commands/radio_top.rb) | 3 |
| [lib/commands/radio_track.rb](../lib/commands/radio_track.rb) | 3 |
| [lib/commands/remaining.rb](../lib/commands/remaining.rb) | 3 |
| [lib/commands/remove_track.rb](../lib/commands/remove_track.rb) | 3, 11 |
| [lib/commands/rules.rb](../lib/commands/rules.rb) | 6 |
| [lib/commands/stats.rb](../lib/commands/stats.rb) | 4, 5, 6 |
| [lib/commands/task_cancel.rb](../lib/commands/task_cancel.rb) | 7 |
| [lib/commands/task_queue.rb](../lib/commands/task_queue.rb) | 3 |
| [lib/commands/tts_voice.rb](../lib/commands/tts_voice.rb) | 3, 15 |
| [lib/commands/weather.rb](../lib/commands/weather.rb) | 3 |
| [lib/commands/wrapped.rb](../lib/commands/wrapped.rb) | 6 |

### Registry, tools and prerequisites

Separate effect authorization, source binding and argument validation from deciding user intent. Keep schema, IDs, numeric bounds, provenance and provider formats. Review zero-literal handlers for implicit sends and writes.

| File | Regex lines |
|---|---|
| [lib/agent/read_dependencies.rb](../lib/agent/read_dependencies.rb) | — |
| [lib/agent/song_revision.rb](../lib/agent/song_revision.rb) | 5, 6, 7, 9, 10 |
| [lib/agent/tool_registry.rb](../lib/agent/tool_registry.rb) | — |
| [lib/agent/tool_routing.rb](../lib/agent/tool_routing.rb) | — |
| [lib/agent/tools/_suno_language_rule.rb](../lib/agent/tools/_suno_language_rule.rb) | — |
| [lib/agent/tools/_suno_title.rb](../lib/agent/tools/_suno_title.rb) | 5, 25, 28 |
| [lib/agent/tools/add_vocals.rb](../lib/agent/tools/add_vocals.rb) | 23 |
| [lib/agent/tools/award.rb](../lib/agent/tools/award.rb) | — |
| [lib/agent/tools/bot_state.rb](../lib/agent/tools/bot_state.rb) | 105 |
| [lib/agent/tools/calculate.rb](../lib/agent/tools/calculate.rb) | — |
| [lib/agent/tools/cancel_task.rb](../lib/agent/tools/cancel_task.rb) | 9, 10, 12 |
| [lib/agent/tools/convert_to_wav.rb](../lib/agent/tools/convert_to_wav.rb) | 60 |
| [lib/agent/tools/cover_art.rb](../lib/agent/tools/cover_art.rb) | — |
| [lib/agent/tools/cover_audio.rb](../lib/agent/tools/cover_audio.rb) | 31 |
| [lib/agent/tools/fetch_page.rb](../lib/agent/tools/fetch_page.rb) | — |
| [lib/agent/tools/get_phrase.rb](../lib/agent/tools/get_phrase.rb) | — |
| [lib/agent/tools/google_search.rb](../lib/agent/tools/google_search.rb) | 14, 340 |
| [lib/agent/tools/hindsight_memory.rb](../lib/agent/tools/hindsight_memory.rb) | — |
| [lib/agent/tools/horoscope.rb](../lib/agent/tools/horoscope.rb) | — |
| [lib/agent/tools/image_gen.rb](../lib/agent/tools/image_gen.rb) | 95 |
| [lib/agent/tools/knowledge.rb](../lib/agent/tools/knowledge.rb) | — |
| [lib/agent/tools/load_messages.rb](../lib/agent/tools/load_messages.rb) | — |
| [lib/agent/tools/radio.rb](../lib/agent/tools/radio.rb) | — |
| [lib/agent/tools/rules.rb](../lib/agent/tools/rules.rb) | 9 |
| [lib/agent/tools/scratchpad.rb](../lib/agent/tools/scratchpad.rb) | — |
| [lib/agent/tools/separate_vocals.rb](../lib/agent/tools/separate_vocals.rb) | 29×2, 37, 42, 118 |
| [lib/agent/tools/suno.rb](../lib/agent/tools/suno.rb) | 13, 14, 18, 19, 21, 28, 32, 33, 55, 63 |
| [lib/agent/tools/task_status.rb](../lib/agent/tools/task_status.rb) | — |
| [lib/agent/tools/video_gen.rb](../lib/agent/tools/video_gen.rb) | — |
| [lib/agent/tools/view_image.rb](../lib/agent/tools/view_image.rb) | — |
| [lib/agent/tools/weather.rb](../lib/agent/tools/weather.rb) | — |

### Media adapters, composers and workers

Remove prose-based model, genre, source, arrangement and prompt selection. Keep format parsing, part limits, upload constraints, adapter errors, idempotency, rendering and delivery. Provider error classification deserves its own transport tests.

| File | Regex lines |
|---|---|
| [lib/image_gen.rb](../lib/image_gen.rb) | — |
| [lib/image_gen/adapter.rb](../lib/image_gen/adapter.rb) | — |
| [lib/image_gen/atlas_adapter.rb](../lib/image_gen/atlas_adapter.rb) | 81, 96, 135 |
| [lib/image_gen/catalog.rb](../lib/image_gen/catalog.rb) | 22, 23, 24, 25, 33, 53, 54, 55, 79, 84, 87, 91, 96, 97, 101, 102, 103, 104, 105, 107, 108, 109, 113, 185, 274×3, 277, 292, 311, 312, 315, 336, 337 |
| [lib/image_gen/closerouter_adapter.rb](../lib/image_gen/closerouter_adapter.rb) | — |
| [lib/image_gen/flux_adapter.rb](../lib/image_gen/flux_adapter.rb) | — |
| [lib/image_gen/prompt_templates.rb](../lib/image_gen/prompt_templates.rb) | 72, 73 |
| [lib/suno_arrangement.rb](../lib/suno_arrangement.rb) | 11, 12, 13, 15, 16×2, 17, 18, 19, 20, 21, 22, 30, 31, 33, 34, 38, 50, 70, 76, 81, 83, 95, 96, 109, 155, 159, 161, 166×3, 180, 187, 189, 193, 194 |
| [lib/suno_client.rb](../lib/suno_client.rb) | 202, 469, 616, 621 |
| [lib/suno_guide.rb](../lib/suno_guide.rb) | 35, 46, 50×2, 74×2, 79 |
| [lib/suno_midi.rb](../lib/suno_midi.rb) | 76, 80×2, 84, 85, 91, 92, 123, 132, 141, 145 |
| [lib/suno_stress.rb](../lib/suno_stress.rb) | 8, 14 |
| [lib/suno_voice.rb](../lib/suno_voice.rb) | 6, 9, 10, 11, 13, 14, 15, 20, 35, 37, 38, 55 |
| [lib/task_handlers/image_gen_handler.rb](../lib/task_handlers/image_gen_handler.rb) | 230, 231, 236, 245, 419, 428, 462, 475, 1009, 1011, 1100 |
| [lib/task_handlers/suno_cover_art_handler.rb](../lib/task_handlers/suno_cover_art_handler.rb) | — |
| [lib/task_handlers/suno_delivery.rb](../lib/task_handlers/suno_delivery.rb) | 10, 117 |
| [lib/task_handlers/suno_handler.rb](../lib/task_handlers/suno_handler.rb) | 109, 125, 304, 400, 666×2, 690, 838×2, 848, 853, 854, 863, 864, 873, 879, 880, 883×2, 956, 957×2, 961, 1224×2 |
| [lib/task_handlers/suno_separate_vocals_handler.rb](../lib/task_handlers/suno_separate_vocals_handler.rb) | 302×2 |
| [lib/task_handlers/suno_wav_convert_handler.rb](../lib/task_handlers/suno_wav_convert_handler.rb) | 215×2 |
| [lib/task_handlers/video_gen_handler.rb](../lib/task_handlers/video_gen_handler.rb) | — |
| [lib/video_gen.rb](../lib/video_gen.rb) | 212 |

### Provider and Telegram delivery

Keep channel decoding, streaming, mention parsing, quote escaping, Telegram format recovery and receipts. Remove any decision about what the author intended from the rendering layer.

| File | Regex lines |
|---|---|
| [lib/gpt_master.rb](../lib/gpt_master.rb) | 135, 292, 293, 297, 299 |
| [lib/gpt_response_stream.rb](../lib/gpt_response_stream.rb) | — |
| [lib/message_sender.rb](../lib/message_sender.rb) | 128, 250, 252×2, 260, 261, 269, 271, 272, 273 |
| [lib/reply_markup_formatter.rb](../lib/reply_markup_formatter.rb) | — |
| [lib/telegram_file.rb](../lib/telegram_file.rb) | — |
| [lib/telegram_group_mentions.rb](../lib/telegram_group_mentions.rb) | 40 |
| [lib/telegram_live_reply.rb](../lib/telegram_live_reply.rb) | — |
| [lib/telegram_pinned_activity.rb](../lib/telegram_pinned_activity.rb) | — |
| [lib/telegram_quiet_hours.rb](../lib/telegram_quiet_hours.rb) | 8, 68, 70 |
| [lib/telegram_reply_controls.rb](../lib/telegram_reply_controls.rb) | — |
| [lib/telegram_reply_progress.rb](../lib/telegram_reply_progress.rb) | 389 |
| [lib/telegram_reply_receipts.rb](../lib/telegram_reply_receipts.rb) | — |
| [lib/telegram_rich_client.rb](../lib/telegram_rich_client.rb) | 133, 140, 143 |
| [lib/telegram_rich_input.rb](../lib/telegram_rich_input.rb) | 46 |
| [lib/telegram_tool_activity.rb](../lib/telegram_tool_activity.rb) | — |
| [lib/telegram_turn_commands.rb](../lib/telegram_turn_commands.rb) | 7 |
| [lib/telegram_visual_attachment.rb](../lib/telegram_visual_attachment.rb) | — |

### Memory, research, jobs and supporting services

Keep scoped source validation, deletion checks, transport filters and ranking internal to retrieval. Review hidden query expansion and autonomous retries. The separate web research worker must not be mistaken for the current interactive answer loop.

| File | Regex lines |
|---|---|
| [lib/agent/engine.rb](../lib/agent/engine.rb) | — |
| [lib/agent/error_reporter.rb](../lib/agent/error_reporter.rb) | 15, 16, 17, 18, 19, 20, 21, 22 |
| [lib/agent/parallel_reads.rb](../lib/agent/parallel_reads.rb) | — |
| [lib/agent/scratchpad.rb](../lib/agent/scratchpad.rb) | 22, 180, 322 |
| [lib/agent/tool_result.rb](../lib/agent/tool_result.rb) | 53, 77, 91 |
| [lib/hindsight_fact_ranker.rb](../lib/hindsight_fact_ranker.rb) | 8, 12, 18 |
| [lib/hindsight_memory.rb](../lib/hindsight_memory.rb) | 71, 75, 168, 185, 188, 192 |
| [lib/hindsight_reply.rb](../lib/hindsight_reply.rb) | 11, 13, 15, 28, 29 |
| [lib/task_handlers/agent_event_emitter.rb](../lib/task_handlers/agent_event_emitter.rb) | — |
| [lib/task_handlers/agent_event_handler.rb](../lib/task_handlers/agent_event_handler.rb) | 203, 283 |
| [lib/task_handlers/agent_wakeup_handler.rb](../lib/task_handlers/agent_wakeup_handler.rb) | — |
| [lib/task_handlers/hindsight_memory_handler.rb](../lib/task_handlers/hindsight_memory_handler.rb) | — |
| [lib/task_handlers/web_search_handler.rb](../lib/task_handlers/web_search_handler.rb) | 115, 121, 140 |
| [lib/task_runner.rb](../lib/task_runner.rb) | 21, 22 |
| [lib/web_search.rb](../lib/web_search.rb) | 69, 75, 78 |
| [lib/web_search/provider.rb](../lib/web_search/provider.rb) | 64, 125 |
| [lib/web_search/public_fetch.rb](../lib/web_search/public_fetch.rb) | 82, 183 |
| [lib/web_search/research.rb](../lib/web_search/research.rb) | 129, 130, 132, 160, 184, 185, 195×2, 235, 247, 251, 257, 275, 283 |
| [models/background_task.rb](../models/background_task.rb) | — |
| [models/chat.rb](../models/chat.rb) | — |

## Replacement check

After the separation, a second TracePoint counted **all** Ruby calls defined on `Agent::Turn` across each new test process, with no receiver filter. At seed 41872, `test/harness_test.rb` entered `AgentV2::Harness#run` 35 times, and `test/agent_v2_harness_entry_test.rb` entered it once. Both processes recorded **zero** Turn calls. This narrower set of scenarios establishes independence on those journeys. It does not prove complete behavioral parity with the two older engines.

## Reproduction

Run at the baseline with the normal test dependencies. Save the snippet outside the repo as `/tmp/trace_turn.rb`. The process-local identities deliberately exclude explicit helper calls made directly by tests.

```ruby
active = {}.compare_by_identity
seen = {}
trace = TracePoint.new(:call, :return) do |ev|
  next unless defined?(AgentV2::Engine) && ev.defined_class == Agent::Turn && AgentV2::Engine === ev.self
  if ev.method_id == :run
    ev.event == :call ? active[ev.self] = true : active.delete(ev.self)
  end
  seen[ev.method_id] = true if ev.event == :call && active.key?(ev.self)
end
at_exit do
  trace.disable
  warn seen.keys.sort.inspect
end
trace.enable
```

```sh
TEST_AGENT_ENGINE=v2 bundle exec ruby -r/tmp/trace_turn.rb test/agent_v2_test.rb --seed 41872
TEST_AGENT_ENGINE=v2 bundle exec ruby -r/tmp/trace_turn.rb test/agent_test.rb --seed 41872
```

Take the set union of the printed method names. Enumerate public, protected and private instance methods defined directly on `Agent::Turn` with the inherited argument set to false. Compare `AgentV2::Engine.instance_method(name).owner` and group by `Agent::Turn.instance_method(name).source_location`. To recount literals, parse each indexed file with `Prism.parse_file`, walk `compact_child_nodes`, and count node types containing `regular_expression_node` or ending in `match_last_line_node`. Count physical lines with `File.readlines(file).size`.
