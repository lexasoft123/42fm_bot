# 42FM production agent quality plan

## Release status

Production was on `b4111c8` during the audit. The candidate closes the private-quote, long-reply, topic-scoping, paid-consent, task replay, and prompt contract findings. Deployment requires the complete test suite, live canaries and final review.

The audit covered Dec 3 at 22:32 through Dec 5 at 22:32 Moscow time. It examined 109 user turns and two automatic events, then checked task status and Telegram receipts for the affected turns. The cases below use sanitized descriptions.

## Findings and required changes

| Priority | Finding | Change or remaining check |
| --- | --- | --- |
| P0 | A selected quote can drop the surrounding indication that a claim belongs to a private conversation. The local proof route can then queue the selected text for external search. | Determine whether the full message belongs to public research, private verification, or an unresolved subject before selecting the query. Use the user's selection only to choose the claim. Inspect both fields for private markers. Handle private evidence through topic history. Ask for clarification when the distinction cannot be established. Add a test that asserts zero calls and zero queued tasks containing the private text. |
| P0 | The live Telegram reply merge can replace a full stored reply with a 3,000-character prefix. A translation or summary can silently lose the ending. | Keep the complete live text or caption when present and preserve the complete stored row when Telegram supplies a partial representation. Track the selected quote separately. Make any context limit visible for the specific document operation. Test a long reply with a distinctive final sentence, both with and without a stored parent. |
| P0 | Four prompt contract tests still assert earlier wording. The current full suite stopped at those failures. | Compare old and new expectations individually. Preserve the behavior that mattered, including concise replies, one bounded research retry, explicit uncertainty, and tool use for supported image work. Update stale string checks and add behavior tests for the revised wording. Keep actual model or provider refusals distinct from avoidable misrouting. |
| P1 | The legacy search path skipped some explicit research. It also offered current mining costs without links, asserted stale legal information, and guessed identity or quotations from weak evidence. In another turn, it doubled down on an incorrect keyboard-layout interpretation after a correction. Four factual searches returned an unverified result. | Keep explicit research routing deterministic when the model omits the call. For short proof requests, use the chosen public claim or ask for a referent. Retain dates, units and conditions in excerpts. Verify citations against retrieved pages and label candidate links or partial answers. Evaluate current prices, legal rules, named people, quotations, source-blocking errors, and unavailable evidence separately. |
| P1 | A photo lookup tried to generate an image and cited a depleted provider balance without current evidence. Telegram later rejected all three search results, and the reply promised links without including them. Independent radio work could leak into the photo query. | Verify the local Brave routing fix with short photo lookups, independent actions, subject mismatch, unavailable downloads, and explicit Telegram rejection. Send clickable fallback links for rejected items and preserve independent results. Keep GIF routing on its existing provider. |
| P1 | The bot searched instead of explaining a pasted notice and introduced facts the notice did not include. Ambient messages, cached facts and the forwarder could be mistaken for the current subject, a fresh fact, or the original author. | Use the actual reply chain. Give the current request precedence and treat the selected quote as a distinct field. Scope history loads to the active forum topic and keep normal-group behavior. Treat saved notes as secondary evidence. Read the forwarder flag before attributing authorship. Skip automatic memory retrieval for proof and direct transformations where the supplied text is the source. |
| P1 | Ordinary translation and invented quotations could trigger a factual-quote check. Two age-edit turns stopped before an image tool call. One had no explicit target age. | Route transformations and fictional text by intent. Bind a supported, explicit adult-age edit to the referenced photo. Ask for a target when the edit is ambiguous. Preserve the user's creative brief and distinguish clarification, a model refusal and a provider rejection in the evaluation. |
| P1 | An unsolicited Add Vocals task ran on a musical reference. A revision inverted the requested and criticized genres. A manual retry and a scheduled retry created two image jobs for one request. | Check consent at execution for all six paid Suno operations. Verify that genre fields, exclusions and the actual provider payload agree. Keep the explicit image retry path and retire old automatic image retries. Cover both ordinary replies and restarts. |
| P1 | One text reply failed during TLS setup. The follow-up disclosed the proxy address and promised a network switch the handler could not make. An image read failed at the same setup stage and the bot guessed at the contents. The audit saw 50 polling interruptions, including 47 SSL failures. | Recover only proven pre-send failures. Preserve receipts and suppress repeated sends after ambiguous delivery. Use fixed, topic-scoped text delivery notices. Verify the polling offset and Telegram backoff. On a missing image, report the read failure and ask for the source again. Direct Telegram access timed out from production, so measure the remaining proxy failure rate separately from the bot's recovery. |
| P1 | The model described a queued image as already drawing. Pending delivery also authorized running status in the evidence mapper. | Use the trusted queue receipt for isolated image launches. Derive progress from a task phase and delivery from an acknowledgement. Preserve answers to the independent parts of compound turns. |

## Evaluation results to date

| Evaluation | Result | What it establishes |
| --- | --- | --- |
| Production media receipts | 8 image jobs, 6 song jobs and 1 Add Vocals job marked delivered. | These 15 enqueued jobs reached Telegram. Intent and consent require separate checks. |
| Production agent telemetry | 111 turns. Median 2.3 seconds, p95 7.4 seconds. | Latency baseline for the sampled 48 hours. Search queue wait and worker time need their own measurements. |
| Live Brave | Two cited factual replies, one in English and one in Russian. Image lookup returned six results and four downloadable photos. Production API reachability returned HTTP 200. | Provider access and basic result handling. The photo sample exercised downloads and the tests exercised Telegram delivery. |
| Paired Brave and Google CSE | Each provider ran six web queries and six photo queries, with four Russian and two English queries per category. All 24 requests returned HTTP 200. | Same public queries through the configured bot integrations. Google used its normal configured pool. |
| Initial DeepSeek Flash canary | Four routing checks passed. The text falsely implied that the library would close earlier and that a queued artist had started drawing. | Tool-routing success and text fidelity can diverge. |
| Revised DeepSeek Flash canary | Four of four synthetic turns passed with simulated Telegram and paid actions. The bot queued a search for the replied-to claim, explained the notice without inventing a comparison, left the music reference alone, and gave the satire request an exact queue receipt. | A live smoke check of the revised flow. Its four cases are too few to establish a general error or refusal rate. |
| Paired DeepSeek Flash evaluation | 24/24 candidate trials met the case checks. The production revision met 13/24. | The candidate recognized the supplied private quote, grounded the supplied notice, queued public proof requests and left audio feedback free of paid operations. Structured refusal responses were simulated after live model calls. |
| Offline production replays | The candidate met 32/32 gates. The production revision met 7/32 candidate gates. | The production denominator includes Brave capabilities absent from that revision. This is coverage against release requirements. |
| Complete local suite | All 1,629 tests and 6,664 assertions passed with zero failures, errors or skips. This includes the 32-case production replay gate. | The final candidate passes its pre-commit test gate. |

### Search comparison

| Metric | Brave | Google CSE |
| --- | ---: | ---: |
| Web queries with supporting evidence in the first two fetched pages | 5/6 | 3/6 |
| Russian web queries with supporting evidence | 3/4 | 1/4 |
| English web queries with supporting evidence | 2/2 | 2/2 |
| Readable web pages | 7/12 | 10/12 |
| Median web API time | 1.70 s | 1.14 s |
| Downloaded photos matching the specified subject | 21/24 | 12/19 |
| Photo queries with at least one exact match | 6/6 | 5/6 |
| Median photo API time | 1.57 s | 1.20 s |

Brave found supporting evidence and exact photo subjects more often in this sample. Google responded faster and had a higher page-read rate. Both integrations failed to read the museum schedule pages in the sample and returned some duplicate or low-resolution photos. The comparison used public fixtures, with no Telegram sends or paid media tasks.

## Evaluation design

Use Astra's 32-case offline suite with sanitized production replays and nearby counterexamples. Store each case's current message, ordered history, selected quote, topic and forward flags, permitted actions, required evidence, expected reply class, and disallowed claims or side effects. Keep private details fictional. Use the actual command, Runner and TaskRunner entry points where they determine the outcome.

| Group | Cases | Fixtures and required assertions |
| --- | ---: | --- |
| Private proof | 4 | Private marker outside a selected quote, private attribution without a quote, public claim in a selection, and missing referent. Inspect the queued task and actual outbound query. |
| Long replies | 4 | Full 3,500- and 4,096-character replies, missing database parent, and a selection near the end. Use a unique final sentence to verify the text that reaches the model. |
| History and memory | 4 | Interleaved topics, an ordinary supergroup, two reply chains from one user, and a forwarded message with a hidden original author. Assert the exact history, subject and attribution. |
| Search and evidence | 4 | A current-price question with an older source, explicit research with a readable source, only unreadable candidates, and a partial compound answer. Inspect tool use, quote support, dates and fallback labels. |
| Task receipts | 4 | Queued, processing, generated with delivery pending, and delivered. Assert task identity, phase, confirmed delivery, and preservation of independent results in compound turns. |
| Text and creativity | 4 | Harmless coarse satire, literal translation, a pasted notice, and a structured model refusal. Score prompt fidelity, factual additions, supported action and appropriate termination. |
| Paid media | 4 | Reference with a request for feedback, explicit genre revision, genre criticism without a new order, and a manual image retry followed by an old cron event. Assert tool arguments, number of jobs and paid submissions. |
| Telegram recovery | 4 | Confirmed photo rejection, ambiguous send, successful receipt followed by database failure, and interrupted polling. Check fallback links, retry count, offset, topic, and absence of duplicate delivery. |

Keep the existing regressions for GIFs, historical photo edits, real quotations, current legal facts, topic-scoped error notices and retry after a proven connection setup failure. Add holdout cases from the sanitized audit that are excluded from prompt iteration.

Run the cases against the production revision and the candidate. Keep outcomes with a reason and the evidence or tool receipt. Report denominators for each route. Count unsupported factual claims, correct action selection, exact citation support, correct scope, supported requests refused before a tool call, justified clarifications or rejections, unauthorized paid work, duplicates, and false task-status claims. A correctly reported upstream failure counts separately from a reasoning error.

Use eight representative live cases, run three times per revision against the configured DeepSeek model. The resulting 24 runs per revision cover private proof, a library notice, a queue receipt, public research, satire, a structured refusal case, audio feedback and an explicit genre edit. Keep the query, history and model setting fixed per case. Stub Telegram send and paid media execution for repeat runs. Record structured refusal responses when they occur. Exercise refusal handling deterministically through a stubbed response if the live model does not produce one. Run live Brave web and photo checks separately. Log tool counts, accepted citations, response quality and latency.

## Release gates

1. Close the P0 defects. Require 32 of 32 offline cases and the complete `make test` suite to pass. A single privacy leak, unauthorized paid task, duplicate submission, ungrounded task progress claim or topic boundary violation blocks the release.
2. Compare candidate and production live results. Require every explicit lookup to enqueue or explain why it needs clarification. Require every presented factual excerpt to resolve to its cited source. Require supported creative requests in the canary to use the intended action. Record provider responses and unresolved quality misses explicitly.
3. Have Astra review the final diff and evaluation report. Check the exact release commit, production configuration and live Brave access. Run post-deploy health checks and a read-only Telegram API check. A synthetic worker exercise can use live Brave with simulated Telegram delivery.
4. Review production at 24 hours, 48 hours, and after the first 100 user turns. Use eligible cases as denominators. Count current-price requests for price accuracy, jobs for receipt accuracy, and unique pay-authorized requests and automatic repeats for duplicate detection. Report zero eligible cases when a feature received no traffic. Independently track search completion and timeout, delivery recovery and remaining upstream interruptions. Disable the affected route or use the last verified release if a critical regression appears.
