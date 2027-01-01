# Legion LLM Changelog

## [0.16.113] - 2027-01-01

### Fixed
- Bind answer caching and final Canonical input evidence to the executing Router attempt. Keep replay provenance separate from current execution accounting.
- Preserve authoritative revision evidence across provider families and remove unscoped service calibration reads.
- Record request-local inference lifecycle outcomes without treating preflight or replay as provider submission.
- Exercise the provider payload renderer and the isolated Apollo connection in the integration suite across supported gem versions.

## [0.16.111] - 2026-12-27

### Fixed
- Report malformed tool-result probes through the native exception handler at warning level. Preserve the shared diagnostic interval and text fallback without retaining parser input, cause or backtrace in the diagnostic.
- Report optional identity loading and provider timing failures at warning level using diagnostics without dependency paths or provider metadata.
- Build the test SQLite extension from source on Ruby 4.1 previews so it uses the active interpreter's ABI.
- Finish accepted tool-audit futures before resetting per-example settings in the test suite, preserving asynchronous production delivery.
- Exercise warning diagnostics through the real parser and logging event writer, and audit draining through real futures.

## [0.16.110] - 2026-12-26

### Fixed
- Load logging before guarded identity requires so cold-worker rescue does not crash.

## [0.16.109] - 2026-12-26

### Fixed
- Adopt keyword caller contracts for GAIA BondRegistry partner checks and AuditObserver event processing.

## [0.16.108] - 2026-12-26

### Fixed
- Demote expected structured-tool-result probe failures to a deduplicated debug message without payload or filesystem-path leakage.

## [0.16.107] - 2026-12-25

### Added
- Allow approved exact local provider instances to bypass the process-wide session token gate while retaining input limits, paid-provider gates, and all usage accounting.

### Fixed
- Replace the vulnerable `pdf-reader` runtime dependency with bounded Poppler `pdftotext` extraction for native PDF file reads.

## [0.16.106] - 2026-12-24

### Fixed
- Keep approved GAIA notes on the original question when a delta restores an intact exchange or echoes confirmed replies. Count them in the routing budget and recheck permission at dispatch. Keep the original parent across repeated and interrupted replies without a second delivery credit.

## [0.16.105] - 2026-12-24

### Fixed
- Preserve the last delivered answer when writing a replacement fails. Keep the interrupted attempt in the raw journal and exclude it from visible history and replay matching, so a later identical question stays a separate turn.

## [0.16.104] - 2026-12-24

### Fixed
- Report invalid history calls and malformed tool JSON as warnings through the existing exception handler. Keep their text fallback.
- Keep separate Ledger executions when a direct client reuses its conversation ID as its request ID. Retain the supplied reference on the response and events and reuse the same exchange during each execution.

## [0.16.103] - 2026-12-24

### Fixed
- Preserve separate human submissions, linked tool calls and their final answers when compacting or replaying history. Keep long questions and replies out of tool-result summarization.
- Forward explicit native thinking settings through both HTTP registrations and the daemon client. Preserve omitted values and keep response disclosure separate.
- Count a completed MCP result once when replaying tool history through Responses or Messages. Keep the full client and audit receipt while routing and sending the bounded tool message.
- Keep failed tool results intact for clients and the conversation journal. The logging preview limit applies only to diagnostic text.

## [0.16.102] - 2026-12-24

### Fixed
- Reuse the Rack completion reader for confirmed ordinary answers with applied guidance. Exclude failed writes, deleted messages, earlier narration and progress from plain-answer comparisons.
- Let the host check one bounded rendering from a linked replay against its original delivery receipt. The rendering is a comparison candidate only.

## [0.16.101] - 2026-12-24

### Fixed
- Skip tool triggers and sticky runner selection when a request explicitly disables tools. A disabled turn no longer advertises matching names or makes those matches available on a later turn. A prior eligible selection retains its original lifetime.

## [0.16.100] - 2026-12-24

### Fixed
- Use the complete request registry to assign the same tool names as Legion MCP 0.9.9. Keep distinct long and normalized names through deferred selection, named choices and provider rendering.
- Dispatch a registered remote tool to its original server and name. Reject a removed or reassigned registration before calling the remote client.

## [0.16.99] - 2026-12-24

### Fixed
- Recognize search counts in tool previews by checking the last digit before the label. Preserve both single and multiple matches in unnamed search results.

## [0.16.98] - 2026-12-24

### Fixed
- Preserve verified dialogue and its turn notes when a question mentions agreement or disagreement. Curator now requires a closing human acknowledgment and a concluding reply before folding an exchange.
- Keep unfinished tool exchanges and pending approval messages in their original roles. Existing access checks continue to govern replay of earlier turn notes.

## [0.16.97] - 2026-12-24

### Fixed
- Preserve server tool order in Ledger when separate provider rounds reuse the same call ID. Re-delivery of the same audit keeps its original position.
- Keep verified recent dialogue available to GAIA when a Chat or Responses follow-up begins with system or developer instructions. Preserve caller messages and the existing tool and delivery checks.

## [0.16.96] - 2026-12-24

### Fixed
- Forward the submitted or generated request ID through both synchronous native chat routes.
- Use the same conversation on service tool events as the response, prompt and usage record. Keep service calls out of the conversational history.
- Preserve the HTTP request ID in prompt, usage and tool events, their message context and the transport header. The existing exception for a client ID equal to its conversation ID still applies.
- Upgrade Ledger consumers first to recognize matching exchange IDs on each HTTP execution. Prompt, usage, tool and failure publications share that exchange and keep it when the same event is redelivered. The Ruby client’s logical turn can still span several requests.

## [0.16.95] - 2026-12-24

### Fixed
- Keep retained dialogue in its canonical message roles and preserve the stable system prefix on follow-ups. Reconcile echoed exchanges with the matching delivery so retries and tool continuations do not charge or replay the same content twice.
- Exclude transient progress from saved answers. Preserve distinct requests with identical text and keep tool results with the attempt that generated them.

## [0.16.94] - 2026-12-24

### Fixed
- Use one conversation ID for the prompt audit, metering record and response of a single service call. Preserve explicit conversation IDs and the existing history policy.

## [0.16.93] - 2026-12-24

### Fixed
- Measure the text and tools submitted on the final inference round. Count retained history and retrieval once, clear the previous tool counts on provider failover and reconcile the prompt audit and metering records once. Preserve reported provider usage.
- Respect the configured JSON tool preview length. Send the complete active result when preservation is enabled and the selected context can hold it. Report an error before continuation when the requested preview cannot fit.

## [0.16.92] - 2026-12-24

### Fixed
- Explicitly initialize the rendered value when a reply has no renderer. Existing delivery conditions are unchanged.
- Let GAIA check the text of a confirmed, requested draft during delivery. This lets the receiving extension distinguish a later quotation of the answer from an independent reaction after a restart. Text stays out of the receipt. Incomplete, failed or omitted drafts provide no callback.

## [0.16.91] - 2026-12-24

### Fixed
- Report the final provider's measured token and cache counts to structured callers that request metadata. Distinguish missing counters from zero and include the requested and effective generation ceilings when present.
- Read the conversation binding separately for each history item. Preserve retry and tool history when an item has no binding.

## [0.16.90] - 2026-12-24

### Changed
- Let structured callers opt into provider usage and finish information. Preserve the existing result shape for ordinary calls.
- Explain GAIA admission and show which standing and turn guidance reached the canonical dispatch. Keep the original human input, tool result grouping and completion receipts intact.

### Fixed
- Keep the established bond profile on a verified retry without crediting a second delivery. Preserve the current suggestion across a matching tool handoff and deduplicate the same submission in later conversation history.
- On a cold start, offer one earlier human input only when GAIA can verify it in the same scope. Reject sidechain and commentary rows consistently on admission and replay.
- Keep complete server tool results in the client response and history. Apply the existing dispatch text limit to subsequent provider calls and distinguish long names with a stable suffix.
- Separate prepared work requested for this turn from prior context, keeping its content and provenance distinct.
- Apply the configured server call budget across all tool rounds. Check for a client disconnect before continuing when the server supplies that signal.
- Include turn guidance in the actual context size while keeping the original client workload for preferred model ranges.
- Bound earlier tool results on the next dispatch, including a full client replay. Reuse completed server actions only when the original question, calls, results and answer match. Avoid duplicating results in the system prompt.
- Preserve active structured results when the complete continuation fits the lane. Use marked previews on overflow and keep the existing character limit available for strict dispatch.
- Confirm requested work only when the provider and client both receive the complete draft. Keep the pending draft available through matching client tool returns and omit superseded retries.
- Recognize verified streamed progress during a full response replay without treating the progress text as human input.

## [0.16.89] - 2026-12-23

### Changed
- Separate the conversation's GAIA profile from guidance for one admitted turn. Carry the turn note on a canonical dispatch copy through retries and correlated tools. Preserve the original request and attribute delivery only for guidance that reached the provider.
- Link a historical note to its original conversation entry. Withhold it after removal, replacement, loss of authorization or ambiguous replay. Keep notes out of client-authored text, tool records and public history.

### Fixed
- Allow earlier turns to be curated when the configured recent window preserves only the current turn.
- Preserve each completed server tool call and its result together in conversation history. Streaming and synchronous retries retain one copy, and the next turn can use that result without running the tool again.
- Checkpoint only complete tool rounds. If a batch stops partway through, keep earlier completed rounds without recording unmatched calls.

## [0.16.88] - 2026-12-23

### Fixed
- Restore the enclosing request, conversation, exchange and chain IDs after a tool runs its own inference. Preserve the outer pipeline state on completion and on routing failures, including streaming preflight.

## [0.16.87] - 2026-12-23

### Fixed
- Send an explicitly supplied daemon inference credential in the HTTP Authorization header. Keep the credential out of the request body and conversation history. Calls without a credential continue to use the existing connection.
- Preserve the request ID and reply reference through authenticated CLI turns. Continue to omit the optional response ID when an older daemon returns none.

## [0.16.86] - 2026-12-23

### Fixed
- Carry an owner-scoped GAIA clarification only when it matches the selected question for this conversation and advisory. Keep existing fixed prompts available.
- Restore the canonical server tool progress stream for Plexus across Messages, Responses and Chat Completions. A progress update is tied to the executing tool and never changes the final reply or usage accounting.
- Keep verified dialogue available after replaying progress updates. Separate the final answer from reviewer status text and preserve issuer, project and tenant boundaries.
- Mount transcription, translation and speech at their documented audio routes. Keep the older repeated path segments available.
- List available inference lanes with the same policy and capability checks as the router. Scope Plexus history by caller and conversation and share comparison state only within one provider reply.
- Require lex-llm 0.8.14 or newer for canonical progress chunks.

## [0.16.85] - 2026-12-22

### Fixed
- Give GAIA bounded context from admitted prompts and their delivered answers after ordinary requests and verified client or server tool calls. Exclude tool payloads, narration and incomplete replies. Only the current human turn adds an observation.
- Use distinct reply IDs for verified tool continuations and repeated thread labels. Log admission outcomes and request, conversation and exchange IDs lazily for compatibility with older loggers.
- Recover the verified final answer from narrated Responses streams and legacy Messages history when intermediate tool rows are absent. Reject altered text or separators.
- Treat an exact `*` extension filter as an unfiltered tool inventory. Preserve deferred and substring filters.
- Use the caller’s input and reserved output for preferred routing ranges. Keep the complete prompt and tool results in hard context checks.

## [0.16.84] - 2026-12-22

### Fixed
- Replay Responses function calls, tool results and completed MCP history through one canonical converter on both HTTP registrations. Keep parallel IDs and assistant text together.
- Preserve inline images and ordered text in the legacy Chat and Messages routes, including images in tool results. Retain cache annotations on supported blocks and keep media outside human observations.

## [0.16.83] - 2026-12-22

### Fixed
- Preserve native daemon instance pins, tier hints, attempt limits, history mode and output schemas. Reject conflicting controls and unsupported streaming before sending a request.
- Limit general knowledge on client requests to global entries. Never apply the daemon’s private Apollo identity to an HTTP conversation or load an archive from an untrusted thread tag.
- Recheck tool-only advisory authorization before submission and remove withdrawn selections and suppression hints without issuing a prompt receipt.

## [0.16.82] - 2026-12-22

### Fixed
- Match human delivery to the exact final assistant text, completion reason and completed Rack write. Recognize exact rendered server-tool transcripts on replay through a scoped signature without copying their text into history.
- Project completed Responses tools as server results on both registrations. Label streamed replies and server receipts with the submitted model, including after a lane change.
- Keep developer and system instructions in order on Chat Completions. Reject unknown roles before model submission or human observation.
- Reject incomplete structured responses before parsing JSON, including on corrective requests. Preserve the valid result shape and withhold partial content.

## [0.16.81] - 2026-12-22

### Fixed
- Forward single and batch embedding usage blocks through the Ruby helper.
- Retain a required tool choice across provider retries until the first completed server call. Let the provider answer after that receipt.
- Respect required, named and disabled tool choices in both HTTP route registrations and Ruby calls. Reject unsolicited actions when tools are disabled, preserve literal examples as text and keep the final usage trailer after a truncated delta.
- Reserve and submit the same JSON schema envelope for Ruby and HTTP requests while retaining the existing Ruby request member.

## [0.16.80] - 2026-12-22

### Fixed
- Use the measured embedding total once for the batch. Link HTTP audit and metering records to the same execution, retain retry and cache evidence and meter ordinary Ruby batches once.
- Report a canonical error reply as a failed outcome without losing measured usage or changing the original provider submission record.

## [0.16.79] - 2026-12-22

### Fixed
- Reconcile a partially streamed answer with the confirmed final text after a server tool completes. Suppress contradictory success events, duplicate terminals and later writes to a disconnected client.
- Preserve the order and boundaries of Messages thinking, signatures, text and tool blocks on both route registrations. Send client arguments once and keep completed and failed server results distinct from pending work.

## [0.16.78] - 2026-12-22

### Fixed
- Resolve string and object conversation IDs to the same scoped Responses history.
- Exclude deleted conversation items and their curated summaries from reads and provider history. Refuse later writes and inference against a deleted conversation within the same owner scope.
- Bind a new question after regeneration to the latest verified reply, retaining replay protection for stale or unrelated alternatives.

## [0.16.77] - 2026-12-22

### Fixed
- Associate completed server tools with actual execution receipts. Reused IDs in later rounds can identify independent client work. Reject duplicate IDs in one round and withhold actions from incomplete provider output.
- Stop delivery on failed tool callbacks and observers, preserving the original exception, completed work and audit records without retrying an action.

## [0.16.76] - 2026-12-22

### Fixed
- Validate input encoding before dispatch, preserve complete Unicode characters in binary-tagged UTF-8 and use the same task prefixes for dispatch and result identity.
- Validate vector width against the selected offering. Reject cached aggregates with different chunk counts and separate provider-selected widths from explicit dimensions.
- Pass requested dimensions and complete ordered batches through both OpenAI-compatible embedding routes.
- Honor all five routing headers for embeddings and keep omitted models independent from chat defaults.
- Reject unsupported token ID arrays and invalid encoding formats before dispatch. Correct base64 embeddings to little-endian float32 while retaining the original numeric array format.

## [0.16.75] - 2026-12-22

### Fixed
- Propagate the original stream consumer exception without retrying it on a different provider. Preserve ordinary provider failover and release the acquired lease on every exit.
- Keep measured fleet usage when the consumer stops reading and forward explicit no-tools choices from DaemonClient.

## [0.16.74] - 2026-12-22

### Fixed
- Forward Ruby chat blocks to the canonical streaming operation. A streaming request without a block returns the terminal response from a single stream.
- Use one Ruby request builder for sampling values, schema, token limits and caller constraints. Preserve an explicit provider when the model is automatic and keep single message hashes structured.
- Use provider-reported cost only for a single submission. Keep per-submission estimates for retries.

## [0.16.73] - 2026-12-22

### Fixed
- Reconcile reported token counters separately for every submitted provider operation. Count repeated cumulative updates once and distinguish missing measurements from zero.
- Join prompt audit and metering to the last submitted instance, tier and dispatch path. Keep complete execution totals and per-submission measurements available without assigning another provider's work to the terminal model.

## [0.16.72] - 2026-12-22

### Fixed
- Reserve the injected system prompt during selection. Before each direct or fleet submission, check the canonical messages, selected tool definitions and original output reservation against the selected context window.
- Honor explicit no-tools requests and omit optional tool definitions without positive capability evidence.
- Continue retries from completed server calls, preserving their results, identifiers and execution limits across providers. Drop provider-specific reasoning on transfer.

## [0.16.71] - 2026-12-22

### Fixed
- Preserve the normal Chat, Responses and Messages correlation IDs when GAIA is absent, disabled or declines a human turn. Give admitted human replies a separate server reference without changing execution accounting.
- Continue ordinary inference when optional turn observation encounters an I/O error. Do not credit a response to a turn the host did not admit.

## [0.16.70] - 2026-12-22

### Fixed
- Check for a conflict only after a verified human turn receives current GAIA guidance. Use the scoped principal, applied source IDs and measured output, keeping raw text out of conflict diagnostics.
- Recognize a genuine follow-up after a retried or regenerated answer. Require the matching question and generated answer before admitting a new turn without a submission ID.

## [0.16.69] - 2026-12-22

### Fixed
- Apply all five trusted routing headers before provider selection across native inference, Chat Completions, Responses and Messages. Validate the attempt limit and return routing errors before opening streams in either API registration.
- Carry declared output limits, sampling, stop sequences and response schemas into the canonical request. Enforce the same body model hint policy across the compatibility APIs and preserve explicit native controls.
- Forward supported generation options from DaemonClient when supplied. Update the Ruby examples to use the chat response and routing fields.

## [0.16.68] - 2026-12-22

### Fixed
- Check unbuffered tool fragments against client functions available to the active provider round. A provider's client label alone cannot expose an executable server call.
- Preserve server results and errors in canonical debug streams without interrupting the next provider round.

## [0.16.67] - 2026-12-22

### Fixed
- Reserve actionable tool calls for pending client work. Native inference and Chat Completions keep completed server calls and their results visible without asking the client to run them again.
- Report a pending client handoff even if the provider returned an ordinary end-of-turn reason. Render native streamed text blocks as text.
- Keep the native client ownership and pending status on each requested function. Accept the returned function shape in both native replay paths. DaemonClient preserves explicit handoff decisions and the response ID and accepts optional request and reply references.

## [0.16.66] - 2026-12-22

### Fixed
- Record rejected requests separately from provider failures. Emit the final audit and metering outcome once per execution, omit unknown usage and keep rejected input out of the events.
- End writable Anthropic Messages streams with a typed error if the provider fails after HTTP headers have been sent. Leave disconnected streams closed.
- Ignore regenerated submissions for GAIA learning. Recognize initial native turns without per-turn IDs and preserve the legacy Chat Completions translator's spacing between text blocks.

### Migration
- The two route-level Chat Completions `gaia_ingest` helpers have been removed. Submit the request normally through the canonical inference API. The executor handles eligible user input once. `llm_chat` continues to accept both positional and keyword messages.

## [0.16.65] - 2026-12-22

### Fixed
- Keep separate Ledger records when an HTTP client uses the conversation ID as the request ID. Use one execution reference for the prompt, meter, tools and fleet while preserving the original request and reply IDs on the client connection.
- Apply the same delivery check to every approved GAIA notice, including changes in behavior. Only the exact approved final line earns credit.

## [0.16.64] - 2026-12-22

### Fixed
- Count an optional GAIA introduction, clarification or milestone only when the approved wording appears in the delivered assistant reply. Verify the final text in JSON and streamed replies across native inference, Chat Completions, Responses and Anthropic Messages.
- Leave structured output requests unchanged. Keep the visibility check internal and send only matching adjustment IDs after the server completes the response.

## [0.16.63] - 2026-12-22

### Fixed
- Use the server-resolved human principal and the current user message for GAIA observations across native inference, Chat Completions, Responses and Anthropic Messages. Keep separate principals' conversation histories apart when their client IDs match.
- Include selected GAIA guidance in the input budget and provider request. Recheck it before dispatch and delivery. Keep it out of response metadata and prevent guided replies from entering shared knowledge.
- Report which guidance reached a completed assistant reply only after the server finishes writing it. Return the response ID in native JSON and streaming replies for follow-up correlation.

## [0.16.62] - 2026-12-21

### Fixed
- Reject embedding inputs before dispatch when context headroom rounds the available byte budget down to zero. Account for the task prefix before accepting a one-byte input.

## [0.16.61] - 2026-12-21

### Fixed
- Send the message, system instructions, tools, caller and generation options through one canonical chat request in `llm_chat`. Accept positional and keyword messages, return the response directly and propagate the original failure.
- Let errors from the service status check reach the caller of `llm_connected?`. A stopped service still returns false.
- Bound each embedding input by the selected model's context, including task prefixes and UTF-8 text. Preserve all input across chunk boundaries and keep one result per item in mixed batches.
- Report zero generated output tokens in embedding routing requirements.

## [0.16.41] - 2026-12-08

### Fixed
- Reconcile full, suffix, mixed, compacted, and reordered client histories against a lifetime occurrence journal before appending. Preserve repeated messages, canonical tool identities, and the existing text-only storage projection. Fixes #214.
- Commit compaction and archival projections without losing concurrent messages or internal records. Retry uncertain acknowledgments with frozen payloads and coverage; publish confirmation interruption-safely and finish local cleanup before bookkeeping. Fixes #207.
- Fence delayed curation by conversation generation and substitute summaries only by source UUID. Preserve parent/group ordering, branch identity, tombstone visibility, and active records under LRU pressure.
- Pin sticky and skill-state readers through reset/recreation. Reuse the active lease for same-record nested reads/appends, defer their LRU bookkeeping, and reject nested maintenance while allowing child-conversation writes.
- Isolate escaping failures at the optional archive backend boundary without suppressing owner invariants or acknowledgment-parser defects. Keep optional curation admission failures nonfatal after the provider response and conversation turn have been stored.
- Default native and public Ruby delivery to replay for full-history callers such as `legion chat` and Kai. Preserve every explicit delta, including repeated system/user and multi-user turns, without leaking delivery intent into provider parameters.
- Keep requests moving behind another request's maintenance owner using an immutable read-only view, without repeating optional LLM summarization. Move alignment outside the payload monitor and accelerate changed-prefix/sparse replay without changing deterministic matching.
- Continue independent compaction while an archive is unconfirmed or disabled. Confirm only the original frozen coverage without resurrecting superseded retained rows or dropping unarchived/current messages.
- Combine dispatch enrichment with caller instructions in one leading system message without flattening annotated/media blocks or mutating caller input; unsupported provider shapes remain explicit errors. Correct the legacy Anthropic tool-definition lookup exposed by compatibility coverage.
- Add replay, snapshot, lifecycle, interruption, and real SQLite regression coverage across Chat Completions, Responses, Messages, namespaced native inference, and public Ruby calls in synchronous and streaming modes. Existing live E2Es remain unchanged.
- Render namespaced native streaming text/thinking from canonical chunk deltas instead of leaking chunk inspection strings. Keep thinking opt-in and separate from response text.
- Translate namespaced native tool-history envelopes and JSON arguments at ingress, so client tool results can resume inference and replay without duplicating prior calls.
- Serialize canonical tool calls when listing or retrieving conversation items after client-tool continuation, preserving tool IDs and arguments instead of returning HTTP 500.
- Make embedding availability use the Router's live eligibility rules rather than catalog presence. Gaia/Apollo optional work now skips policy-denied, unavailable, unsupported, or weight-disabled embedding lanes without rejection warnings; explicit embedding requests still enforce model policy. Share request construction with the embedding call owner and keep Inventory discovery independent of inference.

### Added
- Emit readable `stripped N characters` summaries for curation, compaction, and dispatch trimming, plus completed background-curation snapshots. Count net text characters, including canonical and symbol/string-keyed text blocks, rather than bytes, object inspection, or token estimates; retain action/correlation fields and avoid content dumps or false completion events for discarded work.

## [0.16.40] - 2026-12-04

### Fixed
- Preserve HTTP 424 for unpinned requests when every eligible published candidate conclusively lacks the required operation or capability, even while unrelated publications initialize. Keep explicit-pin completeness checks and genuinely unknown candidate behavior intact. Add real-registry and synchronous/streaming API regressions across all three client dialects. Fixes #233.

## [0.16.39] - 2026-12-04

### Fixed
- Preserve settled unpinned routing rejections when unrelated publications are initializing: known context failures remain HTTP 400 and consumed targets remain service-unavailable failures instead of becoming retryable startup errors. Keep pinned publication, cold-catalog, and genuinely unknown candidate behavior unchanged. Add router and synchronous/streaming API regressions across all three client dialects. Refs #233.

## [0.16.38] - 2026-11-22

### Fixed
- Declare the built-in `legion_list_special_tools` argument object closed, matching its zero-argument handler. This prevents forced inventory streams from stalling after the tool name and lets the MCP SDK reject unexpected arguments before execution. Preserve caller-owned open schemas and other built-in arguments; cover all three client formats, synchronous/streaming injection, and native direct/signed-fleet serialization. Fixes #232.

## [0.16.37] - 2026-11-20

### Fixed
- Classify routing rejections within the request's pinned provider, instance, model, and tier scope. Unrelated unknown, unavailable, or initializing inventory no longer turns settled context, policy, or capability failures into retryable errors. Preserve relevant initializing publications when their model or tier is not yet known, keep global diagnostic counts, and retain the original requested context reservation.
- Preserve Chat Completions `reasoning_effort` through canonical request parsing, JSON transport, inference construction, and provider dispatch. The shared canonical contract validates supported efforts without inventing a budget; invalid caller values receive HTTP 400 before execution instead of being silently ignored.

### Changed
- Require `lex-llm >= 0.8.10` for canonical fleet control rehydration and shared streaming terminal preservation. CI and security checks use the same immutable companion commit until that release is published.

## [0.16.36] - 2026-11-20

### Fixed
- Bound each canonical provider dispatch by the selected lane's published native output ceiling when known, while preserving the original client/configured allowance and Router context reservation. Recompute the effective ceiling for every retry and tool round, carry it unchanged through direct and signed fleet execution, and record requested/effective limits with their Inventory evidence and attempt identity in the execution timeline. Unknown evidence preserves the requested allowance; token-limited responses remain incomplete.

## [0.16.35] - 2026-11-20

### Fixed
- Render the selected embedding model in `/v1/embeddings` responses and prompt audit events, matching routing headers for single inputs and batches. Consume the canonical embedding result artifact instead of echoing an auto-routing alias or accepting bare vectors without attribution. Add route-level regressions covering model identity across the response body, headers, and audit.

## [0.16.34] - 2026-11-19

### Fixed
- Reuse framework tool-registry views across discovery, trigger matching, sticky state, GAIA hints, and tool injection. Invalidate the view across MCP client discovery, including partial failures, so published tools and schema updates reach native injection on the same request. Reuse the framework's deferred filters and index matches by tool name, avoiding repeated per-step entry copies, schema hashing, and linear always-loaded membership scans. Preserve tool ordering, caps, metadata, and execution ownership; new requests observe registry updates while live inventory tools and execution-time lookups remain live. Replace affected registry doubles with real registered fixtures and cover all three client formats in synchronous and streaming execution. Fixes #221.
- Drain accepted background work before test fixtures reset settings and mocks, preventing asynchronous curation from racing settings-loader initialization in later examples.

## [0.16.33] - 2026-11-19

### Fixed
- Retain complete conversation history when Apollo archival fails or returns a malformed, unknown, or async-only acknowledgment. Accept confirmed local/direct persistence and existing-content deduplication; mixed facade results must contain a confirmed persisted child. Apply the same check to all archive paths and log unconfirmed outcomes without archive content. Add real SQLite failure/persistence coverage and all three client formats in synchronous and streaming execution. Fixes #192.

## [0.16.32] - 2026-11-19

### Fixed
- Normalize Apollo RAG result envelopes, deduplicate general and conversation-history facts, and enforce one combined strategy limit, including smaller GAIA context limits. Preserve retrieval order and metadata; filter excluded sources before deduplication and limiting. Empty fallbacks no longer raise, failed retrievals cannot inject stale entries, and skipped history lookups do not manufacture successful retrievals. Cover actual provider-bound canonical messages across all three client formats in synchronous and streaming execution. Fixes #195.

## [0.16.31] - 2026-11-19

### Fixed
- Serialize Responses SSE payloads with lossless JSON Unicode escapes so clients can record raw HTTP byte buffers without ASCII-8BIT-to-UTF-8 errors. Preserve complete MCP arguments/results, following assistant text, and streaming errors through the current and legacy Responses renderers. Add in-process regressions for real MCP execution, buffered/unbuffered streaming, emoji, combining characters, and literal escape sequences. Refs #224.

## [0.16.30] - 2026-11-19

### Fixed
- Correct the 64k default `llm.max_output_tokens` allowance to 64,000 tokens instead of 65,536, avoiding default-budget rejection on Bedrock models with a 64,000-token output ceiling. Preserve explicit client limits and operator overrides. Cover the registered default through synchronous and streaming client routing, canonical dispatch, and provider rendering. Refs #225.

## [0.16.29] - 2026-11-19

### Changed
- Raise the default `llm.max_output_tokens` allowance from 16,384 to 65,536 tokens. Explicit client limits and operator-configured defaults retain precedence. Refs #225.

## [0.16.28] - 2026-11-19

### Fixed
- Remove the custom settings resolver and read wrappers introduced during #229 cleanup. Core consumers read the boot-merged `Legion::Settings[:llm]` tree directly; routing continues to use its immutable request snapshot. Register type and range validation through the settings framework, preserving explicit false, zero and nil values instead of silently replacing invalid configuration. Fixes #229.
- Preserve queued tool audits and metering data when resource limits are invalid. Keep mutable executor locks in runtime state, propagate programming errors, and report background admission exceptions at WARN.
- Exercise the real settings reset, default registration and validation lifecycle in RSpec instead of overriding the dependency's reset method. Correct partial-configuration fixtures without weakening behavior assertions, and drain asynchronous capture/curation before assertions and fixture teardown.

## [0.16.27] - 2026-11-19

### Fixed
- Bound the shared inference executor through validated `llm.background.workers`, `max_queue` and `shutdown_timeout` settings (defaults: 4 workers, 64 queued jobs, 5 seconds). Saturation explicitly logs and rejects optional capture, reflection and shadow work without executing it on the submitting thread. Fixes #222 and #191, which track the same unbounded pool.
- Coalesce curation by conversation, retaining only the latest pending job per admitted conversation. Rejected curation retains raw history for future use. Expose queue length, capacity, keyed jobs and rejection/coalescing counts through `Inference::Background.stats`.
- Keep prompt audit and metering outside optional-work admission, avoid nested capture submission, and drain accepted jobs before disconnecting providers on shutdown. A timed-out drain is logged and keeps accepted work alive; restart waits for the previous pool to terminate.

## [0.16.26] - 2026-11-19

### Fixed
- Make registered settings the owner of runtime timeouts, curation/compression budgets, storage paths, cache timing, retention caps, quality/reflection policy, moderation/upload limits, native helper limits, diagnostic clipping and shadow sampling. Remove duplicate inline defaults while preserving request-owned routing snapshots and explicit overrides. Fixes #229.
- Missing knowledge-capture, RAG-blocking and external skill-discovery flags now inherit their disabled registered defaults. Partial curation settings inherit the registered 120,000-token context target and 10,000-character tool-result threshold; prompt caching inherits its registered enabled default. Embedding cache TTL inherits its own 86,400-second policy, not the generic cache TTL.
- Validate newly configurable resource bounds, preserve valid zero values, and reject malformed settings. Resolve native chat pool size on first use; both file dialects, uploads and batch output share `llm.files.storage_path`. Existing upload environment overrides remain supported by the settings defaults. See the runtime settings reference for units and reload behavior.

## [0.16.25] - 2026-11-19

### Fixed
- Centralize estimated model rates in `llm.pricing` and the unknown-model policy in `llm.metering.unknown_model_price`. Estimation, recording and shadow evaluation now honor the same overrides and resolver. Unknown-model recording now shares the estimator's configurable 1/3 USD-per-million input/output defaults instead of a separate 5/15 fallback. Fixes #228.

## [0.16.24] - 2026-11-19

### Fixed
- Reject vector-store file batches exceeding `llm.vector_store.batch_max_files` before creating or processing a batch, instead of silently dropping files after the first 20 unique IDs. Accepted batches retain every unique ID and accurate counts. Fixes #227.

## [0.16.23] - 2026-11-19

### Fixed
- Enforce the final dispatch context budget using the request's validated `router.context_headroom_ppm` snapshot instead of a fixed 90% threshold, retaining payload accounting and overflow handling. Fixes #226.

## [0.16.22] - 2026-11-19

### Fixed
- Resolve omitted inference output limits once from `llm.max_output_tokens`, preserving explicit client limits through routing and canonical provider dispatch instead of enforcing an inline 4096-token fallback. Fixes #225.

## [0.16.21] - 2026-11-19

### Fixed
- Build pipeline timing tables and native tool-loop response diagnostics only when DEBUG logging is enabled, retaining recorded timings and canonical responses in synchronous and streaming paths. Count registered tools through the registry's constant-time count API instead of copying its snapshot for discovery diagnostics ([#223](https://github.com/LegionIO/legion-llm/issues/223)).

## [0.16.20] - 2026-11-18

### Fixed
- Replace unconditional RAG entry dumps with lazy DEBUG diagnostics limited to Apollo entry ID, content type, numeric confidence/distance, content length, and request/strategy context. Retrieved text, raw source, tags, and arbitrary metadata stay out of these logs while enrichment retains the complete entries. Move the adjacent strategy diagnostic to DEBUG ([#193](https://github.com/LegionIO/legion-llm/issues/193)).

## [0.16.19] - 2026-11-18

### Fixed
- Normalize image MIME case and the `image/jpg` alias, strip ASCII whitespace from base64, and restore omitted padding without changing the caller's input. Preserve other image MIME types for provider validation instead of imposing one provider's image-format allowlist at ingress.
- Reject unsupported content block types with HTTP 400 before inference or streaming begins across Messages, Chat Completions, and Responses.
- Fingerprint oversized audit message content, tool arguments/results, and metadata before omitting older messages. Compact bulky event fields first, preserve tool IDs, names, message associations and content digests, and retain bounded plaintext/encrypted payloads. Shared audit projection now lives below inference and transport.
- Report durable spooled prompt audits as `spooled`, distinct from published, disabled, or dropped events. Preserve this status in the execution timeline and local audit observation.
- Initialize native tool-choice spec cleanup state before setup can raise. Remove temporary companion-gem CI pins after publication so pull requests, main, scheduled checks, and releases resolve published dependencies.

## [0.16.18] - 2026-11-18

### Fixed
- Preserve routed embedding provenance on fresh, batch, and cached results: provider/model, selected instance, authoritative revision when available, actual dimensions, document/query prefix pair, normalization, task, and stable space ID. Share a space across instances only with matching revision evidence; isolate unknown revisions by instance ([#199](https://github.com/LegionIO/legion-llm/pull/199), incorporated into #200).
- Validate complete embedding attempts before returning or caching vectors. Reject missing, nested, nonnumeric, nonfinite, zero, and inconsistent-dimension vectors through the existing routing retry policy; never discard malformed chunks or label vectors with dimensions they do not have. Consume both canonical embedding artifacts and the defined `LexLLMAdapter` result shape.
- Regenerate legacy or incompatible cache entries instead of assigning them new provenance. Compatible hits preserve cached token accounting and identify the currently selected instance; changing either task prefix invalidates the shared embedding space.

## [0.16.17] - 2026-11-18

### Fixed
- Preserve embedding request `input_tokens` and `total_tokens` on cache hits so ledger can account for served workload and counterfactual savings. Cached requests retain `cache_hit: true`, zero output tokens, and `cost_usd: 0` without another provider execution. Missing provider usage remains zero. Regression coverage verifies serialized miss/hit events through real selection, caching, and metering, alongside routing and provider-error paths ([#201](https://github.com/LegionIO/legion-llm/issues/201)).

## [0.16.16] - 2026-11-18

### Fixed
- Execute local Legion tools through the existing MCP SDK adapter in-process, without an HTTP hop or daemon re-entry. Render documented `mcp_call` items and lifecycle events in OpenAI Responses, preserve full results and replay their call/result history. Chat Completions retains visible assistant transcript content; executable function calls remain reserved for client-owned tools. Preserve the Anthropic server-tool representation and withhold unclassified streaming fragments until ownership is known.
- Preserve complete server-tool results in canonical execution records delivered to stream observers and final responses. Diagnostic event previews remain bounded without truncating the client-visible execution result.
- Retain earlier server executions when a later provider round hands off a client tool, and prevent completed tool calls from executing again in the post-response step.
- Render the same terminal state in synchronous and streaming Responses: token exhaustion and content filtering include the documented incomplete reason, and streams emit `response.incomplete` instead of claiming completion. Preserve already-completed MCP results when a later answer is truncated.

## [0.16.15] - 2026-11-18

### Fixed
- Require thinking-capable inventory lanes when canonical thinking is enabled. Native request input uses the shared canonical normalizer at ingress; routing reads the canonical flag rather than looking for a Hash, preserving explicit budget and effort independently. Disabled or absent thinking leaves text-only lanes eligible.

## [0.16.14] - 2026-11-18

### Fixed
- Include tool counts in `legion_list_special_tools` results so callers can answer inventory-size questions without enumerating every definition. Counts come from the same returned snapshot, total distinct callable names, and preserve both complete tool lists and runtime details.

## [0.16.13] - 2026-11-18

### Fixed
- Preserve canonical thinking-token usage through the shared executor and stream assembler. Responses clients receive provider-reported reasoning counts in both synchronous usage and stream trailers, even when no thinking text is returned, without inventing a reasoning block or double-counting output tokens.
- Retain canonical usage during post-response extraction and carry its thinking count into metering. Ledger totals count input plus output once; thinking remains an output-token breakdown.
- Pin CI and security checks to the shared canonical system-string validation used by the local matrix suite.
- Install the Bedrock test dependency in standalone checkouts and pin its verified companion in CI so overload-isolation coverage runs without an adjacent workspace.

## [0.16.12] - 2026-11-17

### Fixed
- Preserve output-token limits, stop sequences and sampling parameters as canonical dispatch params across all client dialects and both direct/fleet execution paths.
- Record native server-tool executions in the shared execution timeline so completion summaries and audit evidence agree with actual tool calls.
- Read provider listings and family details from one authoritative Inventory snapshot. Pending configuration claims no longer masquerade as published instances; health and capabilities come from the published records in both API route trees.

## [0.16.11] - 2026-11-17

### Fixed
- **Request-scoped routing requirements.** Include `Routing::Requirements` in Router so each instance initializes its own request facts once and exposes direct readers such as `maximum_attempts`. Preserve shared immutable-value validation, canonical tool replay, capabilities, pins, context budgets and ingress policy generation.
- **Router constructor kwargs.** Restore trailing `**` so `Router.new(request:, operation:, body_model:)` accepts additional keyword arguments.
- **Tool-result citation preservation.** Retain text-block citations and other metadata before canonical construction instead of dropping annotations and collapsing the result to a string. Normalization does not mutate the client's metadata.
- **Cached system instructions.** Normalize OpenAI Chat system text to the canonical string contract, preserving exact newlines instead of injecting Ruby hash representations into the prompt.
- **Cached history safeguards.** Strip leading thinking across adjacent annotated text blocks and enforce one historical tool-result text cap across blocks, retaining surviving annotations, media, tool associations, and current-turn content.
- **Streaming tool identity.** Preserve Hash and typed Canonical tool-call fragments, correlate parallel argument deltas by provider index, and reset that index mapping between provider rounds without fabricating client-side identities.
- **Live server-tool delivery.** Publish execution-owned tool calls and results through the shared stream observer before continuation completes, upgrade unresolved source classification, and avoid duplicate call/result events during finalization.
- **Named tool-choice lifecycle.** Release a named tool choice only after that server-side call completes, allowing continuation without forcing the same tool again while leaving the original request and unrelated choice modes unchanged.
- **Typed streaming tool snapshots.** Hold replaceable Hash argument snapshots until tool-call completion instead of emitting contradictory append-only JSON. Raw JSON fragments still stream incrementally, and Anthropic Messages, Chat Completions, and Responses all receive valid final arguments and terminal events.
- **Anthropic streaming tool input.** Start tool blocks with an empty input object; argument snapshots and raw JSON fragments are delivered only through `input_json_delta`, preventing intermediate values or partial JSON strings from leaking through `content_block_start`.
- Preserve shared registry trigger words during request matching. Repeated requests no longer append matching aliases to registered tools or inflate server-tool inventory responses.
- Propagate stream-consumer exceptions unchanged through exact callable dispatch, releasing the lease without misclassifying client disconnects or translation errors as provider failures.

### Changed
- Require `lex-llm >= 0.8.6` for shared request-fact validation; executor, embedding, token-counting and cache consumers construct the per-request Router directly.

## [0.16.10] - 2026-10-30

### Fixed
- **Canonical prompt auditing.** Histories beyond `llm.compliance.audit_max_messages` no longer call Hash accessors on canonical messages. Audit projections retain the newest messages without changing inference history, and record original, captured, and omitted counts.
- **Whole-event audit payload limits.** Prompt events account for attribution and encrypted wire size against `transport.max_payload_bytes`. Oversized binary content becomes explicit byte-count/SHA256 fingerprints, including nested image/audio/video content; aggregate overflow removes remaining binary content before older messages and bulky nonessential fields. An essential envelope that cannot fit is explicitly dropped.
- **Multimodal audit identity.** Request audit hashes cover the full original message history, media fingerprints, roles, and tool state, excluding generated message IDs and timestamps. The text-only embedding/RAG hash contract is unchanged.
- **Honest publication outcomes.** Post-response timelines distinguish published, disabled, and dropped audit delivery. GAIA can still observe the constructed local event when transport does not accept publication.
- **Anthropic pasted images and tool results.** Normalize base64 and URL source envelopes at both user and tool-result boundaries, preserving mixed content order, tool association, and cache-control metadata.
- **OpenAI image inputs.** Normalize Responses `input_image` and Chat `image_url` parts without dropping base64 MIME or image detail. Malformed image sources, provider-specific file references, and unsupported generated-image history return HTTP 400 before streaming begins.
- **N×N text convergence.** All client dialects preserve text-fragment whitespace and converge to the same canonical text representation without collapsing annotated blocks.
- **Request-owned routing facts.** Construct shared immutable `RequestRequirements` before routing, including canonical tool replay, capabilities, pins and context budgets. Router consumes those facts without reconstructing them.
- **Real execution boundary coverage.** Exercise client ingress, Inventory selection, direct callable execution, signed fleet serialization/validation/rehydration, exact worker resolution, provider rendering and rejection of tampered bindings/media.
- **Router constructor kwargs.** Restore trailing `**` so `Router.new(requirements:)` accepts additional keyword arguments.
- **Prompt audit require path.** Load `AuditPublisher` through its gem-rooted require path instead of `require_relative`.

### Changed
- Declare the vLLM renderer as a test dependency in standalone checkouts so image regressions run in CI as well as the multi-repo workspace. The RAG integration regression now observes the active provider boundary instead of the retired dispatch path.
- Require `legion-transport >= 1.4.31` and use its encoded-payload validation boundary directly, removing the private pre-encoding validator override.
- Require `lex-llm >= 0.8.6` and use `Router.new(requirements:)`; all executor, embedding, token-counting and cache consumers use the same requirements constructor.

## [0.16.9] - 2026-08-20

### Changed
- **lex-llm 0.8.0 contract conformance.** Gemspec floor raised to `lex-llm >= 0.8.0`; the repo conforms to the 0.8.0 contract cut (Canonical-only internal language, fleet protocol v3, documented embed/image artifacts).
- **Canonical messages end-to-end.** Client translators no longer de-canonicalize (`inference_messages` bridges deleted); `Inference::Request` canonicalizes inbound messages at the pipeline entry (plain strings, wire hashes, and Canonical objects are accepted; anything else raises). Executor `context_window`, `native_tool_loop`, `step_context_store`, and `prompt_cache` consume strict `Canonical::Message` accessors.
- **Fleet requestor is protocol v3.** Dispatcher emits `protocol_version: 3` (explicit, no default fill), requires `execution_contract: exact_offering_v1` + a nonempty `offering_id` (no default provider/instance fill), signs both exact claims unconditionally (S3), and rejects legacy field names at the edge. The reply path rehydrates the serialized `Canonical::Response` under `response:` (E3) — the v2 `content`/`finish_reason` projection is gone.
- **Client-edge dialect aliasing (O03a).** The three client translators translate client-wire spellings at the edge: params (`max_output_tokens`/`num_predict`/`max_completion_tokens` → `max_tokens`, `budget_tokens`/`thinking_budget` → `max_thinking_tokens`, `stop` → `stop_sequences`), content-type aliases (`input_text`/`output_text` → `text`, `image_url` → canonical `image` block), and JSON-string tool arguments → Hash. Canonical types accept canonical keys/types only.
- **`/api/llm/providers` surfaces SSOT-activated instances.** The listing unions the Inventory Registry snapshot (deduped by provider+instance) with the compatibility call registry.
- **`RULES.md` installed** (architecture law, byte-for-byte from the SSOT v4 reference).
- **SSOT v4: routing behavior extracted into stateless mixins under `Legion::LLM::Routing::`.**  `Filter` (lane-eligibility axes including the body-model-hint decision ladder, policy enforcement, capability/context/dimension checks), `Rank` (weight/affinity/rendezvous ranking with band partition), `Fleet` (fleet-contract evaluation), `Outcome` (provider-outcome classification — renamed from `OutcomeClassifier`), and immutable records `CandidateEvaluation`/`EvaluationSet` (`routing/evaluation.rb`, 10-axis per-lane readiness snapshot). Each mixin is independently unit-testable with no cross-mixin or Router class dependency.
- **SSOT v4: Router is a per-request CLASS** (written in `router_new.rb`, wiring pending). One `Legion::LLM::Router.new(request:, operation:, body_model:)` per logical request; it holds the request's attempt state (exclusions, consumed targets, attempt budget, last rejection) — absorbing the former `Inference::RoutingSession` role. Request-derived facts (filters, pins, required capabilities, input bound, context budget, the body-model-hint decision) are computed once in `initialize` and are immutable for the request's lifetime. Inventory is fetched live at each lane decision from `Inventory::Registry` — no captured snapshot.
- **Routing settings read directly from `Legion::Settings[:llm][:router]`.** Defaults centralized in `lib/legion/llm/settings/router.rb`. Per-provider/instance/model cascades (model policy allow/deny, `enable_<capability>` overrides, preferred-context ranges) are resolved live from `Legion::Settings[:extensions][:llm]` via the shared `SettingsCascade`. The per-request `SettingsState`/`SettingsSnapshot` objects are eliminated from the routing path.

### Removed
- **Legacy rip (0.8.0 cut).** The `Responses::StreamChunk` detection in `StreamAssembler` (type deleted upstream) and its tool-call accumulator; dead `Types::Message#to_provider_hash`; the legacy `Fleet::Handler` responder path (replaced by the lex-llm `ProviderResponder` registry topology); provider-native `Embedding` value-object handling in the embed consumer (replaced by the documented 0.8.0 embed artifact `{ text:, model:, embedding:, usage: }`).
- **Legacy `lib/legion/llm/router/` support folder retired.** 11 files deleted (`candidate_evaluator`, `ranker`, `rejection_diagnostics`, `required_capabilities`, `input_bound`, `request_requirements`, `body_model_hint_policy`, `resolution`, `settings_state`, `settings_snapshot`, `header_constraints`) and 2 renamed into the new namespace (`candidate_evaluation` → `routing/evaluation.rb`, `outcome_classifier` → `routing/outcome.rb`) — their logic reproduced across the `routing/` mixins and the Router class. (`escalation/history.rb` remains until the `llm.rb` require graph is rewired.) The 18 old specs under `spec/legion/llm/router/` were removed: 16 reproduced or subsumed by the new `spec/legion/llm/routing/` suites + `router_new_spec.rb`, and the two behavioral regressions (fail-forward release bar, instance-recovery) re-encoded against the Router class as `spec/legion/llm/router/{fail_forward_release_bar,instance_recovery_regression}_spec.rb`.

### Notes
- **Migration is mid-flight.** The routing mixins (`routing/*.rb`) are landed and spec-covered; the old support folder is deleted. The Router class replacement (`router_new.rb`) is written but not yet wired into the require graph (module→class swap and consumer rewiring are pending). The existing `router.rb` stateless module remains the active entry point until the swap lands.

## [0.16.8] - 2026-08-19

### Fixed
- **Routing consumes the SSOT lane's write-time weight.** The stateless ranker reads the immutable 100-based `weight_inputs`/`base_weight` pair published on `LaneRecord`; request-time settings recomputation and the dormant tier-component substitution are removed.
- **Zero-weight disable remains explicit.** Any zero stored component disables the lane before ranking, while health remains the binary availability axis.
- **Exact fleet streaming preserves the selected operation.** SSOT fleet dispatch now sources `operation` from the immutable selection, verifies it against the bound lane before envelope construction, and signs `stream_chat` through to the worker's exact stream callable instead of silently executing the chat lane.

## [0.16.7] - 2026-08-19

### Fixed
- **Preferred-context bands now order without excluding.** Routing ranks in-band lanes first, then ranks every remaining ready lane when no band matches. Out-of-band lanes are never dropped, while release-bar in-band steering remains intact.

## [0.16.6] - 2026-08-19

### Fixed
- **Daemon faults stay terminal.** `NoMethodError`, `ArgumentError`, `NotImplementedError`, and `TypeError` are never laundered into retryable provider outcomes; caught daemon faults re-raise raw with the original backtrace.
- **Lease lifecycle parity across sync and stream.** Retired or disposed callable handles classify as `instance_unavailable`, trigger the existing exact-instance transition/probe behavior, and retry a different eligible lane. Streaming preflight uses an explicit bounded loop and rejects before headers when the attempt budget is exhausted.

## [0.16.5] - 2026-08-19

### Fixed
- **Shared SSOT dispatch-boundary contract.** Direct and fleet requests now project only provider-callable contract keys, fold the authoritative system prompt into canonical messages exactly once, and move non-contract generation parameters under `params`. Legacy/non-SSOT calls retain their original messages and options.
- **Signed fleet exact execution.** SSOT fleet envelopes carry and sign `execution_contract: exact_offering_v1` plus a validated nonempty `offering_id`; both dispatcher and independently callable token issuer reject unknown markers instead of silently downgrading to legacy execution. Daemon-only offering metadata never crosses the provider boundary.

## [0.16.4] - 2026-08-19

### Changed
- **Human-readable SSOT routing identities.** Ranked, selected, failed-attempt, streaming preflight, and streaming failover decision logs now carry the Inventory five-tuple (`tier:provider:instance:type:model`) instead of opaque `lane:v1:` hashes. StreamAssembler preserves historically accepted public lane inputs while redacting incomplete or malformed identities as `lane_identity_missing=true`; failover-chain state is unchanged.
- **`lex-llm >= 0.7.4` floor.** Routing logs consume the shared authoritative operation-to-lane-type mapping rather than maintaining a daemon-local copy.

## [0.16.3] - 2026-08-17

### Changed
- **`llm.context_curation.tool_result_max_chars` 2,000 → 10,000.** The tool-result distillation cap is raised so larger tool outputs (file reads, command logs) survive curation intact before the heuristic summary kicks in.
- **Strict direct-first tier weights.** `llm.routing.tier_weights` is now `{ direct: 150, local: 120, fleet: 115, cloud: 110, frontier: 105 }` — a strict direct → local → fleet → cloud → frontier order with no ties. The previous default ranked frontier first (`{ direct: 105, local: 110, fleet: 110, cloud: 120, frontier: 150 }`, local/fleet tied at 110).

### Removed
- **`llm.routing.last_resort_model` / `last_resort_provider` defaults.** No code path reads either key (verified); the stale `claude-sonnet-4-6` / `anthropic` last-resort fallback is gone.

### Notes
- **Curation threshold audit (blocking ceiling / no-curation floor), mapped by behavior.** (1) The *no-curation floor* — `llm.context_curation.target_context_tokens`, at/below which drop-and-archive curation is a no-op (`context/curator.rb`) — is 120,000 → 120,000 (confirmed unchanged); the conversation auto-compact floor (`llm.conversation.summarize_threshold`, `inference/executor.rb`) sits at the same 120,000. (2) The *size-based blocking ceiling* that compacts the outgoing call — `llm.context_curation.context_window_threshold` (`inference/executor/context_window.rb`) — 0.90 → 0.85: the synchronous curation ceiling is now 85% of the model's context window (850k on the 1M-window vllm lanes).

## [0.16.2] - 2026-08-17

### Fixed
- **Status API repointed off the dead legacy store.** `/api/llm/providers` and `/instances` now read the per-instance health hash from `Legion::Settings` (4-key legacy shape keyed by config name, written by the discovery actors); `/tiers` and `/offerings` read the live `Inventory::Registry` snapshot. `routing_enabled?` is derived from the Registry instead of the hardcoded `false` stub.
- **Dispatch-boundary response normalization (latent 500 after a provider 200).** `Call::Dispatch.normalize_response` is public; the SSOT direct-dispatch path (`ssot_v3_direct_dispatch` in `route_attempts.rb`) wraps the raw provider `Message` in a canonical `Canonical::Response` at the executor consumption point, so the tool loop no longer NoMethodErrors on duck-typed `result[:tool_calls]`. Regression: `dispatch_message_normalization_spec.rb`.
- **SelectionDispatch logs the original dispatch error.** The `normalize` rescue records the original error's class + message (scrubbed), so a raising normalizer (e.g. a non-UTF-8 `ArgumentError` masked as `reason is not valid UTF-8`) can no longer hide the real error behind an infinite-retry 500.
- **Bounded 529 / typed rejection diagnostics.** A required capability that is `:unknown` on a settled (`:complete`) candidate set is now a terminal typed 400 instead of unbounded 529 `too_early` retries; tripped instances report before unknown (503, not 529); `too_early` is reserved for genuinely-`:initializing` candidates.
- **Pin-aware `fit_available` (release bar 6a).** A pinned tools+thinking request against an unserviceable provider no longer falls to unbounded 529 when pin-mismatched fit+available siblings exist — it returns the terminal typed 400.
- **Per-instance tuning keyed by config name.** `SettingsSnapshot` weight/`preferred_context` lookups used the derived `host:port/ak` id while config is keyed by name — silently inert. Tuning now resolves via the shared `SettingsCascade` keyed by the operator's config name.
- **Upper-exclusive binning seam restored.** `preferred_context_sieve` is back to `budget < max`; adjacent bins no longer double-match at the shared boundary.

### Changed
- **`enable_*` keys are operator overrides consumed by the router.** The `enable_thinking`/`enable_tools`/`enable_streaming` cascade (provider → instance → model) is applied as a routing override — `true` satisfies the axis, `false` makes the candidate ineligible, unset falls back to provider evidence. Provider capability evidence itself is unchanged.
- **`legion-settings >= 1.4.2` floor.** The published 1.4.0 gem resolved nested `lex-llm-*` extensions to flat settings keys, leaving `settings[:instances]` nil so discovery actors saw zero instances; 1.4.2 ships the segments-based nested-path fix.
- **Fail-forward release bar locked in.** New 12-example frozen-config behavioral spec (`ssot_v3_fail_forward_release_bar_spec.rb`) drives the real router against the no-regression bar: fail forward, no config changes required, typed failures, recovery without restart.

## [0.16.1] - 2026-08-13

### Fixed
- **P1: native_dispatch_options dropped temperature and all generation params before provider dispatch in the native tool loop.** Root cause of the parallel tool-call dead stop: `native_dispatch_options` (tool_injection.rb) built the dispatch Hash from request fields but never included generation sampling params from `@request.generation`. The provider receives `opts[:temperature]` — when nil, vLLM/Ollama/any provider runs at its default temperature instead of the caller's explicit `temperature: 0`, producing nondeterministic output. For tool-call requests, this manifests as empty-argument tool calls (the model commits to tool call openers but generates EOS before argument tokens). Now propagates the full canonical generation params (temperature, top_p, top_k, frequency_penalty, presence_penalty, seed) via `apply_generation_params!`, using `.key?` to preserve explicit 0 values. Provider-agnostic fix at the executor boundary — all providers benefit.

## [0.16.0] - 2026-08-13

### Fixed
- **Never-recovering open circuit eliminated (routing incident).** An exact provider+instance whose circuit tripped could stay open permanently, yielding continual `no_lanes_available`. The legacy `HealthTracker` circuit engine (opened on error; its success-close path was dead behind a hardcoded gate) is deleted. The only health mechanism now is a normalized `instance_unavailable` mark on the exact instance via the Phase-1 Registry, cleared automatically when provider readiness republishes the instance (probe-cleared recovery). Transient provider errors (overload/timeout/429/5xx) stay request-local and never poison an instance. Locked in by `spec/legion/llm/router/ssot_v3_instance_recovery_regression_spec.rb`.

### Changed
- **SSOT v3: one stateless selector.** `Router.next_lane(requirements:, exclusions:, snapshot:)` is the single selection path — a pure function of one Registry snapshot plus one settings snapshot. Removed every competing selector and legacy fallback: `Router.request_lane` and its hard-filter helpers, `infer_provider_for_model`, `inventory_default_model`, the executor's old resolution chain, the `chat_single`/`chat_with_escalation` escalation cluster, and the `pipeline_enabled?` routing gate — `dispatch_chat` now always routes through the pipeline. Exhaustion/empty returns a typed, retriable Rejection (`service_unavailable`/`too_early`, 503/425/529 + Retry-After), never `nil` or a fabricated default.
- **Dead modules removed.** Deleted `Router::Availability` and `Inventory::Sweeper` (unreachable).

### Notes
- Tracked follow-ups (out of scope for this change): `lex-llm-*` provider gems auto-publishing to the Phase-1 Registry at boot — unblocks removing the residual `Call::Registry`/`Call::Providers` boot layer; and wiring GAIA `preferred_provider`/`preferred_model` into `RequestRequirements` pins on the SSOT path (`CandidateEvaluator` already enforces pins).

## [0.15.2] - 2026-08-04

### Fixed
- **Runtime tool deadlines now terminate the process tree.** Replaced `Timeout.timeout` around `Open3.capture2e`, which raised a timeout but then blocked while Open3 joined the still-running child. Runtime tools now launch in a dedicated process group, send `TERM` at the deadline, wait the configured grace period, send `KILL` when needed, and reap the process before returning the timeout result.
- **Codex Responses tool continuations preserve one assistant turn.** Codex orders a turn as function calls, assistant narration, then function-call outputs. The Responses normalizers previously split that into consecutive assistant messages and wedged narration between each call and its result, causing thinking-enabled providers to narrate and stop instead of issuing the next tool call. Assistant text and pending calls now stay on one canonical assistant message with adjacent tool results.

### Changed
- **Tool policy now has one settings subtree.** Added `Legion::LLM::Settings::Tools.defaults` at `llm.tools`, with runtime timeouts defaulting to 1 second, capped at 10 seconds, and a 1 second termination grace. Consolidated the existing tool loop, dispatch, trigger, sticky, confidence, logging, history, compaction, and Python environment policy under the same subtree, removing inline shadow defaults and operational constants from tool paths.

## [0.15.1] - 2026-08-01

### Fixed
- **`rag_enabled?` shadow-default made setting un-disableable.** The `rag_setting(key, default)` helper used `Legion::Settings.dig(:llm, :rag, key) || default`, which evaluates `false || true` → `true` for any boolean setting. Setting `llm.rag.enabled = false` was silently ignored. Deleted `rag_setting`, `rag_settings`, `settings_value`, and `trivial_patterns` wrapper methods entirely. All call sites now use direct bracket access (`Legion::Settings[:llm][:rag][:key]`) per legionio-standards.md §3. Defaults live exclusively in `rag_defaults` in `settings.rb`.
- **Circuit-breaker half-open starvation recovery.** When all providers tripped simultaneously, the half-open probe slot was never offered because the sweep only ran when a request arrived — but requests were already being rejected. Added a background sweep thread (`routing.health.circuit_breaker.sweep_interval_seconds`, default 30) that promotes one tripped provider to half-open regardless of inbound traffic.
- **Provider connections not closed on shutdown (CLOSE_WAIT accumulation).** `Legion::LLM.shutdown` now iterates all registered provider connections and calls `disconnect`/`close`, preventing socket leak under container orchestration restarts.
- **Client-side SSE write failures no longer trip the upstream provider's circuit breaker.** A dead client socket (`Puma::ConnectionError: Socket timeout writing data`, `Errno::EPIPE`/`ECONNRESET`, `StreamClosed`) mid- or end-stream was being counted as an upstream provider failure: it reported provider `:error`, tripped the vLLM lane's circuit, and escalated to `EscalationExhausted` — failing over because the *client* went away. Once both `gemma-4-31b` lanes tripped, every 31b request hit `NoLaneAvailable` until process restart, despite the upstream being healthy for weeks. Root cause: `Puma::ConnectionError` is a `RuntimeError`, not an `IOError`, so the `StreamAssembler`'s `rescue IOError, Errno::EPIPE` guards let it escape raw into the executor's escalation loop, whose failure path never consulted the existing `client_stream_error?` helper. The circuit breaker now answers only "is the upstream provider broken?": client-write/disconnect, SSE/canonical-parse/translation, and daemon/programming errors (`NoMethodError`/`ArgumentError`/`NotImplementedError`) never report provider health, trip a circuit, or escalate; a client disconnect converts to a clean cancellation that still emits its ledger event. Genuine provider errors (5xx, connection-refused-to-provider, provider 401) still trip and escalate exactly as before. Fix is provider-agnostic (no provider-name conditionals).

## [0.15.0] - 2026-07-24

### Changed
- **System prompt rewritten from scratch.** Transplant of Matt's odd brain and thinking patterns into the baseline system prompt. Replaces "prefer execution over prompt ceremony" with "understand the problem end to end before acting." Encodes evidence-first reasoning, cumulative state awareness, exact-scope discipline, and the principle that providing context is not permission to act. The model now traces before it claims, validates before it asserts, and matches response depth to what was actually asked. 19 seconds well spent.

## [0.14.20] - 2026-07-24

### Fixed
- **Curator `strip_thinking` no longer runs on tool messages.** Tool results (`role: :tool`) contain raw command output, not thinking content. The method was incorrectly applying `lstrip` and thinking-tag detection to tool results, stripping leading whitespace from Bash output on every curation pass.
- **Curator `strip_thinking_tags` no longer lstrips content unconditionally.** Leading whitespace is only removed between consecutive tag removals, not from the original input.
- **StreamAssembler allows interleaved thinking blocks.** Models that produce think→content→think→content sequences no longer have subsequent thinking phases silently dropped. Each thinking phase opens a new block instead of being discarded.
- **Trigger match strips all tagged blocks and harness messages.** Tool injection no longer triggers on words from `<system-reminder>`, CLAUDE.md content, or harness prompts (SUGGESTION MODE, title generation). Only actual user conversational text is scanned for trigger words.

### Changed
- **Context curation token targets raised.** `target_context_tokens` 60K→120K, `summarize_threshold` 90K→120K, `target_tokens` 60K→90K.

## [0.14.19] - 2026-07-24

### Fixed
- **Curator `strip_thinking` no longer runs on tool messages.** Tool results (`role: :tool`) contain raw command output, not thinking content. The method was incorrectly applying `lstrip` and thinking-tag detection to tool results, stripping leading whitespace from Bash output on every curation pass.

## [0.14.18] - 2026-07-24

### Changed
- `@applied_signals` rewritten from flat Array to structured Hash with named keys (`advisory_id`, `behavioral_synapse_ids`, `trace_ids`, `advisory_types`, `envelope_keys`, `prediction_id`, `response_stats`)
- `step_response_return` implemented with `populate_response_stats`, `fire_pipeline_observation`, `record_applied_to_gaia`
- `:response_return` removed from `ASYNC_SAFE_STEPS` (attribution must complete synchronously)
- `gut_check` moved before `metering` in `POST_PROVIDER_STEPS`
- GaiaCaller: `caller_class:`/`caller_client:` as explicit kwargs; `:class`/`:client` at top level of caller hash

### Added
- `fire_pipeline_observation` — calls `Gaia.observe_from_pipeline` for `:human` callers (forms bonds from API clients)
- `gaia_preferred_lane` in TierAssigner — injects preferred provider/model for `gaia:*` callers from settings
- `require_relative 'steps/gut_check'` in steps.rb (fixes boot crash)
- `preferred_provider`/`preferred_model` in `gaia_defaults` settings

### Removed
- `record_advisory_meta_to_gaia` method and its call in `gaia_advisory` step (superseded by `@applied_signals` seeding)

## [0.14.17] - 2026-07-22

### Added
- Physical Binning (SSoT v2): Router Range Sieve steers requests to hardware based on workload size
  - 3-tier priority: specific range match → generalist → full eligible fallback
  - Boundaries are lower-inclusive, upper-exclusive (`[min, max)`)
  - Escalation drains each tier naturally via `tried_lanes`
- Inventory lane enrichment: `preferred_min_context_tokens` / `preferred_max_context_tokens` injected from instance settings
  - Works for ALL providers automatically (same settings path as instance weights)
  - Settings path: `settings[:extensions][:llm][provider][:instances][id][:preferred_min/max_context_tokens]`

## [0.14.16] - 2026-07-14

### Fixed

- **Server tool results are now visible to Claude and Codex streaming clients.** When the daemon executes a LegionIO tool server-side during the streaming tool loop, the result must reach the client in a format its SDK can parse. Two bugs prevented this:
  - **Anthropic Messages (`/v1/messages`):** The `server_tool_result` SSE emitted `content: []` in `content_block_start` and put the actual result in a `content_block_delta` with `delta.type = "content_block_delta"` — a type the Anthropic TypeScript/Python SDK does not process. The client saw an empty result block. Fixed: result content is now placed directly in the `content_block_start` event; no unrecognized delta needed.
  - **OpenAI Responses (`/v1/responses`):** The `on_server_tool_result` emitter was a no-op — tool results were silently discarded. Codex saw `function_call` items with no matching `function_call_output`. Fixed: emits a proper `response.output_item.added` + `response.output_item.done` pair with `type: "function_call_output"`, `call_id`, and the result text.

- **Empty assistant messages left after thinking extraction are now stripped.** `strip_thinking_from_history` can leave behind assistant messages with no content and no tool_calls (the thinking was their only payload). These empty messages confused some providers. A second `empty_assistant_message?` pass now runs after thinking stripping.

## [0.14.15] - 2026-07-09

### Fixed

- **OpenAI Responses translator now produces a canonical request equivalent to the Anthropic translator (SSOT / one-oracle).** The same logical request must parse to an identical `Canonical::Request` regardless of client dialect; three divergences were breaking that (caught by the canonical-equivalence checks):
  - **`upstream_body` no longer leaks into `Canonical::Request.metadata`.** It was written at parse, stripped again before dispatch, and never read (the native `call_responses` path is fed the raw body directly), so it was dead weight that made the two dialects' canonical requests differ. Removed.
  - **System prompt goes to the canonical `system:` field, not a `role: system` message.** Responses `instructions` (and inline `developer`/`system` input items) now populate `system:` like the Anthropic translator, instead of being injected as a system message.
  - **Text-then-tool-call is one assistant turn.** A Responses assistant text item immediately followed by `function_call`(s) now merges into a single assistant message (`content` + `tool_calls`), matching the Anthropic single-message shape, instead of splitting into a text message plus an empty-content tool_calls message.

## [0.14.14] - 2026-07-09

### Fixed

- **Curator now strips client-harness noise from the mid-conversation system role (GH#168).** The context curator curated `tool` and `assistant` roles but blindly passed every `system`-role message through — so Claude Code's harness injections (task-tool nags repeated 18×, linter file-dumps) accumulated unbounded, consuming up to ~25% of a 60–80K dispatch window and confusing non-Claude models (e.g. ornith/gemma) into hallucinating or dropping tool calls mid-turn. A new `strip_harness_noise` stage (first in both the heuristic and structural curation pipelines) drops a system message only when it (1) matches a known harness pattern or (2) is a verbatim duplicate of an earlier system message. Fail-safe: unrecognized, non-duplicate system messages and all non-system roles pass through untouched.

### Added

- `llm.context_curation.harness_noise_strip` (default `true`) and `llm.context_curation.harness_noise_patterns` (default: Claude Code task-nag and linter file-dump markers). The pattern list is a plain substring array designed to grow as new harness injections are identified.

### Internal

- Guarded four `String#include?` substring checks (`structured_output`, `classification`, `inventory`, `curator`) with `# rubocop:disable Style/ArrayIntersect`. The cop's autocorrect rewrites `array.any? { |x| str.include?(x) }` to `array.intersect?(str)`, which raises `TypeError` on a String argument — a latent trap for `rubocop -A`.

## [0.14.13] - 2026-07-09

### Fixed

- **Leaked chat-template tool-call tokens are synthesized into real tool calls (native_tool_loop pattern 4).** Some models (observed live with gemma served via vLLM; ledger rows 337049/337111/337145/337174) emit tool-call intent as a raw literal token in the response content instead of the structured `tool_calls` field: `<|tool_call>call:NAME{key:<|"|>value<|"|>,...}<tool_call|>` (where `<|"|>` is the string delimiter). Without synthesis the token reached the client verbatim — a "tool call" printed as text with nothing executed. `maybe_synthesize_tool_call_from_content` now recognizes this as a fourth format (after forced-choice JSON, Qwen tag markup, and Qwen single-tag): it parses the token via a scan-based parser (values terminated only by `<|"|>`, so embedded regular quotes and newlines in e.g. browser `code:` args survive — a gsub-to-quotes + JSON.parse approach breaks on those), validates the tool name against `native_dispatch_tools`, supports multiple tokens in one blob, and lets the executor run the tool server-side. Covered by unit specs (captured-verbatim ledger strings) and an in-process matrix scenario asserting all three client formats never surface the raw markers.

## [0.14.12] - 2026-07-09

### Fixed

- **BYOK model discovery returns 200 for passthrough models.** Clients like GitHub Copilot validate model availability via `GET /v1/models/:id` before sending inference requests. Previously returned 404 for models not in Inventory (e.g. `copilot-utility-small`), even though the daemon auto-routes them successfully. Now returns a synthetic model object for models listed in `llm.routing.model_passthrough_ids`.

### Added

- `llm.routing.model_passthrough_ids` setting (default: `["copilot-utility-small"]`). Models in this list get dedicated `/v1/models/<id>` routes that return a synthetic model object backed by the best available lane's limits. Configurable for additional BYOK client model names.

## [0.14.11] - 2026-07-03

### Fixed

- **Routing token estimate now measures the payload dispatch actually sends (one oracle).** `estimate_request_tokens` walks canonical structs/content blocks via `ContextAccounting` instead of a naive `m[:content].to_s` shadow estimator (which read structured content — the shape Claude Code sends — as near-zero), and now counts the *injected* system prompt (baseline + RAG + skills + prior history) and the *full dispatch tool catalog* (special + client + registry), not just `@request.tools`. Fixes small-context local lanes passing the router's context-window filter then overflowing with `ContextOverflow` at dispatch.
- **Routing estimates the lane-independent-reduced message set.** Extracted a pure `reduce_messages_for_dispatch` (empty-assistant prune + leading-thinking strip + oversized-tool-result trim) so routing measures exactly what `native_dispatch_messages` puts on the wire, minus the lane-dependent `enforce_context_window` compaction (correctly excluded — the lane isn't chosen yet).
- **History double-send eliminated.** For a client-managed conversation (e.g. Claude Code) the client resends the full history in `@request.messages` every turn; `step_context_load` also injected the server-stored copy as "Prior conversation history" system text — sending the same turns to the provider twice (real tokens, real cost, real context pressure). `reject_client_resent_history` now drops stored turns the client already re-sent, matched by `(role, content-text)` fingerprint, while still injecting the prior turns a server-managed client omitted.
- **Router/dispatch context-window agreement.** New `llm.routing.context_headroom` (default `0.90`) applies the same headroom the dispatch budget guard uses, so a lane the router picks must still clear `RouteAttempts#enforce_final_context_budget!`.
- `token_budget` step now shares the same `ContextAccounting` estimator as the router filter and dispatch guard.

## [0.14.10] - 2026-06-26

### Fixed

- `routing_resolution_for` now passes `chain_required_capabilities` to `request_lane` — requests with tools filter out lanes without `:tools` capability. Prevents tool-bearing requests from routing to models that can't handle function calling (e.g. v100 with `enable_tools: false`).
- `Prompt.dispatch` no longer pre-bakes `default_provider`/`default_model` from settings when Inventory has lanes. Passes nil so the Executor's `step_routing` routes via `request_lane` using weight, context_window, and capabilities. Fixes GAIA/lex-agentic requests >16K getting locked to v100 by model filter instead of routing to h200.

## [0.14.9] - 2026-06-25

### Fixed

- Routing token estimate (`estimate_request_tokens`) now includes system prompt, tool definitions, and thinking config — matching what `enforce_final_context_budget!` checks at dispatch time. Previously only counted messages, causing large-context requests (e.g. Copilot Chat with 81 tools + system prompt) to route to small-context models and fail with ContextOverflow at dispatch.
- `resolve_routing_state` always consults `request_lane` when Inventory has lanes, removing the gate that required explicit routing flags. Enables weight-based lane selection for all callers including `Legion::LLM.chat`.

### Added

- `:subcall` profile in `Inference::Profile` — skips all pipeline steps except routing, provider_call, and metering. Used for in-pipeline LLM sub-calls (debate, lex-knowledge, lex-apollo) to avoid recursive full-pipeline execution.
- `Executor.new(request, skip_pipeline: true)` kwarg forces `:subcall` profile without requiring caller identity manipulation.
- `dispatch_chat` unified path — builds a `Request` via `from_chat_args` and runs the Executor directly, detecting in-pipeline context via `Thread.current[:legion_llm_in_pipeline]`.

## [0.14.8] - 2026-06-25

### Fixed

- Responses translator (`format_response`) no longer emits a message item with empty `output_text` when the response is pure tool_use (function_call items present). The empty text triggered Codex's `[Your previous response had no visible output]` injection on every tool turn.

## [0.14.7] - 2026-06-25

### Fixed

- `step_context_store` stores `typed_msg.text` (extracted string) instead of `typed_msg.content` (raw Array), preventing ContentBlock objects from being serialized as `#inspect` strings in conversation history.
- `Types::Message#text_from_block` recognizes `output_text`/`input_text` content block types so token estimation and text extraction work for Responses API content.
- `lex_llm_adapter.rb` `text_part_content` Data struct branch handles `output_text`/`input_text` types (previously only matched `type == 'text'`).
- `context_window.rb` `compact_to_fit` loops halving until messages fit the target token budget instead of a single halve that leaves payloads 2x over threshold for very large conversations.
- `emit_non_pipeline_metering` reads tokens from `response.usage.input_tokens` (correct) instead of `response.input_tokens` (non-existent on Canonical::Response), fixing zero-token metering for internal extension LLM calls (lex-apollo, legion-gaia, lex-knowledge, etc.).
- `emit_non_pipeline_metering` reads `response.metadata` instead of `response.meta`, passes `messages` and `response_content` to metering events.

## [0.14.5] - 2026-06-24

### Fixed

- Non-pipeline metering (`emit_non_pipeline_metering`) now correctly reads token counts from `response.usage` instead of the non-existent top-level `input_tokens`/`output_tokens` on `Canonical::Response`. Previously all internal LLM calls (via `Legion::LLM.structured`, `chat_single_native`) emitted zero-token metering events.
- Non-pipeline metering now includes `messages` and `response_content` fields, fixing null request/response JSON columns in the ledger for internal extension calls (lex-apollo, lex-agentic-self, legion-gaia, etc.).
- Non-pipeline metering reads `response.metadata` (correct field) instead of `response.meta` (does not exist on `Canonical::Response`) for latency/timing extraction.

## [0.14.4] - 2026-06-23

### Fixed

- Added route rewrite for `/api/llm/inference/v1/*` → `/v1/*` so Kai (and other clients using the prefixed path) can reach OpenAI-compat endpoints like `/v1/chat/completions`.

## [0.14.3] - 2026-06-22

### Fixed

- Context window enforcement now accounts for tool definition tokens when deciding whether to compact messages. Previously, 235 injected tools (~50k tokens) were invisible to the threshold check, causing context overflow on dispatch.
- Context overflow errors are no longer unconditionally terminal during escalation. When a lane with a larger context window exists, the executor retries on that lane instead of raising immediately.
- `X-Legion-Format: canonical` debug surface enabled by default (was gated to dev/lite mode only). The canonical format is a first-class output format, not a debug feature.
- Completion log now includes `context_tokens_saved=N` showing total tokens saved by curation, archival, thinking-strip, and context window compaction per request.
- Embedding dispatch now sends chunks individually instead of as an array, fixing intermittent `ContextOverflow` on RAG embedding queries with ollama.
- Truncated tool results now instruct the model to make smaller targeted requests instead of silently chopping content.
- `context_window_threshold` moved from hardcoded 0.90 to `context_curation_defaults` setting.

### Changed

- `tool_result_max_dispatch_chars` raised from 2k to 5k (dispatch-time truncation of oversized tool results before provider call).
- `context_curation.tool_result_max_chars` lowered from 10k to 2k (curator distills tool results earlier, reducing context growth).
- Default `tier_weights` rebalanced: direct=105, local=110, fleet=110, cloud=120, frontier=150 (prefer higher-capability tiers when lane_weight tie-breaks).

## [0.14.2] - 2026-06-20

### Fixed

- Move auto-routing model aliases into `llm.routing.auto_routing_model_aliases`, so `legionio` and `auto` stay configurable rather than hard-coded.
- Ignore request-body `model` values as routing hints unless `llm.routing.allow_body_routing_hints` is explicitly enabled; auto-routing aliases still mean "you pick".
- Stop treating injected special tools as an implicit native-tools routing requirement when the client did not actually request tools.

## [0.14.1] - 2026-06-20

### Fixed

- Treat Bedrock region-prefixed model ids such as `us.anthropic.claude-sonnet-4-6` as equivalent to
  the inventory's canonical `anthropic.claude-sonnet-4-6` lane during hard model filtering, so
  routing no longer raises `NoLaneAvailable` for valid Bedrock requests.

## [0.14.0] - 2026-06-19

### Changed (BREAKING — internal API)

- **Inventory is now a single live `Concurrent::Map`** keyed by 5-part lane id
  `tier:provider:instance:type:model`. The catalog is composed on write (by `lex-llm-*` discovery
  actors via the `Inventory::ScopedRefresher` mixin), not recomposed on read. Per-request
  `offerings_calls` collapses from ~4N to ≤1.
- **`Router.request_lane(**routing_payload)` is the single selection method.** `Router.resolve`,
  `Router.resolve_chain`, `Router::Candidates`, `Router::EscalationChain`, `Arbitrage`, and the
  full chain-building machinery are deleted.
- **`HealthTracker` writes lane health one-directionally.** The old request-time read API
  (`circuit_state(provider:, instance:)`, `adjustment(...)`, `model_denied?(...)`) is deleted.
  Health is now read from `lane[:health]`.
- **Dual error classes replace the old `EscalationExhausted`.** `Errors::NoLaneAvailable` (HTTP 400;
  filters excluded all candidates from the start) and `Errors::EscalationExhausted` (HTTP 503 +
  `Retry-After`; max attempts reached mid-flight) are the new error contract. Both inherit from
  `LLMError`.
- **Embedding selection uses `Router.request_lane(type: :embedding, models: [pinned])`.** Strict
  model pin — no cross-model failover. The bespoke embedding-selection machine is deleted.
- **`while remaining.positive?` loop replaces `loop do`.** The executor's request lifecycle is
  bounded by construction; `loop do`, `retry`, `redo` are forbidden by the `NoLoopDo` rubocop cop.

### Added

- `Inventory.write_lane(lane:, ttl:, **)` / `.delete_lane(id:, **)` / `.lane(id:, **)` /
  `.lanes_for(provider:, instance:, type:, model:, **)` / `.lanes(**)` — kwargs-only public API.
- `Inventory::Sweeper` `::Every` actor — TTL safety net for dead-actor lane orphans.
- **RANKING v2:** `lane_weight = tier_w × provider_w × instance_w × model_w × health_mult`,
  precomputed at write time, surfaced in `/api/llm/providers/<p>/models`. Operator-tunable via
  settings; all weights default to 100.
- `Legion::Cache::Local` cooldown circuit for auth failures
  (`llm_auth_failed:<credential_hash>` key). Short-circuits dispatch during the cooldown window
  without tripping the instance circuit.
- `PayloadBuilder` single ingress site at `inference/executor/payload_builder.rb`. Validates
  `x-legion-tiers`, `x-legion-providers`, `x-legion-instances`, `x-legion-models` headers against
  frozen taxonomies. Unknown values → 400 with `error.type: invalid_header`.
- `StreamAssembler` mid-stream failover contract: `provider_failover_pending!(from:)` clears the
  canonical buffer; `finalize` emits debug trailers (`x-legion-failover-from`, `-to`, `-count`)
  only when failover occurred. No custom SSE event (N×N invariant 5).
- Admin endpoint `POST /api/llm/inventory/refresh` — operator-triggered catalog refresh.
- `:fleet` is a first-class tier in the `Taxonomies::TIERS` enum.

### Deprecated

- `Router.populate_auto_rules(_)` — no-op stub. Removed in v0.15.0 after call sites in `lex-llm-*`
  gems are cleaned up. Tracking issue: [#154](https://github.com/legion-io/legion-llm/issues/154).
  Remove-stub issue: [#155](https://github.com/legion-io/legion-llm/issues/155).

### Fixed

- `/v1/moderations` 500 error (missing `Call::Registry.providers` method).
- Compliance leak via discovery path: denied models could enter `/api/llm/offerings` because the
  discovery feeder bypassed `lex-llm-*` whitelist/blacklist filtering. `Inventory.write_lane` is
  now the single fail-closed choke point.
- Mid-stream provider failover now correctly clears the canonical buffer — no thinking tokens from
  provider A leak into provider B's response context.

### Removed

- `Legion::LLM::EscalationTracker` (dead code, zero callers).
- `Inventory#native_provider_offerings`, `discovery_offerings`, `dedupe_offerings`, `build_offering`,
  `add_fleet_lane`, `compose_offerings` — replaced by `lex-llm-*` gem writers via the
  `Inventory::ScopedRefresher` mixin.
- `Call::Registry.all_provider_families` (duplicate of `.available`).
- Hardcoded last-resort tier model literals.
- `Providers.inject_anthropic_cache_control!` — moved to `lex-llm-anthropic` translator (CLAUDE.md
  invariant #3).
- `lib/legion/llm/discovery.rb`, `lib/legion/llm/capabilities.rb`, `lib/legion/llm/discovery/`
  compat shim forwarders (module paths moved to `inventory/` tree in v0.13.x; shims deleted in
  v0.14.0).
- `Router::Candidates`, `Router::Arbitrage`, `Router::EscalationChain` (all deleted; use
  `Router.request_lane`).

### Breaking change notes

- **Embedding single-instance HA:** single-instance Ollama (or any single embedding provider) will
  produce 400 `NoLaneAvailable` during the ~5–10s restart window rather than silently retrying.
  Use two instances for HA.
- **Rollback requires yanking the entire train.** `lex-llm 0.6.0`'s `ScopedRefresher` calls
  `Inventory.write_lane` which does not exist on `legion-llm 0.13.x`. Yanking `legion-llm 0.14.0`
  alone is insufficient — `lex-llm 0.6.0` and all 9 `lex-llm-*` paired versions must be yanked
  together. See `docs/migration/0.14.0.md` for the 3am rollback procedure.

---

## [0.13.3] - 2026-06-18

### Fixed

- **OpenAI Responses (`/v1/responses`) tool turns now terminate with `response.completed`.** A turn
  carrying client-callable `function_call` items was emitting a non-standard `response.done` with
  `status: requires_action` — Assistants-API vocabulary the Responses protocol has no concept of. Real
  Responses clients wait for `response.completed`, so each tool turn surfaced to the client as
  "stream disconnected before completion" and forced a reconnect/retry. The terminal event is now
  always `response.completed` / `status: completed` with the `function_call` items in `output[]`
  (streaming **and** non-streaming); `requires_action`/`action_required` removed. Server-executed
  (LegionIO) tools were already `completed` and are unchanged. Specs updated to assert the protocol.
- **Router no longer manufactures escalation fallbacks the live catalog doesn't offer.**
  `build_fallback_resolutions` enumerated registered instances and paired each with a default model
  without checking the catalog offered it, producing dead candidates (a provider + a model it does
  not serve) that availability rejected on every request — wasted work plus `resolution_unavailable`
  log noise. Fallbacks are now gated against `Inventory` (the catalog SSOT) via
  `fallback_model_offered?`, so an unoffered triple is never proposed.

### Changed

- Removed the per-response `extract_thinking` INFO log spam (it fired 4–6× per request, once per
  extraction site). The extraction is unchanged; only the diagnostic logging was dropped.

## [0.13.2] - 2026-06-17

### Fixed

- **Discovery no longer blocks the request path on a live network refresh.** `Discovery#discovered_models`
  used to refresh synchronously once its 60s TTL lapsed — a serial, per-instance live fetch
  (`adapter.offerings(live: true)`) on the request thread, so one unreachable/slow instance stalled
  routing for its socket timeout (~20s, recurring ~once a minute). It surfaced as a fast `[pipeline][timing]`
  with the time hidden in the `routing` step (which reads candidates via `model_available?`/`model_size`).
  The request path now only **reads** the cache; refresh is owned by the provider `DiscoveryRefresh`
  `::Every` actors (background) + the startup `Discovery.run` warm.

### Changed

- **Discovered-models cache is a `Concurrent::Map` keyed by provider.** Each provider's refresh actor
  writes its own key atomically (no read-modify-write across providers, no lock); reads flatten all
  values lock-free. `@discovery_status` is likewise a `Concurrent::Map` (the `@discovery_mutex` is
  removed). Dead read-path TTL machinery (`discovered_models_stale?`, `discovery_refresh_seconds`)
  deleted; the `llm.discovery.refresh_seconds` setting is now inert (actors use their own interval).

## [0.13.1] - 2026-06-17

### Fixed

- **Streamed responses no longer leak Ruby object inspect strings to the client.** The
  `StreamAssembler::ChunkAdapter` — the single chunk→wire normalizer — rendered provider value
  objects with `.to_s` when they weren't plain strings, so the client SSE could carry
  `#<Legion::Extensions::Llm::Thinking:0x…>` (Claude Code `/v1/messages`, via the legacy-chunk
  `legacy_thinking` path that only checked `#content` while the legacy `Thinking` exposes `#text`)
  or `[#<data …Canonical::ContentBlock…>]` (Codex `/v1/responses`, via a `text_delta` whose delta
  arrived as a `ContentBlock` array). Both paths now unwrap to text and never `.to_s` a value
  object onto the wire. The metering/audit ledger was already clean — only the streaming wire was
  affected; the in-process matrix did not catch it because the `FakeProvider` emits canonical
  chunks only (the documented provider-shape blind spot), so the regression is locked by direct
  `StreamAssembler` specs.

## [0.13.0] - 2026-06-17

Consolidated release. This single version bundles every change from `0.12.14` through `0.12.35`
into one published release — the patch series was developed on a long-running branch and is shipped
together as `0.13.0`. The per-patch entries below (`0.12.14`–`0.12.35`) remain the authoritative
detail; this section summarizes the themes.

### Highlights

- **N × N routing with Inventory as the single source of truth** — `Inventory.offerings` is now the
  one catalog (registration + liveness + health/circuit/denied); `Call::Registry`, `Discovery`, and
  `HealthTracker` are feeders only. Routing, availability, and the executor read Inventory exclusively.
  Cloud/frontier providers (Bedrock, Anthropic, OpenAI) are first-class routable and are no longer
  shadowed by discovered local models.
- **Canonical / execution-proxy translation boundary** — every request parses into `Canonical::Request`
  and every response renders from canonical back to the caller's dialect; no passthrough, no
  provider-name branching outside translators. Tool-loop linkage (OpenAI Responses
  `function_call`/`function_call_output`, qwen single-tag synthesis), per-format tool-arg typing, and
  prompt-cache `cache_control` preservation are aligned and asserted by the in-process matrix harness.
- **Resilient multi-tier routing** — automatic escalation, mid-stream provider failover,
  per-instance circuit breakers, multi-instance failover that exhausts a provider's own instances
  before crossing providers, and account-scoped (credit/quota) errors that deprioritize the failing
  instance instead of denying the model.
- **Model-policy compliance** — `model_whitelist`/`model_blacklist` enforced at dispatch, fail-closed;
  a policy-denied model is terminal (never escalated, never trips circuits). Requires `lex-llm >= 0.5.4`.
- **Context curation, validated** — the Curator's deterministic strategies were validated against
  ground-truth wire payloads (86.8% context reduction across 29 turns).
- **G14 router decomposition** — `Router::Candidates` and `Router::RegistryLookup` extracted from the
  router (1030 → 694 lines) with no behavior change.
- **CI / observability** — RSpec and RuboCop dependency pins corrected (`lex-llm >= 0.5.4`,
  `rubocop-legion >= 0.1.8`); discovery model-divergence warning made tolerant of versioned families.

### Fixed

- **A legacy `:capability` routing-intent key no longer bricks routing.** The `:capability`
  dimension was renamed to `:operation` + `:effort`, but three paths (`Router#normalize_intent`,
  `Inference::Request.default_auto_routing_intent`, and the executor's `routing_intent_for_request`)
  *raised* `ArgumentError` whenever the key was present — so any install whose on-disk
  `default_intent` still carried the pre-rename `{ capability: 'moderate' }` default hit an error on
  **every** request. The key is now tolerated (ignored) wherever it appears; `:operation`/`:effort`
  are what's read.

### Docs

- README rewritten with an N × N overview, the execution-proxy contract, and a validated
  context-curation showcase. `CLAUDE.md` trimmed to the high-value invariants and gotchas; `AGENTS.md`
  refreshed with current entry points and guardrails.

## [0.12.35] - 2026-06-17

### Fixed

- **Explicit provider failover exhausts all of the provider's instances first** — an explicit `X-Legion-Provider` hint only prepended the provider's first registered instance to the escalation chain, so a failing instance (e.g. one account hitting a provider error) failed straight over to a *different* provider, skipping the provider's other configured instances. `prepend_hinted_provider` now prepends every registered instance of the hinted provider (registry order), so failover stays within the provider — across all its accounts/instances — before ever crossing to another provider. The fallback-chain builders (`build_fallback_resolutions`, `enabled_provider_chain`) also source a sibling instance's model from `Inventory` when it has no configured registry default (e.g. a whitelist-restricted instance whose policy-aware default resolved to `nil`), so such siblings are no longer dropped from the chain.
- **Native offerings attributed to the registry instance, not a generic default** — `Inventory#native_provider_offerings` honored the adapter's self-reported instance (often a generic `default`, because the adapter is not told its registration name) over the authoritative registry instance Inventory was enumerating. That collapsed multiple configured instances of a cloud provider into a single `default` offering. The registry instance now wins, so each configured instance appears as its own offering.
- **Account-scoped errors fail over to a sibling instance and deprioritize the failing one** — the escalation loop's generic provider-error handler called `skip_all_provider_model_instances!`, marking *every* instance of the failing provider+model as tried, and reported a provider-health failure that opened the instance's circuit. So a credit-balance error on one account (`anthropic` instance A) skipped the *other* account (instance B, same model) and crossed to a different provider — making the outcome depend on instance order. Account/instance-scoped errors (credit balance, payment, quota) now (a) skip only the failing instance so failover walks the provider's sibling instances first, and (b) **deprioritize** the failing instance by tripping *its* per-instance circuit (immediate, since the condition is deterministic) without `deny_model` and without penalizing the provider globally — so future requests prefer the healthy sibling and the circuit's cooldown→half_open re-probe auto-recovers the instance once topped up. Model-intrinsic errors still skip all instances of the model to preserve the attempt budget.
- **Fleet lane renders the instance label, not rejects it** — an `instance_id` is a trusted operator label on the internal (datacenter-hosted) `Legion::Transport` RabbitMQ, not secret material, so `Fleet::Lane.offering_key` now *sanitizes* it (`Fleet::Lane.label_segment`) rather than rejecting any label containing a credential-ish word (e.g. an instance named `env_bearer`). The credential denylist still applies to genuinely untrusted values (`boundary`, eligibility facts). `Inventory#add_fleet_lane` also no longer lets a malformed (empty/over-length) label break offering construction — the offering builds without a fleet lane. Previously a credential-word instance name raised `ArgumentError` mid-build and made that instance unroutable.

## [0.12.34] - 2026-06-17

### Fixed

- **Never dispatch a model the provider doesn't offer** — routing could pair an explicit provider with a foreign/stale model (observed: `anthropic` + `qwen3.6-27b`, which Anthropic never offered). Two sources closed: (1) `Router#explicit_resolution` now sources the model from `Inventory` (the SSOT, already whitelist/blacklist-filtered) before any stale registry/tier default, so an explicit provider resolves to a model it actually offers; (2) the executor's no-model fallback no longer drops the global `default_model` onto an unrelated provider — a resolved provider gets *its own* catalog model, and the global default applies only when no provider resolved (or it belongs to the resolved provider).
- **Availability enforces the live catalog for every provider** — the Inventory model-existence gate previously exempted cloud/frontier providers; it now applies to all of them. A `(provider, model)` the catalog doesn't list is rejected (`:model_not_offered`), so a foreign or policy-excluded model can never reach dispatch. Empty/nil catalogs stay permissive (cold-boot safe).

## [0.12.33] - 2026-06-17

### Added

- **Daemon-side model-policy enforcement (compliance)** — `Call::Dispatch.call` now refuses to dispatch a model excluded by a provider's `model_whitelist`/`model_blacklist`, failing closed with the new terminal `Legion::LLM::ModelNotAllowed` error before the provider call (the provider enforces the same policy as a backstop). Provider-raised `lex-llm` `ModelNotAllowedError` is mapped to the same type.

### Fixed

- **A policy-denied model is not an escalation** — both escalation paths (`Inference::Executor#run_escalation_resolution` and `Inference.chat_with_escalation`) now treat `ModelNotAllowed` as terminal: it is re-raised immediately rather than escalated to the next model, and it does not record a health failure, trip a circuit breaker, or deny-record the model. `ModelNotAllowed` is non-retryable.

## [0.12.32] - 2026-06-16

### Fixed

- **Discovery model-divergence false positives** — The divergence warning now treats a configured default as present when a discovered id is a versioned family member of it (e.g. `anthropic.claude-sonnet-4` matches `anthropic.claude-sonnet-4-6`), instead of requiring an exact string or Ollama-style `:` tag. Multi-model cloud providers (Bedrock lists ~90 models) no longer warn on every boot. The warning also reports `discovered_count` and truncates the id list to a sample, so a divergence no longer dumps the full catalog into a single log line.

## [0.12.31] - 2026-06-16

### Changed

- **lex-llm dependency** — Require `lex-llm >= 0.5.3`, the first published release carrying the `Legion::Extensions::Llm::Canonical` types the native dispatch path depends on. Resolves CI `NameError: uninitialized constant Legion::Extensions::Llm::Canonical` when the published gem (rather than a local checkout) is resolved.

### Build

- **RuboCop tooling** — Track `rubocop-legion` main until `0.1.8` (which ships the four `Legion/Framework` N×N guard cops referenced by `.rubocop.yml`, including `NoShapeDuckTyping`) is published; the published `0.1.7` predates those cops.

## [0.12.30] - 2026-06-16

### Fixed

- **Legion routing header precedence** — Client translators now ignore protocol body `model` values for Legion routing and route only from `X-Legion-Provider`, `X-Legion-Model`, `X-Legion-Instance`, and `X-Legion-Tier` preferences.
- **LegionIO alias routing** — The internal `legionio` model alias no longer erases existing provider, instance, or tier routing preferences when normalizing inference requests.
- **Routing preference scoring** — Router hint matches now carry a dominant preference bonus without filtering fallback candidates, so `X-Legion-*` headers bias routing strongly while preserving normal fallback behavior.

## [0.12.29] - 2026-06-16

### Fixed

- **Canonical content-block rendering** — Claude Messages and OpenAI Chat responses now unwrap canonical content blocks before client formatting, preventing Ruby object inspect strings from crossing HTTP response boundaries.
- **OpenAI Chat server tool visibility** — Mixed LegionIO-executed tool failures and client passthrough tool calls now render the server tool result in assistant content while leaving only client tools actionable.

## [0.12.28] - 2026-06-16

### Fixed

- **Canonical tool-loop result propagation** — Native tool loops now attach LegionIO-executed tool results to immutable canonical `ToolCall` objects without Hash mutation, preserving server-resolved source/result state alongside client passthrough tool calls for `/v1/responses`.
- **Tool error result preservation** — Dispatcher failure details now survive native tool result content rendering so failed LegionIO-executed tools surface useful server-side tool output instead of `{}`.

## [0.12.27] - 2026-06-16

### Fixed

- **Context-window escalation** — Provider-wrapped maximum-context-length errors now classify as `ContextOverflow` even when a provider gem reports them as a generic server/provider error, allowing escalation to skip same-tier candidates and seek a larger-context model.

## [0.12.26] - 2026-06-16

### Fixed

- **Legion tool failure diagnostics** — Tool dispatch failure logs now use configurable `llm.tool_error_log_chars` with a 500-character default and prefer structured runtime failure details (`exit_status`, error line, output tail) over generated command prefixes.
- **Legion-executed tool wording** — Native tool-loop logs now report `legion_executed_tools` and `all_legion_executed_tools_failed`, avoiding ambiguous server/client terminology while preserving client wire protocols.

## [0.12.25] - 2026-06-16

### Fixed

- **Codex Responses rendering** — `/v1/responses` now unwraps canonical content-block arrays into plain `output_text` strings for both non-streaming responses and streaming fallback finalization, preventing Ruby object inspect strings from leaking into Codex.

## [0.12.24] - 2026-06-16

### Fixed

- **Codex Responses routing** — `/v1/responses` no longer performs a provider-capability shortcut before routing. Codex requests always run through the router first, then dispatch via upstream Responses only when the resolved provider supports it.
- **Responses escalation dispatch** — Escalation attempts for Responses-origin requests now use upstream Responses for capable providers and fall back to the normal routed chat/stream path for providers without Responses support.
- **Escalation visibility** — Non-primary escalation attempts now log at `WARN` and include previous failure context so actual failover is visible in live logs. Primary attempts remain `INFO`.

## [0.12.23] - 2026-06-16

### Fixed

- **Streaming escalation failover** — Provider switch notifications now build `Legion::LLM::Router::Resolution` with the fully-qualified namespace, preventing `NameError` after the first streaming attempt fails.
- **Auth failure health handling** — Authentication and provider configuration failures now deny the affected provider instance/model and immediately trip that instance circuit instead of waiting for normal error-threshold health decay.
- **Final context preflight** — Direct and Responses dispatch now re-estimate the final provider payload after system enrichment, tool definitions, tool preferences, and thinking options are materialized, raising `ContextOverflow` before submitting an oversized request to the provider.
- **Failed attempt metering** — Escalation attempt metering events now include `status`, `error`, and `provider_submitted` fields so submitted failed calls can be audited without looking like successful zero-token completions.

## [0.12.22] - 2026-06-16

### Added

- **Context token accounting** — `llm_message_inference_metrics` is now the canonical source of truth for all pipeline context token metrics. Every inference request emits a normalized `context_accounting` payload with per-component token estimates covering: loaded history, curated history, curation savings, thinking strip savings, archive savings, context-window enforcement savings, RAG injection, system/baseline prompt, tool definitions, and final estimated context size.
- **`Inference::ContextAccounting` module** — Deterministic char/4 estimator with structured event builder for pipeline instrumentation.
- **Executor instrumentation** — `step_context_load` records loaded/curated/archived history tokens; `ContextWindow` records thinking-strip and context-window enforcement savings; `RagContext` records RAG injection tokens; `ToolInjection` records tool definition payload tokens; system/baseline enrichment tokens recorded at dispatch.
- **Provider reconciliation** — Finalized accounting includes a reconciliation block comparing estimated input tokens against provider-reported input tokens with delta.
- **Metering event enrichment** — `Steps::Metering.build_event` carries the `context_accounting` payload for downstream ledger persistence.
- **Audit event enrichment** — `AuditPublisher.build_event` exposes `context_accounting` as a top-level key for ledger writer convenience.
- **Component status tracking** — Each accounting-producing pipeline step sets its component status (`:observed`, `:not_observed`, `:profile_skipped`) so zero-valued columns are distinguishable from skipped steps.

## [0.12.21] - 2026-06-15

### Added

- **Capability source metadata** — Discovery, rule generation, and availability logs now carry per-capability source tags (`:model_override`, `:instance_override`, `:provider_override`, `:model_metadata`, `:provider_catalog`, `:probe`, `:provider_envelope`, `:default_false`).
- **Conservative router hard gates** — Empty or unconfirmed capability data no longer passes `required_capabilities` checks. Absent means false.
- **Source-aware cold boot** — During `:unknown` discovery status, capabilities must be explicitly confirmed by settings overrides or explicit metadata to satisfy hard gates.
- **Typed routing errors** — `RoutingTooEarly` (425) when discovery not authoritative; `RoutingFailedDependency` (424) when no candidate satisfies hard gates. Replaces generic `EscalationExhausted` for routing-policy failures.
- **Instance resolution enforcement** — `nil` instance on a resolution returns `:instance_unresolved` rejection.
- **Diagnostic logging** — Missing-capability rejections include `sources=thinking:default_false` detail for operator visibility.
- **Discovery schema v3** — `DISCOVERED_MODELS_SCHEMA_VERSION` bumped to invalidate cached entries lacking `capability_sources`.
- **Rule generator source awareness** — Generated rules only include capabilities confirmed by source-tagged offering truth; stale registry metadata no longer blindly merged.
- **Operator contract documentation** — `docs/work/planning/2026-06-15-capability-source-operator-contract.md`.

### Fixed

- Discovery no longer merges stale registry metadata capabilities over live offering data when offerings carry `capability_sources`.
- Tool trigger matching strips `<system-reminder>...</system-reminder>` blocks from its scan text without mutating request history, preventing startup/handoff prompts from triggering broad tool injection.

## [0.12.20] - 2026-06-15

### Breaking

- Routing intent key `:capability` removed; use `:operation` and `:effort`. Supplying `capability:` raises `ArgumentError`.
- Settings `default_intent` must use `effort:`/`operation:` instead of `capability:`.

### Added

- Routing intent separates `effort` (soft preference), `operation` (hard filter), and `required_capabilities` (hard filter).
- Effort levels: `:low`, `:moderate`, `:high`, `:reasoning`. `:medium` normalizes to `:moderate`.
- Thinking is a hard capability only when explicitly requested via thinking config.
- Router chains reject stale registry defaults not present in live discovered offerings.
- Discovery status policy: `:unknown` permissive, `:ok` authoritative, `:empty` rejects, `:unreachable`/`:error` rejects.
- `Discovery::DISCOVERED_MODELS_SCHEMA_VERSION` and `Cache::RESPONSE_CACHE_SCHEMA_VERSION` invalidate stale payloads.
- Multi-instance provider routing: same provider with different instances carries distinct capabilities and availability.
- `Inventory.invalidate_offerings_cache!` public method for discovery refresh actors.
- Per-offering health bridging: discovery reports `:success`, `:error`, `:latency` to `Router.health_tracker`.
- Discovered model entries include `health` and `loaded` fields from live offerings.
- `loaded_model_bonus` scoring (+5) for models confirmed running by provider.
- `resolve.no_rules_matched` warning includes rejection trace breakdown.
- `missing_capability` availability log includes required and available capabilities.
- Determinism and regression spec coverage (`spec/legion/llm/router/determinism_spec.rb`, `multi_instance_spec.rb`).

### Fixed

- vLLM live catalog IDs honored before dispatch; stale `qwen3.6-27b` rejected when only `legion-code-27b-v1` is offered.
- `enabled_provider_chain` includes all registered instances, not just first per provider family.
- `chain_from_defaults` primary resolution carries registered instance.
- `chain_from_intent` dedup includes instance (same-model/different-instance preserved).
- `build_fallback_resolutions` preserves instance directly.
- Last-resort fallback resolutions filtered through live availability.
- `enterprise_privacy_spec` order-dependency fixed.

### Removed

- `Discovery::System.memory_pressure?` (confirmed dead, no production callers).

## [0.12.19] - 2026-06-12

### Fixed
- **Request-payload errors no longer deny models or trip circuit breakers** — `ValidationException` for malformed tool schemas (e.g., `tools.16.custom.input_schema.type: Field required`) is now classified as a request-payload error, not a provider config error. Models are no longer permanently denied for client-side schema bugs. (lib/legion/llm/inference/executor/escalation.rb)
- **HealthTracker honors signal value and logs honestly** — Error handler now uses `payload[:value]` (default 1.0) instead of always incrementing by 1. Already-open circuits no longer re-log fake `closed→open` transitions. (lib/legion/llm/router/health_tracker.rb)
- **Health keying consistency** — All `health_tracker.report` calls now include `instance:` from the resolution, ensuring discovery/escalation/post-request signals accumulate on the same provider/instance key. (lib/legion/llm/inference.rb, lib/legion/llm/inference/executor/escalation.rb)
- **Discovery unreachable trips circuit immediately** — Connection failures during discovery now call `trip_circuit` instead of a `value: 1` report. A boot-time unreachable vLLM is marked `:open` without requiring 3 separate failures. (lib/legion/llm/discovery.rb)
- **Tool schema normalization at canonical boundary** — `Canonical::ToolDefinition.normalize_parameters` guarantees every tool schema has a valid top-level `type`. Prevents Bedrock `tools.16.custom.input_schema.type: Field required` rejections. (lex-llm, legion-llm types/tool_definition.rb)
- **Anthropic translator double-wrap eliminated** — `render_tools` no longer wraps the full JSON schema inside `{type: 'object', properties: schema}`. Passes canonical schemas through directly. (lex-llm-anthropic translator.rb, provider.rb)
- **Provider tool renderers accept canonical ToolDefinition objects** — All provider gems (Gemini, Ollama, Vertex, vLLM, OpenAI-compatible) now use `ToolSchema.extract` instead of calling `tool.params_schema` directly. (lex-llm, lex-llm-gemini, lex-llm-ollama, lex-llm-vertex)
- **Discovery unreachable propagates to legion-llm** — `discover_offerings(raise_on_unreachable: true)` raises transport failures instead of swallowing into `[]`. (lex-llm provider.rb, legion-llm lex_llm_adapter.rb)

### Added
- **Router::Availability oracle** — Single availability filter for routing and escalation. Checks circuit state, denied models, discovery status, context length, and required capabilities before building escalation chains. (lib/legion/llm/router/availability.rb)
- **Legion::LLM::Capabilities module** — Normalized capability alias handling (`:function_calling` → `:tools`, `:stream` → `:streaming`). Shared across Router, Discovery, RuleGenerator. (lib/legion/llm/capabilities.rb)
- **Escalation loop circuit guard** — Open circuits are skipped in the escalation loop (`:half_open` allowed as recovery probe). Empty chains raise `EscalationExhausted` immediately without opening sockets. (lib/legion/llm/inference/executor/escalation.rb)
- **G6 streaming failover hooks** — `StreamAssembler` gains `provider_failed`/`provider_switched`/`safe_replay_snapshot` observer hooks. All client emitters gain `on_tool_call_abort`. Executor accepts `stream_observer:` kwarg. (lib/legion/llm/api/stream_assembler.rb, client_translators/*)
- **Canonical::ToolSchema extractor** — Shared tool schema extraction regardless of input shape (ToolDefinition, Hash, legacy tool). (lex-llm canonical/tool_schema.rb)
- **Provider contract strengthened** — `discover_offerings` requires `raise_on_unreachable:` parameter. Providers must accept canonical `ToolDefinition` objects. (lex-llm provider_contract.rb)

### Removed
- **Legacy non-stateful fallback path** — `try_fallback_or_raise`, `find_fallback_provider`, `fallback_local_providers?` deleted. One provider-switching mechanism: stateful escalation through `Router::EscalationChain`. (lib/legion/llm/inference/executor/routing.rb)

### Changed
- **Settings defaults** — `escalation.enabled: true`, `gaia.advisory_enabled: true`, `context_curation.thinking_eviction: true`, `context_curation.exchange_folding: true`, `streaming.emit_thinking_blocks: true`, `discovery.trip_circuit_on_unreachable: true`, `escalation.skip_open_circuits: true`.
- **Provider capabilities include `:tools`** — All tool-capable providers now emit canonical `:tools` in capability metadata alongside aliases. (lex-llm-openai, lex-llm-gemini, lex-llm-vertex, lex-llm-bedrock, lex-llm-azure-foundry, lex-llm-ollama)

## [0.12.18] - 2026-06-12

### Fixed
- **Anthropic `tool_use.input` regression — must be Object, not JSON string** — The P6 SharedExtractors dedup folded `serialize_args` into a single uniform helper that always returned a JSON string. The two client wire formats are incompatible: Anthropic `/v1/messages` REQUIRES `tool_use.input` (and `server_tool_use.input`) to be an Object; OpenAI `/v1/responses` and `/v1/chat/completions` REQUIRE `function_call.arguments` to be a JSON String. Replaced the uniform helper with two explicit per-format helpers — `args_as_object` (Anthropic) and `args_as_json_string` (OpenAI). Both helpers also defensively coerce degraded provider output (e.g. `1.01` numeric or unparsed JSON string from a qwen3.6-27b run that fell back to plain content) to the format-correct shape — `{}` for Anthropic, `"{}"` for OpenAI — rather than letting an off-spec value reach the wire. Live evidence: `legionio-e2e/results/claude/vllm_multi_turn_*` showed `"input": 1.01` against an Anthropic spec demanding an Object. Sibling check: G24 `server_tool_use.input` (Anthropic) and server `function_call.arguments` (Responses + chat completions) all use the per-format helper. (lib/legion/llm/api/client_translators/{shared_extractors,anthropic_messages,openai_chat,openai_responses}.rb)

### Added
- **Matrix harness oracle: `tool_args_typing_matrix_spec.rb`** — Asserts `tool_use.input is Hash` for Anthropic and `function_call.arguments is String` for OpenAI Responses + chat completions, on three input shapes (normal Hash args, degraded numeric, G24 server-tool block). Verified to fail with the exact regression signature ("got Float: 1.01") when the per-format coercion is reverted. Closes the assertion gap that let 3056 specs pass while the regression shipped to live e2e. (spec/legion/llm/api/matrix/tool_args_typing_matrix_spec.rb, spec/support/fake_provider.rb new `:tool_degraded_args` scenario)

## [0.12.17] - 2026-06-12

### Deprecated
- **Legacy flat API tree under `lib/legion/llm/api/{anthropic,openai,native}/`** — The flat-file route tree is deprecated. `llm.api.use_namespaces` defaults to `true`; setting it to `false` continues to register the legacy chain but now logs a deprecation warning at registration time. The legacy tree (`api/anthropic/messages.rb`, `api/openai/{chat_completions,embeddings,models,responses}.rb`, `api/native/*.rb` flat files) and the `register_legacy` dispatcher will be **deleted in the next minor release**. All routing is consolidated under `api/namespaces/` and the new `api/client_translators/` + `api/stream_assembler.rb` (P5). (lib/legion/llm/api.rb)
- **`Legion::LLM::Inference.ask_direct` is a deprecated shim** — Previously routed through `chat_direct_raw`, an ungoverned path that bypassed metering/audit. Now routes through the governed pipeline via `chat_direct` and emits a `Deprecation.warn_once` warning. Same compliance gap closure as the `chat_direct`/`embed_direct`/`structured_direct` deprecation in 0.12.16. Use `Legion::LLM.ask` instead. (lib/legion/llm/inference.rb)

### Removed
- **Absorbed translator shims** — `lib/legion/llm/api/translators/{anthropic,openai}_{request,response}.rb`, `Legion::LLM::Call::NativeResponseAdapter`, and the per-route thinking/token/tool-call extractor duplicates absorbed by `api/client_translators/` and `api/stream_assembler.rb` are removed.

### Added
- **rubocop-legion guard cops adopted** — Repo-wide enable for `Legion/Framework/NoUnderscorePrefixedKwargs` (G13), `Legion/Framework/NoInlineSettingDefaults` (G13), and `Legion/Framework/NoDirectDispatch` (G16). `Legion/Framework/NoShapeDuckTyping` (R10) enabled scoped to `lib/legion/llm/api/**` and `lib/legion/llm/inference/**`. (.rubocop.yml, Gemfile)
- **CLAUDE.md "LLM Routing Invariants" section (G2)** — Public-safe invariant set: execution-proxy contract (LegionIO tools look server-side to clients, client-side to providers), always-translate (never passthrough), no provider-name conditionals outside translators, thinking never crosses providers, mid-stream failover required, every pipeline exit emits ledger events, the canary prompt.
- **RuleGenerator merges instance-level capabilities into chat rules** — Auto-generated chat rules now carry the provider's instance-level `:tools`/`:streaming`/`:vision` capabilities (e.g. lex-llm-vllm declares `capabilities: %i[completion streaming vision tools]` on its DEFAULT_INSTANCE_TIER) when the per-model offerings hash only surfaces `[:completion]`. Without this, the router logged `resolve.no_rules_matched required_capabilities=[:tools]` on every tool request and fell through to the default-provider chain. `Discovery.discovered_instances` threads `Call::Registry` instance metadata into the grouped instance hash; `RuleGenerator.merged_capabilities` unions per-model and instance-level caps. (lib/legion/llm/discovery.rb, lib/legion/llm/discovery/rule_generator.rb)
- **B3 OpenAI Responses reasoning summary opt-in** — `OpenAIResponses#ensure_reasoning_summary` defaults `reasoning.summary` to `'auto'` when the caller asked for reasoning (effort set) but didn't pin a summary mode. OpenAI's `/v1/responses` lane omits reasoning content otherwise, which left codex→openai cells returning only the message item with no reasoning. (lib/legion/llm/api/client_translators/openai_responses.rb, lib/legion/llm/api/namespaces/openai/responses.rb)
- **Matrix harness regression encoding** — `spec/legion/llm/api/matrix/tool_injection_matrix_spec.rb` asserts that registered LegionIO tools reach the upstream provider's `tools:` kwarg on all three client formats. The cell that previously surfaced this failure live (claude/vllm legionio_tool_injection answering "There is no tool") now fails offline with a deterministic FakeProvider when injection drops out.

### Changed
- **`Legion::LLM::Router` signature cleanup** — Removed unused `**_opts` swallow-splats from `resolve`, `resolve_chain`, `select_candidates`, `chain_from_intent` (no callers passed extra kwargs).
- **`routing.last_resort_{model,provider}` settings** — Replace inline `'claude-sonnet-4-6'`/`:anthropic` defaults in the router's last-resort fallback chain.
- **`telemetry.unknown_model_tag` setting** — Replaces the inline `'unknown'` default in OpenInference span tagging.

## [0.12.16] - 2026-06-11

### Deprecated
- **`chat_direct`, `embed_direct`, `structured_direct` are deprecated shims** — These methods previously bypassed the Inference pipeline (no metering/audit). They are now rerouted through the governed pipeline using a `:system` caller profile that skips governance steps but preserves metering and audit emission. Use `Legion::LLM.chat`, `Legion::LLM.embed`, and `Legion::LLM.structured` instead. The deprecated names will be removed in the next major version. (lib/legion/llm/inference.rb, lib/legion/llm.rb, lib/legion/llm/deprecation.rb)

### Changed
- **scheduling/batch.rb uses governed pipeline** — `Batch.submit_single` now calls `Legion::LLM.chat` with a `:system` caller identity instead of `chat_direct`, ensuring batched requests are metered (lib/legion/llm/scheduling/batch.rb)
- **inference/steps/debate.rb uses governed pipeline** — Debate role calls now use `Legion::LLM.chat` with a `:system` caller identity instead of `chat_direct`, ensuring debate invocations are metered (lib/legion/llm/inference/steps/debate.rb)

### Added
- **Deprecation helper** — `Legion::LLM::Deprecation.warn_once` emits a single `log.warn` per process per method name, thread-safe via Mutex (lib/legion/llm/deprecation.rb)
- **Recursion guard in Executor** — `Thread.current[:legion_llm_in_pipeline]` prevents infinite loops when pipeline steps internally call `chat_direct` (lib/legion/llm/inference/executor.rb)

## [0.12.15] - 2026-06-10

### Fixed
- **Async post-step race condition in test suite** — Disabled `pipeline_async_post_steps` in spec_helper's global `before(:each)` to prevent `ASYNC_THREAD_POOL` from racing with `Settings.reset!` between examples, which caused 4 intermittent `NoMethodError: undefined method '[]' for nil` failures in executor_stream_spec and pre_rollout_integration_spec (spec_helper.rb)
- **knowledge_capture_spec missing build_response** — Added minimal `build_response` to the test harness klass so `current_response` (from PostResponse) can construct a Response object instead of silently failing, which caused the ingest assertion to never fire (steps/knowledge_capture_spec.rb)
- **executor_async_spec stale stub target** — Fixed string-keyed async test that stubbed `Legion::LLM.settings` (unused by production code) instead of setting `Legion::Settings[:llm][:pipeline_async_post_steps]` directly (executor_async_spec.rb)

## [0.12.14] - 2026-06-10

### Added
- **Hint-based router scoring** — `tier`, `provider`, and `model` are now preference hints that bias rule scoring (+50 per matching hint) instead of hard overrides that bypass rule evaluation. This allows the router to apply policy (cost, privacy, health) and fall back to a better local match when the hinted provider is unavailable (router.rb)
- **Context window filtering in router** — `estimated_tokens` is now computed from request messages + conversation history and passed to the router. Rules whose model's `context_length` cannot fit the estimated token count (at 90% threshold) are excluded from candidate selection (router.rb, executor.rb)
- **Model-provider mismatch detection** — When an explicitly specified provider differs from the model's natural provider (e.g. "claude-sonnet-4-6" routed to vllm), the model is swapped to the provider's default to prevent dispatch failures. Auto-resolved providers (from tier/defaults) trust the caller's model choice (router.rb, executor.rb)
- **Provider registry validation in explicit resolution** — Unregistered providers are cleared before tier-based fallback instead of committing to a dead-end resolution (router.rb)
- **Repeat tool call detection in native tool loop** — The tool loop now tracks `(name, args_hash)` pairs and returns early with client passthrough results when repeated calls are detected, preventing infinite loops from stuck tool cycles (native_tool_loop.rb)
- **Preserve recent turns in context curator** — `preserve_recent_turns` setting (default: 2) prevents tool result distillation from the most recent N turns so the model retains full context of recent work (context/curator.rb)
- **Large JSON result summarization** — `summarize_result` now extracts top-level JSON keys from large results (>2000 chars) without full parsing, avoiding ParseError noise from truncated JSON (steps/tool_history.rb)

### Changed
- **Default settings adjustments** — `tool_result_max_dispatch_chars`: 4000→10000, `default_temperature`: 1.0→0.9, `context_curation.tool_result_max_chars`: 2000→10000, `thinking_eviction`: true→false, `exchange_folding`: true→false, `target_context_tokens`: 40000→60000, `conversation.summarize_threshold`: 50000→90000, `conversation.target_tokens`: 20000→60000, `structured_output.retry_on_parse_failure`: true→false (settings.rb)
- **Router no longer short-circuits on tier/provider** — Tier and provider hints flow through rule matching with scoring bonuses instead of bypassing rules entirely. Fallback chain: rule match → explicit resolution → arbitrage (router.rb)
- **Always inject LegionIO tools** — Removed `client_tools_only?` optimization; LegionIO tools (special + extension) are always injected regardless of client passthrough settings. Client passthrough is handled by the tool loop which executes LegionIO tools server-side (executor.rb)
- **Server-side LegionIO tool execution in tool loop** — Tool calls are partitioned into server (LegionIO) and client (passthrough). Server tools execute in-place; client tools are returned without results. LegionIO tool results are populated from `@pending_tool_history` so translators see completed results and avoid `pause_turn` stop reasons (native_tool_loop.rb, steps/tool_calls.rb)
- **Stop reason logic for completed LegionIO tools** — LegionIO tools with results no longer trigger `:pause_turn`; only tools without results (pending execution) pause the turn (steps/tool_calls.rb)

### Fixed
- **merge_defaults crash on nil intent** — Added safe navigation (`&.`) for `transform_keys`/`transform_values` on nil intent in `merge_defaults` (router.rb)
- **structured_output retry_enabled? nil dereference** — Changed `[]` chain to `.dig()` so the setting check survives when the structured_output subtree is absent (call/structured_output.rb)
- **Spec helper provider registration isolation** — Standard providers (anthropic, test, bedrock, openai, ollama, vllm, azure_foundry, gemini, xai) are now re-registered in `before(:each)` after `Registry.reset!` so router resolution works in every test (spec_helper.rb)

## [0.12.13] - 2026-06-05

### Added
- **Runtime caller class detection via caller_locations** — `Transport::Message#encode_message` now walks the call stack to find the class/module that initiated an AMQP publish and injects `runtime_caller_class` into the caller hash. Works for any caller (Legion::LLM::API::Namespaces::Anthropic::Messages, Legion::Gaia::*, etc.) — the class name is derived from the file path so it always matches the actual calling module (lib/legion/llm/transport/message.rb)

## [0.12.12] - 2026-06-05

### Added
- **Caller class and client detection** — `build_server_caller` now emits `runtime_caller_class` (codex, claude-code), `runtime_caller_client` (user-agent), `parent_request_ref` (Codex turn_id for ledger correlation), and `codex_turn_metadata` (parsed X_CODEX_TURN_METADATA JSON) in the caller hash so the ledger can populate caller identity, client attribution, and turn-level request correlation without DB queries at emit time (api/shared_helpers.rb)

## [0.12.11] - 2026-06-05

### Fixed
- **Client request ID and conversation threading** — `/v1/messages` and `/v1/responses` now read `X-Client-Request-Id` from HTTP headers as the request ID instead of always generating new ones. `conversation_id` now uses `Thread-Id` (Codex) or `X-Claude-Code-Session-Id` (Claude Code) so the ledger groups messages from the same client session into one conversation row instead of random UUIDs (api/namespaces/anthropic/messages.rb, api/namespaces/openai/responses.rb)

## [0.12.10] - 2026-06-05

### Fixed
- **OpenAI role normalization** — `:developer`, `:critic`, `:discriminator` roles now map to `:system` for non-OpenAI providers (Anthropic, vLLM, Ollama, Bedrock) so they don't raise `InvalidRoleError`. OpenAI messages preserve the original role because OpenAI natively supports all four. `normalize_role` runs at the adapter boundary per-provider (issue #147) (lib/legion/llm/call/lex_llm_adapter.rb)

## [0.12.9] - 2026-06-05

### Fixed
- **Escalation attempts now individually recorded** — Every escalation attempt emits its own metering and audit events so each provider attempt gets a separate `inference_response` row and `metric` row. Per-attempt events include messages, response content, thinking, tokens, and cost. `emit_error_audit` now includes request messages so the ledger captures `request_json` even on total escalation exhaustion (issue #147) (lib/legion/llm/inference/executor.rb)

## [0.12.8] - 2026-06-05

### Fixed
- **Async thread pool graceful shutdown** — `Legion::LLM.shutdown` now calls `shutdown` + `wait_for_termination(5)` on the executor's `ASYNC_THREAD_POOL` so background curation, reflection, and knowledge capture threads drain cleanly instead of being killed mid-operation (issue #143) (lib/legion/llm.rb)

## [0.12.7] - 2026-06-05

### Fixed
- **Metering events now include request messages and response content** — Fixes 86% empty `request_json` rows in `llm_message_inference_requests` by including `messages`, `response_content`, and `response_thinking` in the metering event payload so the ledger captures complete data on the first synchronous write (issue #146) (inference/steps/metering.rb, inference/executor.rb)

## [0.12.6] - 2026-06-05

### Added
- **Full thinking/reasoning support end-to-end** — Thinking blocks now flow through the entire pipeline: provider adapter accumulates thinking deltas and completed thinking, LexLLMAdapter extracts reasoning from Responses API output items, Anthropic translator emits thinking_content_block and redacted_thinking blocks, and the Response struct carries `thinking` through to all API formats. Anthropic streaming now emits `thinking_delta` and `signature_delta` events with proper content_block_start/stop lifecycle (api/namespaces/anthropic/messages.rb, api/translators/anthropic_response.rb, call/lex_llm_adapter.rb, inference/executor.rb)
- **Responses API thinking + tool calls** — LexLLMAdapter now accumulates thinking (`response.reasoning_text.delta`, `response.reasoning_summary_text.delta`) and tool calls (`response.function_call_arguments.delta`) during Responses API streaming. Hash (non-streaming) responses also extract thinking from reasoning output items and top-level `reasoning.text`. `responses_usage` captures `output_tokens_details.reasoning_tokens` (call/lex_llm_adapter.rb)
- **OpenAI Responses API namespace overhaul** — Rebuilt `/v1/responses` handler with full reasoning, tool call, thinking config, and provider routing support. Extracts `provider`/`tier`/`instance` from headers and body, builds proper routing hash, forwards `thinking` config to Request.build, and emits thinking blocks in streaming responses. Non-streaming path now returns thinking in the response payload (api/namespaces/openai/responses.rb, api/openai/responses.rb)
- **Shared API completion summary logging** — New `log_api_completion_summary` helper in `api/shared_helpers.rb` emits structured completion logs across all API handlers (Anthropic, OpenAI chat, OpenAI Responses, native chat, native inference) with provider, model, tier, tokens (input/output/cache/thinking), latency, tool calls, and stop_reason. Replaces ad-hoc logging in each handler (api/shared_helpers.rb, api/namespaces/anthropic/messages.rb, api/namespaces/openai/responses.rb, api/namespaces/native/chat.rb, api/namespaces/native/inference.rb, api/native/chat.rb)
- **`output_tokens_details` token breakdown** — `Usage` struct now carries `output_tokens_details` (reasoning_tokens). `NativeResponseAdapter` extracts it from provider usage hashes, and `extract_tokens` preserves it in the response tokens hash so downstream metering and API responses can report reasoning token counts (metering/usage.rb, call/dispatch.rb, inference/executor.rb)
- **Tool loop message persistence** — Intermediate assistant/tool messages generated during the native tool loop are now persisted to the conversation store. `persist_tool_loop_messages` stores the intermediate exchanges (tool_use + tool_result pairs) between the original inputs and the final assistant response. `tool_loop_final_tool_calls` extracts tool_calls from the loop's final message for the assistant response record (inference/executor.rb)
- **Client stream error detection** — New `client_stream_error?` predicate detects client-side disconnects (Puma::ConnectionError, EPIPE, closed IOError, ECONNRESET, ECONNABORTED) so escalation avoids retrying when the HTTP client has already disconnected (inference/executor.rb)
- **Tool source resolution from registry** — Client-shaped tool declarations are now reclassified as registry/extension tools when a matching entry exists in `Legion::Settings::Extensions.find_tool`. `request_tool_source` and `resolve_registry_tool_source` look up tools by name (including `raw_name` from sanitized LegionIO dot-notation like `legion.microsoft_teams_create_chain`) and reclassify the source to `:registry` or `:extension` type with proper tool_class, runner, and function metadata. `client_tools_only?` was rewritten to only return true when ALL tools are truly client-side (none resolved to registry) (inference/executor.rb)

### Changed
- **Anthropic Messages API model no longer required** — `validate_anthropic_required!` no longer rejects requests without an explicit `model` field; the executor will auto-select a default. This matches the behavior expected by Claude Code and other clients that rely on server-side model resolution (api/namespaces/anthropic/messages.rb)
- **Settings defaults** — `gaia.advisory_enabled` defaults to `false`, `fleet.enabled` to `false`, `routing.escalation.enabled` to `false`, `routing.arbitrage.enabled` to `false`, `rag.enabled` to `false`, `knowledge_capture.enabled` to `false`. Context window reduced to `128000`, local tool limit reduced to `50` (settings.rb)
- **Empty response detection accounts for thinking** — Anthropic streaming no longer emits an overloaded_error when the provider returns thinking-only content (internal reasoning with no client-visible text). The error check now requires both `tool_calls.empty? && full_text.empty? && full_thinking.empty?` (api/namespaces/anthropic/messages.rb)
- **Streaming stream error resilience** — Anthropic and OpenAI Responses streaming handlers now track `stream_closed` state and handle EPIPE/Puma::ConnectionError gracefully, exiting the stream loop without blowing up Puma (api/namespaces/anthropic/messages.rb, api/namespaces/openai/responses.rb)
- **`provider_supports_responses?` fallback** — When the provider is not yet resolved, falls back to the request's routing hint so the decision can be made before pre-provider steps run (inference/executor.rb)
- **Rubocop directive cleanup** — Removed unnecessary `Metrics/BlockLength` and `Metrics/MethodLength` disable comments throughout API files that no longer trigger violations (api/namespaces/*/). Line-length directives removed where guard-clause style fixes the violation (inference/executor.rb)

### Fixed
- **`Faraday::SSLError` not caught as provider_down** — SSL/TLS errors (certificate failures, handshake errors) were not handled in the provider_down rescue chain. Now `Faraday::SSLError` is caught alongside `ConnectionFailed` and `TimeoutError` in both `execute_provider_request_native` and `execute_provider_request_stream_native`, with audit status `provider_down` (inference/executor.rb)
- **`client_tools_only?` returned wrong result** — The original implementation checked if any tool had `type: :client`, which returned true for mixed client+registry tool sets. Rewritten to check that ALL tools are client-side passthrough (none resolved to registry/extension tool classes). This fixes registry tool injection being suppressed when client and server tools are mixed (inference/executor.rb)
- **Model resolution pins to unregistered remote providers** — `resolve_model_to_local_provider` now requires `Call::Registry.registered?(provider, instance: instance)` to pass before selecting a discovered model as healthy. Prevents pinning to providers like Anthropic when they only exist in the discovery cache (e.g. on a vLLM-only node) (inference/executor.rb)
- **Quality checker thinking handling** — `Quality::Checker` now properly handles responses where content is nil but thinking is present, avoiding false quality failures (quality/checker.rb)
- **RBAC step log level** — Downgraded RBAC step log from info to debug to reduce noise in production logs (inference/steps/rbac.rb)
- **Compatibility alias** — `NativeResponseAdapter` alias now points to the correct nested class under `Call::Dispatch` (compat.rb)
- **Knowledge capture step** — Handles nil thinking gracefully and respects the disabled default setting (inference/steps/knowledge_capture.rb)
- **Post response step** — Properly passes thinking through post-response processing (inference/steps/post_response.rb)
- **Trigger match step** — Now checks `ThinkingExtractor` availability before attempting extraction (inference/steps/trigger_match.rb)
- **Sticky persist step** — Fixed tool call extraction for responses with thinking (inference/steps/sticky_persist.rb)
- **Health tracker** — Removed unnecessary `Lint/DuplicateBranch` rubocop directive (router/health_tracker.rb)
- **Route attempts** — Fixed `route_attempts` tracking for SSLError failures (inference/route_attempts.rb)

## [0.12.6] - 2026-06-05

### Added
- **Full thinking/reasoning support end-to-end** — Thinking blocks now flow through the entire pipeline: provider adapters accumulate thinking deltas and completed thinking, LexLLMAdapter extracts reasoning from Responses API output items, Anthropic translator emits thinking_content_block and redacted_thinking blocks, and the Response struct carries `thinking` through to all API formats. Anthropic streaming now emits `thinking_delta` and `signature_delta` events with proper content_block_start/stop lifecycle (api/namespaces/anthropic/messages.rb, api/translators/anthropic_response.rb, call/lex_llm_adapter.rb, inference/executor.rb)
- **Responses API thinking + tool calls in streaming** — LexLLMAdapter now accumulates thinking (`response.reasoning_text.delta`, `response.reasoning_summary_text.delta`) and tool calls (`response.function_call_arguments.delta`) during Responses API streaming. Hash (non-streaming) responses also extract thinking from reasoning output items and top-level `reasoning.text`. `responses_usage` captures `output_tokens_details.reasoning_tokens` (call/lex_llm_adapter.rb)
- **OpenAI Responses API namespace overhaul** — Rebuilt `/v1/responses` handler with full reasoning, tool call, thinking config, and provider routing support. Extracts `provider`/`tier`/`instance` from headers and body, builds proper routing hash, forwards `thinking` config to Request.build, and emits thinking blocks in streaming responses. Non-streaming path now returns thinking in the response payload (api/namespaces/openai/responses.rb, api/openai/responses.rb)
- **Shared API completion summary logging** — New `log_api_completion_summary` helper in `api/shared_helpers.rb` emits structured completion logs across all API handlers (Anthropic, OpenAI chat, OpenAI Responses, native chat, native inference) with provider, model, tier, tokens (input/output/cache/thinking), latency, tool calls, and stop_reason. Replaces ad-hoc logging in each handler (api/shared_helpers.rb, api/namespaces/anthropic/messages.rb, api/namespaces/openai/responses.rb, api/namespaces/native/chat.rb, api/namespaces/native/inference.rb, api/native/chat.rb)
- **`output_tokens_details` token breakdown** — `Usage` struct now carries `output_tokens_details` (reasoning_tokens). `NativeResponseAdapter` extracts it from provider usage hashes, and `extract_tokens` preserves it in the response tokens hash so downstream metering and API responses can report reasoning token counts (metering/usage.rb, call/dispatch.rb, inference/executor.rb)
- **Tool loop message persistence** — Intermediate assistant/tool messages generated during the native tool loop are now persisted to the conversation store. `persist_tool_loop_messages` stores the intermediate exchanges (tool_use + tool_result pairs) between the original inputs and the final assistant response. `tool_loop_final_tool_calls` extracts tool_calls from the loop's final message for the assistant response record (inference/executor.rb)
- **Client stream error detection** — New `client_stream_error?` predicate detects client-side disconnects (Puma::ConnectionError, EPIPE, closed IOError, ECONNRESET, ECONNABORTED) so escalation avoids retrying when the HTTP client has already disconnected (inference/executor.rb)
- **Tool source resolution from registry** — Client-shaped tool declarations are now reclassified as registry/extension tools when a matching entry exists in `Legion::Settings::Extensions.find_tool`. `request_tool_source` and `resolve_registry_tool_source` look up tools by name (including `raw_name` from sanitized LegionIO dot-notation like `legion.microsoft_teams_create_chain`) and reclassify the source to `:registry` or `:extension` type with proper tool_class, runner, and function metadata. `client_tools_only?` was rewritten to only return true when ALL tools are truly client-side (none resolved to registry) (inference/executor.rb)

### Changed
- **Anthropic Messages API model no longer required** — `validate_anthropic_required!` no longer rejects requests without an explicit `model` field; the executor will auto-select a default. This matches the behavior expected by Claude Code and other clients that rely on server-side model resolution (api/namespaces/anthropic/messages.rb)
- **Settings defaults** — `gaia.advisory_enabled` defaults to `false`, `fleet.enabled` to `false`, `routing.escalation.enabled` to `false`, `routing.arbitrage.enabled` to `false`, `rag.enabled` to `false`, `knowledge_capture.enabled` to `false`. Context window reduced to `128000`, local tool limit reduced to `50` (settings.rb)
- **Empty response detection accounts for thinking** — Anthropic streaming no longer emits an overloaded_error when the provider returns thinking-only content (internal reasoning with no client-visible text). The error check now requires `tool_calls.empty? && full_text.empty? && full_thinking.empty?` (api/namespaces/anthropic/messages.rb)
- **Streaming stream error resilience** — Anthropic and OpenAI Responses streaming handlers now track `stream_closed` state and handle EPIPE/Puma::ConnectionError gracefully, exiting the stream loop without blowing up Puma (api/namespaces/anthropic/messages.rb, api/namespaces/openai/responses.rb)
- **`provider_supports_responses?` fallback** — When the provider is not yet resolved, falls back to the request's routing hint so the decision can be made before pre-provider steps run (inference/executor.rb)
- **Rubocop directive cleanup** — Removed unnecessary `Metrics/BlockLength` and `Metrics/MethodLength` disable comments throughout API files that no longer trigger violations (api/namespaces/*/). Line-length directives removed where guard-clause style fixes the violation (inference/executor.rb)

### Fixed
- **`Faraday::SSLError` not caught as provider_down** — SSL/TLS errors (certificate failures, handshake errors) were not handled in the provider_down rescue chain. Now `Faraday::SSLError` is caught alongside `ConnectionFailed` and `TimeoutError` in both `execute_provider_request_native` and `execute_provider_request_stream_native`, with audit status `provider_down` (inference/executor.rb)
- **`client_tools_only?` returned wrong result** — The original implementation checked if any tool had `type: :client`, which returned true for mixed client+registry tool sets. Rewritten to check that ALL tools are client-side passthrough (none resolved to registry/extension tool classes). This fixes registry tool injection being suppressed when client and server tools are mixed (inference/executor.rb)
- **Model resolution pins to unregistered remote providers** — `resolve_model_to_local_provider` now requires `Call::Registry.registered?(provider, instance: instance)` to pass before selecting a discovered model as healthy. Prevents pinning to providers like Anthropic when they only exist in the discovery cache (e.g. on a vLLM-only node) (inference/executor.rb)
- **Quality checker thinking handling** — `Quality::Checker` now properly handles responses where content is nil but thinking is present, avoiding false quality failures (quality/checker.rb)
- **RBAC step log level** — Downgraded RBAC step log from info to debug to reduce noise in production logs (inference/steps/rbac.rb)
- **Compatibility alias** — `NativeResponseAdapter` alias now points to the correct nested class under `Call::Dispatch` (compat.rb)
- **Knowledge capture step** — Handles nil thinking gracefully and respects the disabled default setting (inference/steps/knowledge_capture.rb)
- **Post response step** — Properly passes thinking through post-response processing (inference/steps/post_response.rb)
- **Trigger match step** — Now checks `ThinkingExtractor` availability before attempting extraction (inference/steps/trigger_match.rb)
- **Sticky persist step** — Fixed tool call extraction for responses with thinking (inference/steps/sticky_persist.rb)
- **Route attempts** — Fixed `route_attempts` tracking for SSLError failures (inference/route_attempts.rb)
- **Health tracker** — Removed unnecessary `Lint/DuplicateBranch` rubocop directive (router/health_tracker.rb)

## [0.12.5] - 2026-06-04

### Fixed
- **dispatch_extension fails when source uses :extension key** — `dispatch_extension` only checked `source[:lex]`, but `check_registry_override` and other callers sometimes set `:extension` instead. Now falls back to `source[:extension]` when `:lex` is absent (tools/dispatcher.rb)
- **dispatch_client attempted server-side execution of client tools** — Client tools (Bash, Read, etc.) now always return `:passthrough` status instead of attempting server-side execution via `ClientToolMethods`. LegionIO should never execute client tools; that's the client's responsibility (tools/dispatcher.rb)
- **OpenAI Responses API ignores explicit provider routing** — Both namespace (`api/namespaces/openai/responses.rb`) and legacy (`api/openai/responses.rb`) handlers only passed `{ model: model }` in the routing hash, dropping `HTTP_X_LEGION_PROVIDER`, `HTTP_X_LEGION_TIER`, and `HTTP_X_LEGION_INSTANCE` headers. Now extracts these headers and body fields, builds a proper routing hash with provider/instance/model, and passes tier via `Request.extra[:tier]` to match the Anthropic Messages handler behavior.
- **Anthropic Messages API drops thinking config** — Both namespace (`api/namespaces/anthropic/messages.rb`) and legacy (`api/anthropic/messages.rb`) handlers never forwarded `body[:thinking]` to `Request.build`. Now passes through unchanged so all providers (Anthropic, Bedrock, etc.) receive the original thinking config. Anthropic provider now handles both `:budget_tokens` and `:budget` keys for compatibility.

## [0.12.4] - 2026-06-04

### Fixed
- **Forced tool choice arguments emitted as text instead of structured tool_use** — When a tool choice is forced (e.g. vLLM/qwen with explicit tool name in user text), the provider may output tool arguments as plain text JSON (`{"file_path": "..."}`) in `delta['content']` instead of structured `delta['tool_calls']`. Added `maybe_synthesize_tool_call_from_content` to both `execute_native_tool_loop` and `execute_native_streaming_tool_loop`: when tool calls are empty but content is valid JSON and a tool choice is forced, parse the text and create a proper tool call. Also added `text_looks_like_tool_json?` guard to Anthropic and OpenAI response translators to skip emitting JSON blobs as text deltas. Client sees native tool_use/function_call blocks instead of raw JSON text (inference/native_tool_loop.rb, api/translators/anthropic_response.rb, api/translators/openai_response.rb, api/anthropic/messages.rb, api/openai/chat_completions.rb)
- **Model discovery pins to unregistered remote providers** — `resolve_model_to_local_provider` found a model in the discovery cache and pinned it to a provider that isn't registered locally (e.g. `claude-haiku-4-5-20251001` → Anthropic on a vLLM-only node). Added `Call::Registry.registered?(provider, instance: instance)` check to the healthy candidate filter so unregistered providers are skipped and the request falls through to `auto_route` (inference/executor.rb)
- **`client_tools_only?` method missing** — Restored `client_tools_only?` in executor to guard explicit tool choice forcing for client passthrough requests (inference/executor.rb, inference/native_tool_loop.rb)

## [0.12.3] - 2026-06-02

### Fixed
- **Escalation retries all instances of a broken provider** — When a `StandardError` fires during an escalation attempt (e.g. a code bug in the provider adapter), the loop previously retried every other registered instance of the same `provider+model` combination before giving up. New `skip_all_provider_model_instances!` marks all chain entries with the same `provider+model` as tried on the first `StandardError`, so escalation immediately advances to a different provider. Transient error paths (rate limit, auth, context overflow) are unaffected (inference/executor.rb)

## [0.12.2] - 2026-06-02

### Fixed
- **Codex CLI `/v1/responses` routing through non-native providers** — `RESPONSES_PROVIDER_FAMILIES` now contains only `:openai` (api.openai.com). All other providers (vLLM, Ollama, MLX, Bedrock, Gemini, Azure, etc.) use `/v1/chat/completions` and must explicitly declare `:responses` in their instance capabilities to opt in. Previously `:vllm` was included, causing `BadRequestError: Invalid request` when Codex routed through a vLLM-backed proxy (call/lex_llm_adapter.rb)
- **`developer` role crash on Responses API input** — The OpenAI Responses API sends `developer` as a higher-trust system role. Both Responses API handlers now map `developer` → `system` before building the message array, preventing `InvalidRoleError` from `lex-llm::Message::ROLES` validation (api/namespaces/openai/responses.rb, api/openai/responses.rb)
- **Non-streaming Responses API path always used `call_responses`** — Sync path now calls `call_executor_sync` which routes through `call` for non-native providers and `call_responses` only when `provider_supports_responses?` returns true (api/namespaces/openai/responses.rb)

### Added
- **`Executor#provider_supports_responses?`** — Public method that checks whether the resolved provider's adapter natively supports the Responses API. Used by the API layer to gate `call_responses` vs `call_stream`/`call` dispatch. Returns false safely when provider resolution hasn't run yet (inference/executor.rb)
- **`Responses.call_executor_sync`** — New method for non-streaming dispatch: routes through `call_responses` when native, otherwise `call` (api/namespaces/openai/responses.rb)
- **`Responses.native_responses_supported?`** — Predicate shared by streaming and sync dispatch paths (api/namespaces/openai/responses.rb)

## [0.11.2] - 2026-06-02

### Removed
- **Legion::LLM::Settings abstraction layer** — Removed `value`, `config_value`, `global_value`, `set_value`, `transport_connected?`, `enterprise_privacy?`, `current_settings`, and `namespace` methods. All settings reads now go directly through `Legion::Settings[:llm]` or `Legion::Settings.dig(:llm, ...)`. The module retains only `default`, `register_defaults!`, `validate!`, and the `*_defaults` class methods.
- **Passthrough wrapper methods** — Removed `routing_settings`, `discovery_settings`, `default_settings_model`, `default_settings_provider`, `llm_settings` and similar indirection methods from Router, Discovery, and Inference modules.
- **String-key dual-lookup** — `config_value` previously tried both symbol and string keys on any hash. All settings are now symbol-keyed; string-key fallback is gone.
- **Deprecated "embeddings" (plural) settings key** — Use `embedding` (singular) only.

### Added
- Default values for `compliance.encrypt_metering`, `compliance.audit_max_messages`, `budget.session_usd`, `rag_guard.evaluators`, `discovery.memory_overhead_factor`, and `structured_output` settings so all accessed keys have registered defaults.

## [0.12.1] - 2026-06-02

### Fixed
- **Provider-scoped discovery refresh** — `Discovery.refresh_discovered_models!` now accepts an optional `provider:` keyword argument. When filtered, only refreshes that provider's models and merges with the existing cache instead of re-querying all providers (discovery.rb)

## [0.12.0] - 2026-06-01

### Fixed
- **cacheable? treated nil temperature as zero** — Added `default_temperature` setting (default 1.0). Requests without an explicit temperature now resolve against the default instead of being treated as `0.0`, preventing non-deterministic responses from being served from cache (inference.rb, settings.rb)
- **ReDoS in infer_tool_name** — Possessive quantifier `\d++` replaced with `\d+` in search detection regex (context/curator.rb)
- **ReDoS in strip_thinking regex** — `[^#\n][^\n]*` double-character-class pattern created exponential backtracking on long non-heading lines (10k-char lines). Replaced with anchored negative-lookahead variant that matches only lines starting with `#+ Thinking` headings. Benchmarked: pathological input drops from potential timeout to <5ms (context/curator.rb)
- **Shell injection in dispatch_client_tool** — Added audit logging for all shell commands executed via native client tools (api/native/helpers.rb)
- **Path traversal in file operations** — Added `validate_client_tool_path` that constrains file_read/file_write/file_edit to working directory, rejecting paths that escape via `..` (api/native/helpers.rb)
- **Text block concatenation loss** — Anthropic translator now joins assistant text parts with `\n\n` separator instead of empty string (api/translators/anthropic_request.rb)
- **Raw part leak in responses_content_part** — LexLLMAdapter no longer returns unnormalized/unsanitized parts; unknown types are converted to `input_text` with serialized content (call/lex_llm_adapter.rb)
- **Metering failures silently dropped** — step_metering now attempts `Metering.spool_event` on publish failure so billing events are spooled to disk instead of lost (inference/executor.rb)
- **Error category extraction always nil** — `extract_error_category_from_attempt` now handles string failures and hash `:error` keys in addition to `:category` (inference.rb)
- **provider_scoped_instance false negatives** — Now checks `Registry.instances_for` before returning nil, only drops instance when provider has other registered instances (inference/executor.rb)
- **build_fallback_resolutions double-exclusion** — Merged two separate exclusion checks into single predicate; `exclude_instance: nil` now only excludes the specified provider+instance combo (inference/executor.rb)
- **find_fallback_provider hardcoded local exclusion** — ollama/vllm fallback exclusion is now configurable via `fallback.allow_local` setting instead of being permanently blocked (inference/executor.rb)
- **extract_content double transform_keys** — Normalizes block keys once up front instead of calling transform_keys 2-3 times per block (api/translators/openai_request.rb)
- **@pending_tool_history data race** — Tool history mutations in step_tool_calls now wrapped in `@pending_tool_history_mutex.synchronize` to match executor's async event emission (inference/steps/tool_calls.rb)
- **Client passthrough tool events never emitted** — `client_passthrough_tool_loop_result` now emits both `emit_tool_call_event` and `emit_tool_result_event` for passthrough tools so they appear in `@pending_tool_history`, fire `@tool_event_handler` callbacks, and generate tool audit events (inference/steps/tool_calls.rb)
- **Thinking tag pattern divergence** — Executor's `strip_thinking_from_history` only handled `<thinking>`/`<think(?:ing)?>` (Anthropic/long form) but not short `<think>` (DeepSeek, Qwen, Ollama, vLLM) or `<thought>` (various models). Added `THINKING_TAG_PATTERN_SHORT` and `THINKING_TAG_PATTERN_THOUGHT` constants, applied all three gsubs so all thinking block variants are stripped before dispatch on every turn (inference/executor.rb)
- **Thinking tag stripping corrupted passthrough content** — Unanchored regex in `strip_thinking_from_history` and `strip_thinking_tags` treated backtick-quoted or mid-content `<think>`/`</think>` references as real thinking blocks, deleting content between them. Replaced regex with string-based `start_with?`/`index` approach that only strips tags at the beginning of a message where providers actually emit them (inference/executor.rb, context/curator.rb)
- **ToolResultEvent unresolved constant** — `client_passthrough_tool_loop_result` referenced `ToolResultEvent` without namespace; Ruby's lexical constant lookup failed in the included module. Qualified as `Executor::ToolResultEvent` (inference/steps/tool_calls.rb)
- **client_tool_methods_spec sandbox failure** — Tests created temp files in `/tmp` which `validate_client_tool_path` correctly rejects. Moved to project-relative `tmp/` directory (spec/api/native/client_tool_methods_spec.rb)

### Changed
- **Removed `llm_setting` abstraction** — All `llm_setting(:key)` calls replaced with direct `Legion::Settings[:llm][:key]` access. The indirection obscured that settings must flow through `Legion::Settings` to pick up dynamic user overrides. Affected: inference/executor.rb, inference.rb, inference/native_tool_loop.rb, inference/prompt.rb
- **`fallback.allow_local` defaults to true** — Local providers (ollama/vllm) are now allowed as fallback targets by default instead of being permanently excluded (settings.rb)
- **Text join separator** — OpenAI translator `extract_content` text blocks now join with `\n\n` instead of empty string for consistency

## [0.11.1] - 2026-06-01

### Fixed
- **Embedding instance selection honored** — Discovery honors a configured `embedding.instance` pin over a higher-tier-ranked empty instance (and skips empty candidates whose resolved model is absent), and `Embeddings.generate`/`generate_batch` resolve that configured instance on the dispatch path instead of falling back to the provider default

## [0.11.0] - 2026-05-31

### Added
- **Comprehensive diagnostic logging** — 28 files across executor, pipeline steps, tool loop, context, router, quality checker with structured `[llm][component] action=verb key=value` format at appropriate severity levels (debug/info/warn)
- **Context window enforcement** — Pre-dispatch compaction triggers at 90% of model's context window, preserving recent turns and aggressively compacting older history
- **Tool result trimming** — Oversized tool results from prior turns trimmed to 4000 chars before dispatch (current turn preserved in full)
- **Thinking block stripping** — Historical `<think>` blocks removed from prior assistant turns before dispatch
- **Empty response guard** — Streaming responses with no text and no tool calls emit `overloaded_error` instead of valid empty message, triggering client retry
- **System prompt: no tool call limit** — Added instruction telling models there is no tool call limit per turn
- **Conversation ID always generated** — API handler generates conv_id when client doesn't provide one; returned via `X-Legion-Conversation-Id` header
- **Metering spool encryption** — Spool file encrypts via `Legion::Crypt` when `:compliance, :encrypt_spool` enabled
- **Audit publisher improvements** — Preserves caller identity, includes agent_id/node_id, extracts provider metrics, hashes truncated conversations

### Fixed
- **Quality checker ignores tool-use responses** — No longer flags empty_response when model returns tool calls with no text content
- **Confidence scoring skips tool-use** — Score=0.0 no longer reported for valid tool call responses
- **Context overflow doesn't trip circuit breaker** — ContextLengthExceededError no longer reports `:error` signal to health tracker
- **HealthTracker deadlock prevention** — `Mutex` replaced with `Monitor` (reentrant) to prevent deadlock when custom handlers call back into report/adjustment
- **Thread pool fallback policy** — Chat/batch pools use `:caller_runs` instead of `:abort` (no silent request drops under load)
- **Bare Thread.new eliminated** — All async work uses managed `ASYNC_THREAD_POOL` with `at_exit` shutdown hooks
- **Conversation#replace preserves internal roles** — `__metadata__` and `__curated__` entries no longer wiped on replace
- **EscalationChain method naming** — `padded_resolutions` renamed to `capped_resolutions` (it truncates, not pads)
- **trigger_tool_limit default mismatch** — Fallback default fixed from 50 to 25 to match settings.rb
- **Debate extract_question string keys** — `m[:role] == :user` changed to `.to_s == 'user'` for mixed-key messages
- **EnrichmentInjector nil safety** — `enrichments` param defaults to `{}` when nil
- **Stop reason preserved from provider** — `message_response` and `chunk_response` extract actual `finish_reason` from raw provider response instead of discarding
- **OpenAI streaming usage stats** — Always included in final chunk (was gated behind `include_reasoning`)
- **Metering identity** — Uses caller identity from request, not process publisher identity
- **Metering request_type** — Derived from request metadata (image/audio/chat), not hardcoded 'chat'
- **Metering actual cost** — Prefers provider-reported cost over local estimate
- **Metering encryption** — `encrypt?` respects `:compliance, :encrypt_metering` setting
- **Audit identity clobbering** — `attributed_event` uses `||=` to preserve caller identity
- **Audit step order** — `post_response` (audit) now runs before `metering` (financial records need supporting evidence)
- **Audit tool spooling** — Failed tool audit events spool to disk instead of silent drop
- **Audit timeline** — Preserves RBAC, classification, billing, confidence decisions
- **Budget cap** — Pre-flight check estimates output tokens (assumes output ≈ input) instead of `output_tokens: 0`
- **Embeddings audit** — POST /v1/embeddings now emits audit event
- **Native chat audit** — Async chat path emits `Audit.emit_prompt` after completion
- **Knowledge capture embedding** — Truncates content to 2000 chars before embedding to prevent ContextLengthExceededError
- **Dedup performance** — O(n²) → O(n×20) via sliding window comparison
- **22 silent rescue swallows** — All `rescue StandardError` without variable capture now log at debug level

### Changed
- **max_tool_calls_per_turn: 50** — New setting (was dead `MAX_TOOL_LOOPS = 10` constant); deferred tool calls get error result telling model to retry
- **max_tool_rounds** — Removed `MAX_NATIVE_TOOL_ROUNDS` constant; reads directly from settings
- **Settings-driven limits** — Redundant fallback defaults removed from `llm_setting` call sites

## [0.10.4] - 2026-05-31

### Fixed
- **TRANSLATION-BUG-01**: Anthropic `tool_result` content blocks preserved as arrays — multimodal tool results (images) no longer flattened to string.
- **TRANSLATION-BUG-03**: Anthropic `stop_reason` properly maps `content_filter`; distinguishes `stop` with/without `stop_sequence`.
- **TRANSLATION-BUG-04**: OpenAI `map_finish_reason` returns `error` for unknown stop reasons instead of `stop` (errors no longer disguised as success).
- **TRANSLATION-BUG-05**: OpenAI `extract_content` preserves `image_url` and non-text content parts — vision input no longer silently dropped.
- **TRANSLATION-BUG-06**: Anthropic streaming `content_block_start` includes tool arguments in `input` field (was empty `{}`).
- **TRANSLATION-BUG-09**: Anthropic system prompt `cache_control` metadata preserved when present — prompt caching no longer silently disabled.
- **TRANSLATION-BUG-10**: Stable `tool_call_id` generated when OpenAI client sends nil — multi-turn tool chains no longer break.
- **TRANSLATION-BUG-11**: OpenAI translator uses symbol roles (`:user`, `:assistant`) matching Anthropic — executor symbol comparisons now work.
- **TRANSLATION-BUG-12**: Unsupported OpenAI tool types (`code_interpreter`, `file_search`) logged at debug instead of silent drop.

## [0.10.3] - 2026-05-31

### Fixed
- **DaemonClient HTTPS support** — `http_get` and `http_post` now set `http.use_ssl = true` when the daemon URL scheme is `https://`. Previously, all daemon communication was plain HTTP, silently failing for HTTPS URLs or sending credentials in cleartext.
- **Context compression guard against preserve_recent: 0** — `auto_compact` now enforces a minimum `preserve_recent` of 1. A value of 0 would compact the entire conversation including the latest messages, producing empty context.
- **Context curator thread safety** — `curate_turn` and `curated_messages` now synchronize on a per-instance `@curation_mutex`. Concurrent turns could race on `@curated_messages`, causing stale or nil curation state.
- **Recursive compaction guard** — `maybe_compact_history` now uses `Thread.current[:legion_compacting]` to prevent infinite recursion when `Context::Compressor.auto_compact` triggers its own LLM summarization call, which would recursively trigger compaction again.
- **Metering::Tokens unbounded memory growth** — `TokenTracker#record` now evicts oldest entries when the store exceeds `MAX_ENTRIES` (10,000). Long-running high-throughput processes would leak memory.
- **Tool timeline index per-call resolution** — `build_tool_timeline_index` now tracks per-tool-name call counts and produces keys like `"read_file:2"` for repeated calls. `build_response_tool_calls` matches each tool call to its corresponding timeline entry, fixing wrong duration/status when the same tool is called multiple times in a round.
- **Streaming escalation quality bypass documented** — Added explicit comment noting that streaming escalation attempts always pass quality check because in-flight stream quality-checking is not supported.

## [0.10.2] - 2026-05-30

### Fixed
- **Registry tool injection disabled for client passthrough** — When `client_tool_passthrough` is enabled and the request has client-sourced tools (Claude Code, Codex, Kai), Legion no longer injects internal registry tools (`exec_filesystem_mv`, `legion-apollo-*`, etc.) into the payload. This fixes the first-turn garbage output where Qwen3 would output raw tool definition JSON instead of responding normally.
- **Explicit tool_choice scanning disabled for passthrough** — The vLLM-specific heuristic that scans user message text for tool names and forces `tool_choice` was matching tool names (e.g., "Workflow") inside Claude Code's system prompt (CLAUDE.md embedded in user content). Now skips for client passthrough and messages longer than 500 chars.

## [0.10.1] - 2026-05-29

### Fixed
- **Anthropic message format translation** — `AnthropicRequest` translator now properly converts `tool_use` content blocks to `tool_calls` arrays and `tool_result` blocks to `role: :tool` messages. This was the root cause of vLLM outputting JSON blobs instead of calling tools — it was receiving malformed messages with raw Anthropic content block hashes in the content field.
- **Streaming tool_use event ordering** — Rewrote namespace streaming to emit tool_use content blocks inline after stream completes. Text `content_block_start` is deferred until actual text arrives, matching real Anthropic API behavior for tool-only responses.
- **Curator current-turn preservation** — `curate_turn` now only curates messages older than the current turn. `apply_curation_pipeline` preserves recent turns by counting user messages (`preserve_recent_turns` setting, default 2). Prevents the model from losing context of its recent work.
- **LexLLMAdapter TypeError flood** — Guarded `text_part_content` and `defined_method_access` against Array inputs. Flattened nested content arrays before iterating.
- **Rescue log levels** — All rescue blocks in inference steps, executor, dispatch, and adapter now use `:warn` or `:error` (never `:debug`). Caught exceptions should be visible.
- **Thinking override removed** — No longer forces `thinking: { enabled: false }` for vLLM with tools. Lets the model use its thinking template properly.
- **Model routing hardcode removed** — Anthropic namespace no longer hardcodes `routing: { model: 'legionio' }`. Uses daemon default_provider/default_model from settings.

### Changed
- **RAG defaults** — `min_confidence` 0.85 → 0.92, `full_limit` 10 → 5, `compact_limit` 5 → 3. Tighter relevance threshold, fewer context injections.
- **AnthropicResponse translator** — `extract_tool_calls`, `format_stop_reason`, `token_count` are now public methods (needed by streaming handler).
- **Message.build debug log removed** — Fired dozens of times per request with no diagnostic value.
- **format_chunk log** — Now includes actual text content and index for debugging stream flow.
- **Curator debug logs** — Show full before/after content (no truncation).
- **Request info log** — Namespace handler logs message count, char count, estimated tokens, and tool count at request start.
- **Stream completion log** — Logs tool_calls count, stop_reason, and text length after streaming.

## [0.10.0] - 2026-05-29

### Added
- **Sinatra Namespace API** — complete API refactor using `sinatra-contrib` namespaces with thin route blocks. Enabled via `settings[:llm][:api][:use_namespaces] = true`.
- **OpenAI-compatible endpoints (full surface):**
  - `POST /v1/responses` — Responses API with typed SSE streaming (Codex CLI drop-in)
  - `GET/DELETE /v1/responses/:id`, `POST /:id/cancel`, `GET /:id/input_items`
  - `POST /v1/chat/completions` — streaming (`data: [DONE]`) and sync
  - `GET/POST/DELETE /v1/chat/completions/:id`, `GET /v1/chat/completions/:id/messages`
  - `GET /v1/models`, `GET /v1/models/:id` — with Anthropic format branching via `detect_client`
  - `POST /v1/embeddings`, `POST /v1/completions` (legacy)
  - `POST /v1/images/generations`, `/edits`, `/variations`
  - `POST /v1/audio/transcriptions`, `/translations`, `/speech`
  - `POST /v1/moderations`
  - `POST/GET /v1/conversations`, CRUD + items
  - `POST/GET /v1/batches`, cancel
  - `POST/GET /v1/files`, content download, delete
  - `POST /v1/uploads`, parts, cancel, complete
  - `POST/GET /v1/vector_stores`, search, files, file batches
- **Anthropic-compatible endpoints (full surface):**
  - `POST /v1/messages` — Messages API with correct SSE event ordering (Claude Code drop-in)
  - `POST /v1/messages/count_tokens` — token estimation
  - `POST/GET/DELETE /v1/messages/batches` — full batch CRUD + JSONL results
  - `GET /v1/models` — Anthropic format via detect_client header branching
  - Anthropic files namespace (standalone deployment mode)
- **Native namespace endpoints** — all `/api/llm/*` routes ported to namespace pattern
- **SharedHelpers module** (`lib/legion/llm/api/shared_helpers.rb`) — extracted from `native/helpers.rb`, shared by both legacy and namespace routes
- **TokenEstimation module** (`lib/legion/llm/token_estimation.rb`) — character-based token counting for `count_tokens` endpoint
- **Client detection** — `detect_client(env)` determines OpenAI vs Anthropic client from headers (anthropic-version, x-api-key)
- **Auth middleware** — now returns format-appropriate error shapes (OpenAI vs Anthropic) based on detected client
- **VectorStore::Storage** — table DDL, cosine similarity, chunk_text utilities for vector store endpoints
- **Codex CLI conformance tests** — verifies exact streaming event order for drop-in compatibility
- **Claude Code conformance tests** — verifies exact SSE event order, tool use, system prompt handling

### Changed
- `sinatra-contrib` added as runtime dependency (>= 2.0)
- `rack-test` added to development dependencies
- API registration now conditional: `use_namespaces: true` uses `Namespaces::Registration`, `false` (default) uses legacy flat routes
- All namespace inference routes go through full 18-step `Inference::Executor` pipeline (Gaia, RAG, metering, audit, escalation, RBAC, tools, etc.)

### Fixed
- Auth before filter returns Anthropic-shaped error for Anthropic clients (was always OpenAI-shaped)
- Anthropic streaming event order: `message_start` now emitted before any `content_block_delta` events
- `/v1/models` path conflict resolved — single handler with client detection branching

## [0.9.54] - 2026-05-29

### Fixed
- API: OpenAI-compatible streaming responses now include `usage` (`prompt_tokens`, `completion_tokens`, `total_tokens`) in the final done-chunk, allowing the Vercel AI SDK `step-finish` event to propagate token counts to clients (fixes empty Tokens display in Kai's response info popup)

## [0.9.53] - 2026-05-29

### Added
- API: OpenAI-compatible endpoints (`/v1/chat/completions`, `/v1/models`, `/v1/embeddings`, `/v1/responses`) are now also available under the `/api/llm/inference/v1/` prefix, allowing Mastra `openai-compatible` providers to use `http://127.0.0.1:4567/api/llm/inference` as the base URL — consistent with the Claude and Codex client routing patches in legion-interlink
- API: auth `before` filter extended to cover `/api/llm/inference/v1/*` in addition to `/v1/*`

## [0.9.52] - 2026-05-27

### Added
- API: `/v1/chat/completions` now has full pipeline feature parity with the native `/api/llm/inference` endpoint — routing, escalation, RAG context injection, Gaia advisory, knowledge capture, tool discovery, sticky runners, confidence scoring, metering, and debate all activate when the relevant fields are provided.
- API: `/v1/chat/completions` accepts extended fields via request body (`conversation_id`, `provider`, `tier`, `instance`, `cwd`, `requested_tools`, `client_tool_passthrough`, `caller`) or via `X-Legion-*` headers (`X-Legion-Conversation-Id`, `X-Legion-Provider`, `X-Legion-Tier`, `X-Legion-Instance`, `X-Legion-Cwd`, `X-Legion-Client-Tool-Passthrough`). Headers take precedence for scalar values.
- API: `/v1/chat/completions` now performs pre-pipeline Gaia ingest (mirrors native endpoint awareness).
- API: `/v1/chat/completions` reasoning/thinking token streaming via `include_reasoning: true` (or `include_thinking: true`). Emits `reasoning_content` delta chunks in OpenAI format. Non-streaming responses include `reasoning_content` in the message body.

### Fixed
- Discovery: `verify_embedding` now checks `model_available?` for Ollama instead of blindly returning true — prevents `can_embed?` from reporting true when the embedding model (e.g. `mxbai-embed-large`) hasn't been pulled on the local node
- Discovery: `detect_embedding_from_registry` now calls `verify_embedding` before setting `@can_embed = true`, closing a gap where registry-declared capability metadata was trusted without verifying the model exists locally

## [0.9.51] - 2026-05-23

### Changed
- Settings: `tool_trigger.client_tool_passthrough` now defaults to `false`; callers must opt in with request metadata or a settings override before non-executable client tools are passed through to providers.

## [0.9.50] - 2026-05-23

### Fixed
- API: native `/api/llm/inference` now debug-logs the exact outward response payload for sync JSON responses and streaming `done` events, making client passthrough tool-call shape visible in runtime logs.

## [0.9.49] - 2026-05-23

### Fixed
- API: native `/api/llm/inference` client tool requests now use the OpenAI Chat Completions `tool_calls` shape with `type: "function"` and `function.name` / JSON-string `function.arguments`, aligning native sync responses and streaming `done.tool_calls` with the OpenAI-compatible endpoints.

## [0.9.48] - 2026-05-23

### Fixed
- API: OpenAI-compatible streaming now emits tool callbacks for both Chat Completions and Responses: `/v1/chat/completions` streams `delta.tool_calls` and finishes with `finish_reason: "tool_calls"`, while `/v1/responses` streams `function_call` output item events and includes them in `response.completed.output`.

## [0.9.47] - 2026-05-22

### Fixed
- API: streaming client passthrough tool calls now stay only on the terminal `done.tool_calls` payload instead of emitting a live `tool-call` event that makes clients wait for an impossible same-stream `tool-result`.

## [0.9.46] - 2026-05-22

### Fixed
- API: returned client passthrough tool calls now keep the existing streaming `tool-call` event name while carrying `clientPassthrough` and `requiresToolResult` metadata, preserving current client execution behavior.

## [0.9.45] - 2026-05-22

### Fixed
- Tools: vLLM explicit tool-choice matching now uses tool-name boundaries, so paths like `/rubymine/...` no longer force the `ruby` tool when the user asked for `git`.

## [0.9.44] - 2026-05-22

### Fixed
- API: streaming client passthrough tool calls now emit `client-tool-call` with explicit client execution metadata instead of a server-execution `tool-call`, preventing clients from waiting for an impossible same-stream server tool result.
- Settings: default client passthrough blacklist now blocks computer-use session/control tools plus Aithena and cron plugin tools so provider calls do not hand off internal UI/plugin controls as executable client tools.

## [0.9.43] - 2026-05-22

### Fixed
- Tools: responses that end on client passthrough after prior server-side tool execution now return the current passthrough tool call instead of replaying the earlier executed tool from pending history.

## [0.9.42] - 2026-05-22

### Fixed
- Tools: native tool-loop follow-up provider calls now include a continuation instruction that tells models to make another available tool call instead of narrating intent after a failed or incomplete tool result.
- API: streamed native tool results now include status and emit `tool-error` when the server-side tool execution failed.

## [0.9.41] - 2026-05-22

### Fixed
- API: streaming inference `done` events now include `stop_reason` and `requires_tool_result` when client passthrough tool calls must be executed and submitted back by the caller, matching the sync response contract and preventing wrappers from treating tool-use turns as final completions.

## [0.9.40] - 2026-05-22

### Added
- Settings: client tool passthrough blacklist now blocks Legion launcher-style client tools such as `legion`, `legionio`, `legionio do`, and `legionio/legion` by default, including sanitized tool-name variants.
- Tools: client `python3` and `pip3` passthrough definitions deduplicate against Legion's native `python` and `pip` special tools when the managed Python runtime is injected.

## [0.9.39] - 2026-05-22

### Added
- Settings: `client_tool_passthrough_whitelist` and `client_tool_passthrough_blacklist` now filter non-executable client tools before native provider dispatch; `client_tool_passthrough` defaults to enabled, explicit API true/false overrides are preserved, the default blacklist blocks `sudo`, `visudo`, and `su`, and the default whitelist is empty.

## [0.9.38] - 2026-05-22

### Fixed
- API: OpenAI Responses upstream dispatch now preserves Responses `input_text` / `output_text` content parts instead of stringifying them through chat-message normalization.
- Providers: native `:responses` dispatch is gated to providers or instances that explicitly support the Responses API, preventing non-Responses providers from receiving `/v1/responses` traffic just because the adapter has a helper method.
- Packaging: `event_stream_parser` is now a direct runtime dependency because `legion-llm` requires it for Responses SSE parsing.

## [0.9.37] - 2026-05-22

### Changed
- API: OpenAI Responses requests now dispatch to upstream `/v1/responses` through a native `:responses` provider capability instead of adapting Responses input through Chat Completions `stream_chat`, preserving upstream Responses streaming usage from `response.completed.response.usage`

## [0.9.36] - 2026-05-22

### Fixed
- Providers: `LexLLMAdapter` now preserves streamed token usage from the upstream `llm-gateway.uhg.com` Responses API payload added in LegionIO/legion-llm#130, including gateway-shaped `usage`, `raw[:data]`, and `raw[:response][:usage]` token fields, so LegionIO `response.completed.usage.input_tokens` no longer collapses to `0`

## [0.9.35] - 2026-05-22

### Fixed
- API: OpenAI Responses streaming now emits the full gateway-compatible SSE envelope format (`{ type:, response:, sequence_number: }` for lifecycle events, `{ type:, item_id:, ... }` for content events), matching `llm-gateway.uhg.com` wire format exactly so Codex CLI accepts the stream
- API: `response.completed` now correctly includes `usage.input_tokens` from `pipeline_response.tokens` via `build_usage` helper; token aliases (`:input`/`:input_tokens`, `:output`/`:output_tokens`) resolved across hash and object-backed payloads
- API: Added missing `response.in_progress` and `response.content_part.*` SSE events to streaming sequence

## [0.9.34] - 2026-05-22

### Fixed
- API: `extract_token` now correctly reads `:input_tokens` / `:output_tokens` hash keys from `pipeline_response.tokens`, fixing `input_tokens: 0` in streaming `response.completed` events (caused Codex CLI `stream disconnected before completion` error)

## [0.9.33] - 2026-05-22

### Added
- API: OpenAI Responses API endpoint (`POST /v1/responses` and `POST /api/llm/inference/v1/responses`) for Codex CLI compatibility
- API: Supports streaming (SSE with `response.*` events), tool declarations, and `instructions` parameter

## [0.9.31] - 2026-05-18

### Added
- Tools: `legion_list_all_tools` pinned special tool for full extension tool discovery with extension/deferred filters
- RAG: debug logging for per-result confidence scores and content_type distribution
- RAG: `exclude_source_agents` setting to filter noisy bulk-ingest sources from context injection
- Settings: `client_tool_passthrough` configurable via `Legion::Settings[:llm][:tool_trigger][:client_tool_passthrough]`

### Changed
- RAG: `min_confidence` default raised from 0.5 to 0.85 (reduces irrelevant context)
- RAG: default exclusion list: teams-api-ingest, unknown, teams-entity-extractor, legion-interlink

### Fixed
- Executor: enrichment injection (system prompt + RAG) cached on first tool loop pass; subsequent rounds reuse cache
- Client tool passthrough: per-request explicit false now correctly disables (was broken by || on false values)
- Tool audit publishing deferred to post-metering flush (async, non-blocking)


## [0.9.30] - 2026-05-16

### Fixed
- Tools: API-submitted client tools are no longer advertised to providers unless callers explicitly opt into client-tool passthrough, preventing incomplete tool calls from ending streaming responses.

## [0.9.29] - 2026-05-16

### Added
- Routing: generated discovery rules now expose `:tools` capability rules for tool-capable models and normalize provider aliases such as `function_calling`/`functions`.

### Changed
- Routing: automatic routing honors top-level `llm.tier_order` before routing-specific tier priority settings.
- Routing: stream requests with injected native tools now require both `streaming` and `tools` model capabilities before selecting a target.

### Fixed
- Router: required model capabilities filter out non-tool-capable candidates instead of selecting a local model that later rejects tool payloads.
- Executor: streaming provider calls now use the escalation chain, so provider errors like "does not support tools" can move to the next routed model.
- Executor: synthetic routing requirements no longer make model-only or explicit-provider requests bypass provider inference or registry defaults.

## [0.9.28] - 2026-05-15

### Added
- API: `/api/llm/models` now surfaces a static `LegionIO` model (`id: legionio`) as the default auto-routing placeholder.

### Changed
- Routing: `model: "legionio"` clears explicit provider/model/instance/tier routing and sends the request through the router chain using the configured default intent.
- Routing: default tier priority now includes `direct` between `local` and `fleet`, and discovery-generated rule scores honor `routing.tier_priority`.

### Fixed
- Prompt dispatch: provider-inferable model-only calls such as `gpt-5.4` infer the provider instead of pairing the model with `llm.default_provider`.
- Executor: provider-tier lookup failures are logged and return nil instead of silently defaulting to `:cloud`.
- LexLLMAdapter: optional content-block accessor fallbacks now capture and debug-log probe errors instead of bare-rescuing them.
- Auto routing: unresolved `legionio` requests now raise a clear provider error instead of falling back to configured defaults.
- Routing: model-only requests stay on provider inference while explicit provider/instance/tier requests still get registry defaults without requiring rule routing.

## [0.9.27] - 2026-05-15

### Fixed
- Router/Executor: provider-scoped instance resolution no longer applies a global `llm.default_instance` to models inferred for another provider; invalid explicit instances now fall back to that provider's registered default instance instead of dispatching to an unregistered `provider/instance` pair.

## [0.9.26] - 2026-05-15

### Fixed
- Discovery: `detect_embedding_from_registry` no longer sets `@can_embed = true` when no model is resolvable — adds `first_embedding_model_for(provider, instance)` as a third fallback scanning the discovered model catalog; returns `false` (allowing legacy probe to run) when all three sources yield nothing (#121)
- RagContext: `positive_integer` no longer raises `TypeError` when `value` is nil or an empty string — adds empty-string guard before `Kernel#Integer()` call so GAIA advisory `context_window: nil` does not abort the inference pipeline (#122)
- LexLLMAdapter: `text_part_content` now handles Anthropic-style `[{type:"text", text:"…"}]` content block arrays — flattens them to plain text instead of calling `.to_s` on the array, preventing Ruby array literals from leaking into provider prompts (#123)
- Embeddings/Discovery: `embedding_config_value` and `embedding_settings` now accept the deprecated plural `"embeddings"` key alongside the canonical singular `"embedding"` key, emitting a deprecation warning; fixes silent misconfiguration when users follow doc examples that used the plural spelling (#124)

## [0.9.25] - 2026-05-14

### Added
- Router: `TIER_RANK` constant — ordered quality ranking of tiers (local → direct → fleet → openai_compat → cloud → frontier)
- Router: `explicit_resolution` promoted to public — callable directly from executor without `send`
- Router: `chain_from_defaults` appends all registered fallback providers after the primary so the chain has real alternatives to escalate to (previously single-entry when a default provider was configured)
- Executor: `run_escalation_resolution` extracted from escalation loop — encapsulates per-attempt dispatch, error rescue, and `tried[]` tracking
- Executor: `skip_same_tier!` — on `ContextOverflow`, immediately skips all remaining same-tier candidates and routes to a higher-tier provider with a larger context window
- Executor: lateral vs. escalation move classification in per-attempt log line (`move=lateral` for same-tier, `move=escalation` for higher-tier)

### Fixed
- Router: `explicit_resolution` handles nil `provider` and nil `tier` without raising `NoMethodError`
- Executor: `build_fallback_resolutions` sorts lateral alternatives (same-tier) before escalation candidates (higher-tier) — tries other instances at the same tier before promoting to a more expensive one
- Executor: deduplication in escalation loop is fully safe — `tried` entry is recorded on all rescue paths and on quality failure
- EscalationChain: `padded_resolutions` no longer pads the list by repeating the last resolution — only real distinct options are tried

## [0.9.24] - 2026-05-14

### Fixed
- API: `instance` from POST body was silently dropped — never forwarded into routing hash
- Executor: Gaia advisory tier assignment no longer overrides explicit `provider`+`instance` from caller
- Executor: `instance` now passed through `routing_resolution_for` to `Router.resolve`/`resolve_chain`
- Executor: `build_default_escalation_chain` now passes resolved provider/instance/model — previously ignored them and built a full auto chain, routing to vllm/fleet instead of the requested provider
- Router: `resolve`/`resolve_chain` accept `instance:` param; short-circuit to `explicit_resolution` when `provider` or `instance` is set (not just `tier`)
- Router: `explicit_resolution` honors caller-supplied instance instead of always pulling from registry; infers tier from `PROVIDER_TIER` when not explicitly given

## [0.9.23] - 2026-05-13

### Added
- Router: `registry_entry_for_provider` for explicit provider model resolution
- Router: model denylist (`deny_model`, `model_denied?`, `excluded_by_denial?`) — config errors auto-deny models
- Executor: config error detection (`CONFIG_ERROR_PATTERNS`) — prevents circuit breaker trips on auth/validation errors
- Executor: step timing hash on response (`metrics.timing`, `metrics.latency_legionio_ms`)
- API: `/api/llm/inference` response includes `provider`, `instance`, `tier`, `metrics`
- API: `/api/llm/providers` surfaces `source` and `credential_fingerprint`
- Inventory: provider-scoped queries skip unrelated providers
- Metering: disk-based JSONL spool when transport unavailable (was dropping events)
- Discovery: `report_discovery_failure` reports connection failures to health tracker
- Providers: `enabled: false` instances not registered; `default_model` in metadata

### Changed
- Router: tier-aware model fallback — global default no longer bleeds across providers
- Inventory: single-source offerings (native_provider preferred over discovery to eliminate duplicates)
- Inventory: dedup normalizes `"default"` instance name
- Discovery: concise connection error log (no stacktrace for unreachable providers)
- Settings: removed `claude` from `native_providers` list

### Fixed
- Cache spec rewritten to use real `Legion::Cache` instead of fragile stubs

## [0.9.22] - 2026-05-12

### Added
- Pin `legion_list_special_tools` before client and registry tools so models can inspect Legion special tools and the current `Legion::Settings::Extensions` inventory.
- Surface special Ruby runtime execution with current process/PATH environment metadata, and add Legion-managed Python and pip tools when `legionio setup python` is available.

### Changed
- Route Python command interception through the same Legion Python runtime detection used by special tool injection.
- Replace ad hoc `/api/llm/inference` tool-payload debug prints with structured debug logging.

### Fixed
- Chunk Ollama embedding requests according to configured model context limits and aggregate chunk vectors so large Apollo knowledge-capture documents do not exceed provider context windows.

## [0.9.21] - 2026-05-12

### Fixed
- Route metering strictly through `legion-transport`, dropping events when transport is unavailable instead of writing metric events to `Legion::Data::Spool`.
- Keep override confidence database access read-only by removing `Legion::Data::Local` upserts from `legion-llm`.
- Stop conversation history and sticky state from writing directly to `Legion::Data` tables.

## [0.9.20] - 2026-05-12

### Added
- Added `llm.gaia.advisory_enabled`, defaulting to `true`, so GAIA pre-request advisory shaping can be disabled without code changes.

### Fixed
- Preserve accumulated streamed native tool-call arguments from lex-llm provider responses instead of rebuilding final responses from partial stream chunks.
- Symbolize extension tool arguments before invoking runner keyword methods so JSON string keys such as `chat_id` satisfy Ruby keyword parameters.
- Match tool triggers from `Legion::Settings::Extensions` registry entries and keep registry tools injectable alongside client tools with better diagnostics.
- Skip trigger matching cleanly when `Legion::Settings::Extensions` is not loaded instead of warning through a rescued `NameError`.
- Accumulate only stream fallback state in the lex-llm adapter instead of retaining every streamed chunk when providers return final messages.
- Apply explicit vLLM tool-name forcing only on the first native tool-loop round, allowing follow-up automatic tool calls after the requested tool returns.
- Ignore absent GAIA advisory context-window limits when sizing RAG retrieval instead of routing nil through debug exception handling.

## [0.9.19] - 2026-05-11

### Added
- `GET /api/llm/tiers` — full RESTful tier hierarchy endpoint with sub-routes: `/:tier`, `/:tier/providers`, `/:tier/providers/:provider`, `/:tier/providers/:provider/instances`, `/:tier/providers/:provider/instances/:instance`, `/:tier/providers/:provider/instances/:instance/models`, `/:tier/providers/:provider/models`. Returns tier availability, provider health, instance details, and model listings in a structured tree.
- `POST /api/llm/inference` now accepts `tier` parameter in request body, passed through to the routing pipeline via `Request.extra[:tier]`. Supports values: `local`, `fleet`, `openai_compat`, `cloud`, `frontier`.
- Request log for `/api/llm/inference` now includes `requested_tier` field.

### Changed
- `GET /api/llm/offerings` response restructured from flat array to grouped hash: `tier → provider → instance → [offerings]`. Individual offering lookup (`GET /api/llm/offerings/:id`) unchanged.

## [0.9.18] - 2026-05-11

### Fixed
- `NativeResponseAdapter` now coerces tool_calls from the Hash-keyed-by-name format (returned by OpenAI-compatible providers via lex-llm) into a flat Array of Hashes, preventing TypeError crashes in `step_tool_calls`, `response_tool_calls`, and the native tool loop when streaming tool-use responses from vllm/ollama.
- `LexLLMAdapter#normalize_messages` merges enriched system content with an existing system message at index 0 instead of prepending a duplicate, preventing vllm "System message must be at the beginning" rejections during gaia narrator ticks.

## [0.9.17] - 2026-05-11

### Fixed
- `total_memory_mb` now fetched exactly once on first access and never re-fetched; hardware memory is static so repeated `sysctl` calls every 60s were wasteful. `refresh!` only clears the available memory cache; `reset!` still clears everything (for tests).
- `trivial_query?` now correctly identifies short/trivial messages: a query is trivial if it matches a known trivial pattern (exact normalized match), or if no custom patterns are configured and the query is short (under `trivial_max_chars`) and a single word. Previously, an empty patterns list caused `.any?` to always return false, so nothing was ever trivial.
- Added `trivial_patterns` helper with configurable defaults (`ping`, `pong`, `ding`, `test`, `foobar`) readable via `rag.trivial_patterns` setting; when custom patterns are explicitly configured, the short-query heuristic is disabled so only listed patterns are treated as trivial.

## [0.9.16] - 2026-05-11

### Fixed
- Renamed `Metering#settings_value` to `extract_hash_value` to fix method shadowing with `Legion::Logging::Helper#settings_value`, which resolves a `wrong number of arguments (given 3, expected 2)` error raised from `instance_log_level` when metering is active.

## [0.9.15] - 2026-05-08

### Fixed
- Normalize structured user message content before RAG query handling, preventing multipart API messages from crashing trivial-query detection or reaching Apollo as arrays.
- Normalize empty string tool-call arguments to `{}` and make sticky tool history tolerate non-hash argument payloads without dropping state writes.
- Pass non-executable API client tool calls through to callers as streaming `tool-call` events instead of dispatching them server-side as failed tool executions.
- Add runtime logging for client tool receipt, native tool injection summaries, registry-injection skips, and returned tool-call SSE emission.

## [0.9.14] - 2026-05-08

### Fixed
- Guard discovery-first provider inference when the lightweight discovery namespace is loaded before the full discovery cache API.
- Clean up publisher-identity review follow-up by making request identity fallback explicit and removing unused caller identity requires.

## [0.9.13] - 2026-05-08

### Fixed
- Allow trigger-matched registry tools to reach native provider dispatch even when `Settings::Extensions` has no always-loaded tools registered.
- Pass native dispatch options as top-level fleet request parameters so fleet providers receive `system`, `tools`, and offering metadata consistently with direct dispatch.

## [0.9.12] - 2026-05-07

### Fixed
- Route LLM AMQP publisher identity, API fallback caller identity, prompt audit attribution, and metering attribution through the local `Legion::Identity::Process` identity instead of trusting request-supplied caller hashes.
- Preserve request caller context separately from publisher identity headers, including prompt audit request caller type, skill events, escalation events, fleet envelopes, reflection ingest metadata, and privacy-blocked audit events.

## [0.9.11] - 2026-05-07

### Fixed
- `infer_provider_for_model` now consults `Discovery.cached_discovered_models` before falling back to static regex patterns, so models reported by registered lex-llm-* providers route correctly regardless of naming convention.
- Add Bedrock vendor prefix detection (`anthropic.`, `meta.`, `mistral.`, etc.) before the Ollama catch-all pattern to prevent Bedrock model IDs like `anthropic.claude-opus-4-5-20251101-v1:0` from being misrouted to Ollama due to the `:` in the version suffix.
- `inferred_provider_tier` now checks `Call::Registry` metadata for the provider's tier before falling back to the static `PROVIDER_TIER` hash.
- Restore `thinking` option in `native_dispatch_chat_options` where provider dispatch expects it.

## [0.9.10] - 2026-05-07

### Fixed
- `normalize_model_for_rules` now passes the `tier` field from each discovered model entry through to `RuleGenerator`, so per-instance tier configuration is no longer silently dropped.
- `RuleGenerator#generate` now prefers a per-model `tier` value from discovery data over the hardcoded `TIER_MAP` provider default, allowing directly-reachable vLLM (and other HTTP-based) instances to route via `:direct` instead of always being assigned `:fleet`.

## [0.9.9] - 2026-05-07

### Fixed
- Initialized sticky-state persistence reads explicitly on cache misses to satisfy static analysis without changing runtime behavior.
- Consume GAIA advisory `tool_hint`, `suppress`, and `context_window` data when building native tool definitions and sizing RAG retrieval, so GAIA advisory outputs affect provider calls instead of only appearing in enrichment summaries.

## [0.9.8] - 2026-05-06

### Fixed
- Fixed Anthropic Messages request normalization for multi-block content.
- Marked API-submitted client tools as non-executable server-side while preserving trusted registry/deferred tool injection.
- Preferred explicit settings overrides over registry MCP overrides.
- Added structured-output parse retries through alternate routes when an escalation route is available.
- Added bounded metering spool writes, disabled-vs-dropped audit results, and warning logs for invalid settings paths and invalid inventory offerings.
- Preserved non-text message content for audit/persistence and extracted string-keyed text blocks correctly.
- Added trackable unknown caller identity defaults for audit/transport envelopes.
- Used provider embedding usage tokens when formatting OpenAI-compatible embedding responses.
- Serialized daemon-client cached state behind a shared mutex.
- Added escalation transport exchange binding for escalation events.

## [0.9.7] - 2026-05-06

### Fixed
- Enabled arbitrage by default, added zero-cost local/fleet offering coverage, and removed the dead `Quality::Checker.model_score` dependency from arbitrage eligibility.
- Skipped debate when fewer than two distinct models are available and captured judge evaluation/confidence separately from the final answer.
- Reused the shared context token estimator for billing preflight cost checks.
- Logged dropped metering emissions at the inference metering call site.
- Added resolved model metadata to routing span attributes.
- Stopped treating standalone email addresses as PII by default while preserving contextual and opt-in email detection.
- Allowed context curation to choose vLLM/MLX local or fleet models for LLM-assisted summarization.
- Routed compressor summarization through standard low-cost/basic intent when no explicit compressor model is configured.

## [0.9.6] - 2026-05-06

### Fixed
- Enforced privacy classification as a forced local routing constraint, even when callers request a cloud tier.
- Made RAG faithfulness failures block caller-visible responses by default and record structured audit data.
- Archived dropped conversation turns into Apollo with conversation-scoped tags and retrieved archived history during RAG context loading.
- Reported escalation quality failures and low-confidence responses to `Router::HealthTracker` as quality signals.
- Persisted conversation sticky state through the database path and restored it after in-memory LRU eviction.
- Counted pending conversation-history and RAG enrichments in token-budget checks before provider dispatch.
- Averaged provider health priority adjustments across instances while preserving worst-state circuit reporting.

## [0.9.5] - 2026-05-06

### Fixed
- Fixed context curator cache invalidation and stored curated-summary replay so compacted messages are used on later turns.
- Persisted curation marker records even when a pass does not rewrite individual messages, allowing structural curation to run for short-message turns.
- Fixed compressor LLM summarization to call `Legion::LLM.chat_direct` with a prompt message instead of the obsolete session-style API.
- Warn and omit misleading zero-dollar cost estimates when provider usage metadata collapses to zero tokens for a known model.

## [0.9.4] - 2026-05-06

### Changed
- Added shared inference step logging helpers and debug-level step enter/complete/failure logs.
- Added safe debug/info instrumentation across inference steps for routing actions, enrichment decisions, tool handling, RAG, skill injection, sticky runner state, billing, classification, debate, post-response audit, and metering emission.

## [0.9.3] - 2026-05-06

### Changed
- Delegated responder-side fleet provider execution, token validation, and provider response publishing to the shared `lex-llm` fleet helpers.
- Kept `legion-llm` as the request-side fleet dispatcher and token issuer while retaining compatibility aliases for old responder constants.
- Bumped the `lex-llm` dependency floor to `>= 0.4.3` for shared responder execution helpers.

## [0.9.2] - 2026-05-06

### Fixed
- Prefer namespaced caller ids over ambiguous display identities when publishing audit, metering, and transport identity metadata.

## [0.9.1] - 2026-05-06

### Changed
- `legion-llm` now owns lex-llm provider registration by scanning loaded provider modules, constructing `LexLLMAdapter` instances, and writing `Call::Registry`.
- Provider rediscovery now rebuilds registry entries after `Call::Registry.reset!`, supporting LegionIO reload/hot-update flows without relying on provider require-time side effects.
- Bumped the `lex-llm` dependency floor to `>= 0.4.1` for pure provider discovery and alias metadata.

### Fixed
- Preserve streaming thinking chunks that providers emit as plain strings.
- Normalize discovered provider instance ids from provider offerings before memory-gate and availability checks.
- Use canonical offering aliases for metering cost estimates and fall back to caller agent metadata for fleet context.
- Preserve extension, string, and top-level caller identity metadata in audit events and transport headers.

## [0.9.0] - 2026-05-06

### Changed
- Added shared provider-owned fleet responder execution support for lex-llm provider gems.
- Moved fleet dispatch defaults to top-level `fleet.dispatch`, removed legacy gateway defaults, and rejected `routing.use_fleet` / `openai_compat.gateways` settings during validation.
- OpenAI-compatible routing now resolves through registered `lex-llm-openai` provider instances instead of gateway interceptor configuration.
- Native dispatch now routes chat, stream, embed, image, and health calls through the canonical lex-llm provider-instance adapter contract.
- Native inference now records direct/fleet route attempts with dispatch path, idempotency key, selected lane, failure reason, and escalation context.
- Native inference and `/api/llm/inference` now strip provider thinking from caller-visible content and expose thinking only through explicit diagnostic fields/events.
- Inventory and provider/model API reads now use cached discovery and non-live provider offerings, so explicit discovery refresh remains the only path that probes provider endpoints.
- Fleet dispatch now publishes shared lex-llm protocol-v2 envelopes with canonical `operation`, `request_id`, `correlation_id`, `idempotency_key`, signed tokens, and strict reply matching.
- Fleet worker handling now validates protocol-v2 envelopes, enforces token/idempotency policy, dispatches local providers through canonical lex-llm methods, and publishes shared lex-llm response/error envelopes.
- Bumped dependency floors to `lex-llm >= 0.4.0` and `legion-transport >= 1.4.14` for shared provider contracts and fleet envelopes.

### Removed
- Removed the gateway interceptor runtime path and gateway metering fallback.
- Retired `Legion::LLM::Transport::Messages::FleetRequest`, `FleetResponse`, and `FleetError` as fleet message authorities in favor of `Legion::Extensions::Llm::Transport::Messages::*`.

## [0.8.51] - 2026-05-03

### Changed
- Native `/api/llm/inference` streaming hides provider thinking deltas by default, with `include_thinking: true` as the explicit diagnostic opt-in.
- Pipeline metering events now carry wall-clock latency, estimated cost, conversation/correlation ids, billing, task, agent, identity, and routing context.
- LLM transport messages now preserve caller identity, credential, and caller type headers from nested caller metadata, top-level identity metadata, and extension callers.

### Fixed
- Prompt audit events now include provider response thinking separately from assistant response content.
- Native lex-llm dispatch now carries provider thinking separately from response content before API responses are emitted.
- Native discovery now normalizes provider offering objects before generating routing candidates, preserving provider instance, tier, capabilities, context length, and parameter metadata.

## [0.8.50] - 2026-05-03

### Fixed
- Native discovery now normalizes lex-llm `ModelOffering` objects before generating routing candidates, allowing auto-rules to populate from provider adapters again.

## [0.8.49] - 2026-04-29

### Changed
- `Settings.register_defaults!` now calls `Legion::Settings.register_library` instead of `merge_settings`, using the idempotent legion-settings 1.4.0 API that prevents double-registration.
- Bumped `legion-settings` dependency floor to `>= 1.4.0`.
- Test stub `Legion::Settings` now exposes `register_library` matching the real 1.4.0 API.

## [0.8.48] - 2026-04-29

### Added
- `ToolDefinition.from_registry_entry` builds tool definitions from `Legion::Settings::Extensions` registry entries.
- `Dispatcher` checks `Settings::Extensions` for tool override resolution; when no matching entry is found it falls back to settings-based MCP overrides (no `Tools::Registry` or `Catalog::Registry` fallback).
- `Executor#add_registry_tool_definitions` reads from `Settings::Extensions` when available, falling back to `Legion::Tools::Registry` for backward compatibility.
- `Steps::ToolDiscovery` discovers tools from `Settings::Extensions` when available, falling back to `Legion::Tools::Registry`.

### Changed
- Bumped `legion-settings` dependency floor to `>= 1.4.0` (requires `Settings::Extensions` module).

## [0.8.47] - 2026-04-29

### Fixed
- Tool-bearing native inference now forwards native tool definitions and runs a bounded native tool loop through `Call::Dispatch` and `Inference::ToolDispatcher`.
- OpenAI-compatible, Anthropic-compatible, and native API tool declarations now use provider-neutral native tool definitions.
- Embedding generation and discovery health checks now route through native `Call::Dispatch.dispatch_embed`.

## [0.8.46] - 2026-04-29

### Fixed
- Pipeline native dispatch now rejects tool-bearing requests that lack native tool-loop support instead of silently dropping tools.
- Escalation exhaustion now raises `EscalationExhausted` consistently when RubyLLM is unavailable, preserving the RubyLLM-absent native failure details in the error message.

## [0.8.45] - 2026-04-29

### Added
- Native LLM API now exposes model-offering inventory at `/api/llm/offerings` and provider-instance inventory at `/api/llm/instances`, matching the routing redesign metadata surface.

## [0.8.44] - 2026-04-28

### Fixed
- Native LLM API caller metadata now uses the unified `Legion::Identity::Request`/`Process` identity path instead of ad-hoc request waterfalls.
- Identity broker credential lookups now include `purpose:` and `context:` metadata so credential grants are auditable.
- Fleet request expiration no longer logs warnings for omitted or blank TTL values, and unified identity caller metadata accepts string-keyed `requested_by` hashes.

## [0.8.43] - 2026-04-28

### Changed
- RubyLLM is now loaded as an optional compatibility layer instead of a router runtime dependency, and native provider dispatch no longer falls back to RubyLLM by default.
- Non-pipeline chat, escalation, provider probes, startup defaults, discovery checks, and compatibility API tool builders now degrade cleanly when RubyLLM is unavailable, routing native direct calls where a registered native provider exists and raising `ProviderError` instead of `NameError` for RubyLLM-only paths.

## [0.8.42] - 2026-04-28

### Fixed
- LLM provider settings snapshots now initialize their fallback source before deep-copying settings, preventing an uninitialized local fallback when snapshot duplication raises.

## [0.8.41] - 2026-04-28

### Fixed
- The router gemspec now depends on the provider-neutral `lex-llm` base instead of installing legacy provider gems (`lex-bedrock`, `lex-claude`, `lex-gemini`, and `lex-openai`) as runtime dependencies.

## [0.8.40] - 2026-04-28

### Fixed
- Streaming inference now uses native lex-llm provider dispatch when the provider layer selects native mode.
- Startup discovery now refreshes local system facts independently of Ollama model refresh, and metering publish now loads its transport message class when connected instead of depending on prior boot order.

## [0.8.39] - 2026-04-28

### Fixed
- OpenAI-compatible, Anthropic-compatible, and native chat API routes now use the same server-resolved caller identity metadata as native inference, preserving audit and metering identity fields across compatibility routes.

## [0.8.38] - 2026-04-28

### Fixed
- `require 'legion/llm'` now loads `legion-settings` when the host has not already loaded `Legion::Settings`, preserving standalone settings defaults and override behavior during LegionIO load-phase initialization.

## [0.8.37] - 2026-04-28

### Fixed
- Router resolutions, health tracking, inventory, native dispatch, inference responses, audit, and metering now preserve optional lex-llm model offering metadata while keeping provider/model fallback behavior compatible with older callers.
- Inventory now consumes lex-llm 0.1.5 `ModelOffering`-style fields from configured settings or native provider adapters when available, exposing offering IDs, model families, canonical aliases, provider instances, and routing metadata without credentials.

## [0.8.36] - 2026-04-28

### Fixed
- Fleet transport now publishes requests through the `llm.fleet` exchange, keeps provider/model in fleet message bodies for workers, and publishes handler replies through the mandatory confirmed fleet response message path.
- Inventory now exposes exact offering lanes and non-secret offering metadata so provider instances can opt into offering-level routing without losing shared fleet lane compatibility.

## [0.8.35] - 2026-04-28

### Fixed
- Fleet lane routing now rejects sensitive or oversized public boundary, eligibility, and offering-instance segments before they can enter routing keys.
- Lex-llm native provider adapters now memoize provider instances and cover streaming, token-count estimation, provider failures, missing namespaces, and non-hash message inputs.
- Local Ollama/vLLM health probes now distinguish malformed base URL configuration from ordinary unreachable services.
- Inventory failures now re-raise programmer/config-shape errors instead of silently returning an empty model list.
- Fleet reply dispatch logging now includes operation tags, JSON parse failures are logged at warning level, and unwired broker return/nack helpers were removed so pending replies rely on the documented timeout path.
- The vLLM thinking patch now rescues only expected settings-shape errors instead of swallowing all runtime failures.

## [0.8.34] - 2026-04-28

### Fixed
- Native lex-llm provider dispatch now preserves injected system instructions when routing through `LexLLMAdapter`.
- Lex-llm bridge configuration now normalizes OpenAI-compatible `/v1` base URLs for `vllm` and `openai` providers while preserving versioned non-OpenAI-compatible endpoints.

## [0.8.33] - 2026-04-27

### Fixed
- `legion-llm` can now bridge loaded `lex-llm-*` provider classes into native dispatch through a `LexLLMAdapter`, allowing the new provider-gem split to participate without duplicating old `lex-*` runner constants.
- Provider-layer defaults now prefer `auto` dispatch and include the new `ollama`, `vllm`, `anthropic`, `openai`, `gemini`, and `mlx` native provider names.
- Inventory now recognizes `mlx` as a local HTTP provider.
- Fleet dispatch now registers reply futures before publishing requests, consumes structured publish results, fails fast on unroutable/nacked/confirm-timeout publishes, and validates reply metadata before fulfilling pending requests.
- `FleetRequest` now opts out of live-request spooling, requires mandatory publish and publisher confirms by default, and includes reply routing fields in the worker payload.
- `FleetResponse` and `FleetError` now publish live replies with mandatory routing, publisher confirms, and no spool/replay.
- LLM transport message IDs are memoized per message instance so AMQP return/confirm correlation sees the same `message_id` that was published.
- Embedding provider/model resolution, provider disable gates, prefix injection, fallback chains, Azure settings, Ollama base URLs, and metering caller context now honor JSON/string-keyed settings in addition to symbol-keyed runtime settings.
- Discovery for Ollama, vLLM, and embedding fallback chains now honors JSON/string-keyed provider, embedding, base URL, model metadata, and refresh TTL settings.
- Inference executor routing defaults, conversation compaction, pipeline escalation, native dispatch, async post-step, telemetry span, tool-loop, and fallback-provider settings now honor JSON/string-keyed settings.
- Module-level inference, prompt dispatch, prompt-cache, debate, and skill-injector settings now honor JSON/string-keyed settings.
- Sticky tool history, trigger matching, and RAG context settings now honor JSON/string-keyed settings.
- Shared settings helpers now normalize string and symbol keys across router, fleet, scheduling, response cache, API auth/defaults, metering, quality, guards, skills, discovery, inventory, daemon, config loaders, and audit checks.
- Shared settings helpers now register defaults through `Legion::Settings.merge_settings(:llm, ...)` and read directly from the canonical `Legion::Settings[:llm]` store so JSON-loaded settings files and runtime overrides remain authoritative.
- LLM cache, response-cache, and tool-confidence paths now prefer connected local cache backends while preserving shared cache fallback behavior.
- Boot, compatibility, Bedrock embedding, transport-connected, identity, RBAC, and API helper paths now use shared LLM settings/logging helpers instead of direct `Legion::Settings`, `Legion::Logging`, and `Legion::Cache` calls.
- LLM transport messages now promote tracing metadata into W3C `traceparent`, `baggage`, and Legion trace headers for fleet/audit/metering correlation.
- Fleet dispatch replies now avoid request-side metadata gates by default and expose both `model` and `model_id` so downstream metering and metadata readers can resolve the model consistently.
- Fleet lane sanitization and vLLM health URL normalization now avoid regex patterns flagged by CodeQL for uncontrolled input.
- The lex-llm provider bridge now loads only the Legion-native `Legion::Extensions::Llm` namespace and no longer probes removed fork-era entrypoints.

## [0.8.32] - 2026-04-27

### Fixed
- Embedding calls now return a clear unavailable-provider error when no embedding provider is configured or detected, preventing RubyLLM from implicitly selecting a chat/default provider.

## [0.8.31] - 2026-04-27

### Fixed
- Embedding calls no longer inherit the chat `llm.default_provider`, preventing vLLM or other chat defaults from receiving embedding traffic unless explicitly configured for embeddings. Fixes #104

## [0.8.30] - 2026-04-27

### Fixed
- Structured output parsing now strips markdown code fences before JSON parse, including retry responses from models that keep returning fenced JSON.
- LLM tool adapter dispatch now symbolizes JSON/string-keyed tool arguments before invoking Ruby keyword-argument tool classes.
- Default routing chains now honor explicit `default_provider` / `default_model` before auto-enabled local providers, preventing Ollama defaults from overriding a configured Bedrock default.
- Provider credential setup now resolves `env://` placeholders consistently for Bedrock SigV4, Anthropic, OpenAI, Gemini, Azure, and vLLM, and unresolved placeholder arrays no longer auto-enable hosted providers.
- Native `/api/llm/inference` responses now flatten structured provider content blocks into plain text for both streaming SSE deltas and non-streaming JSON responses, preventing Anthropic/Bedrock-style block arrays from being stored and replayed as nested JSON-looking assistant replies.
- Native `/api/llm/inference` streaming now emits `thinking-delta` SSE events for provider reasoning chunks without appending those chunks to final assistant content.
- Native `file_read` client tools now extract text from PDFs via `pdf-reader` and return a clear unsupported-binary message for non-text binary files.
- Local providers now cap automatically injected registry tools with `llm.tool_trigger.local_tool_limit`, prioritizing trigger-matched tools before always-loaded tools for Ollama/vLLM requests.

## [0.8.29] - 2026-04-27

### Added
- Bedrock embedding support via `call/bedrock_embeddings.rb` — a `RubyLLM::Providers::Bedrock` monkey-patch (same pattern as `bedrock_auth.rb`) that implements `render_embedding_payload`, `embedding_url`, `parse_embedding_response`, and overrides `embed` for signed transport. Covers Amazon Titan v1, Titan v2 (selectable 256/512/1024 dimensions), and Cohere Embed v3 (English + multilingual).
- Short-circuit guard: when ruby_llm eventually ships native `render_embedding_payload`, the patch becomes inert rather than double-loading the method.
- Trap-and-continue batch semantics for Titan (which is single-text-per-call): `embed_titan_batch` iterates client-side, preserves partial successes on mid-batch failures, logs the failure count via `RubyLLM.logger.warn`, and only raises when 100% of inputs fail.
- Input-size guards: Titan rejects >8k tokens with a billable 400 — we now raise a descriptive `RubyLLM::Error` at ≥45 000 bytes before the wire call. Cohere enforces the 96-texts / 8 KB-per-text documented limits.
- Full spec coverage in `spec/legion/llm/bedrock_embeddings_spec.rb` (probe contract, per-model payload shapes, dimension validation, batch limits, error paths).

### Fixed
- `Legion::LLM::Discovery.find_embedding_provider` can now actually resolve Bedrock when it is the configured fallback. Previously, the discovery probe (`klass.instance_method(:render_embedding_payload)`) raised `NameError` for Bedrock and the fallback chain skipped past it with `[llm][discovery] no embedding provider available` — even when Bedrock was the only reachable embedding provider.

## [0.8.28] - 2026-04-24

### Fixed
- Model/provider mismatch when clients send a model name (e.g., `qwen3.5:latest`) without an explicit provider. The routing paths blindly paired it with `default_provider` (typically `bedrock`), causing provider model lookup failures. Now infers the correct provider from model naming patterns before using the global default.
- `arbitrage_fallback` hardcoded `:cloud` tier and `:bedrock` provider when inference failed. Now uses `PROVIDER_TIER` to resolve the correct tier for the inferred provider.

### Added
- `Router.infer_provider_for_model(model)` — public method that maps model naming patterns to providers. Recognizes Ollama-style models (`:` or `/` in name), Bedrock (`us.*`), OpenAI (`gpt-*`, `o1-*`/`o3-*`/`o4-*`), Anthropic (`claude-*`), and Gemini (`gemini-*`).

## [0.8.27] - 2026-04-24

### Fixed
- vLLM provider sent `developer` message role (OpenAI convention) which Qwen's chat template rejects. Added `Vllm::Chat` module that overrides `format_messages` and `format_role` to always send `system`.
- vLLM provider called `OpenAI::Chat.render_payload` as a module function without provider instance context, causing `NoMethodError` on `openai_use_system_role`. Rewrote to use `super` with instance method overrides.
- Audit events included the full conversation history in every message — quadratic payload growth. Now caps at the last 20 messages (configurable via `compliance.audit_max_messages`). Full conversation reconstructable via `conversation_id`.

### Added
- vLLM `chat_template_kwargs` with `enable_thinking` sent on every request so vLLM separates reasoning into the `reasoning` response field instead of inline `<think>` tags.
- `providers.vllm.enable_thinking` setting (default: `true`). Controls whether thinking is enabled for vLLM requests. Per-request `thinking` param overrides.

## [0.8.26] - 2026-04-24

### Added
- First-class vLLM provider support. vLLM exposes an OpenAI-compatible API and is registered as a new RubyLLM provider (`:vllm`). Configured via `providers.vllm.base_url` in settings. Mapped to `:fleet` tier in the router.
- vLLM discovery via `/v1/models` endpoint. Caches model list with `max_model_len` (context window size) using the same TTL as Ollama discovery. Health checks via `/health` endpoint.
- Context overflow escalation: when vLLM rejects a request due to context length limits (32k on V100 hardware), the executor automatically falls back to cloud/frontier providers.

### Changed
- `find_fallback_provider` in `Executor` now skips all local providers (`:ollama` and `:vllm`) when searching for fallbacks, not just `:ollama`. Ensures context overflow escalates to cloud/frontier.
- `Router::PROVIDER_ORDER` updated: `:vllm` inserted after `:ollama` and before `:bedrock`.
- `default_provider_for_tier(:fleet)` returns `:vllm` when vLLM is enabled, falls back to `:ollama`.

## [0.8.25] - 2026-04-24

### Fixed
- `StructuredOutput.generate`, `handle_parse_error`, and `retry_with_instruction` used hash-style access (`result[:content]`, `result[:model]`) on the return value of `chat_single`, but `chat_single` returns a `RubyLLM::Message` object which only supports method access (`.content`, `.model_id`). All four access sites now use `respond_to?` duck-typing so both hash and Message objects work. Visible as `undefined method '[]' for an instance of RubyLLM::Message` in Apollo's `llm_detects_conflict?` and any structured output caller using non-schema-capable models (e.g. ollama/qwen).
- `Call::Embeddings.generate` crashed with `NoMethodError` on `.size` when `response.vectors` was a flat array (`[0.007, ...]`) instead of nested (`[[0.007, ...]]`). RubyLLM's OpenAI provider unwraps single-input embedding responses. Added `normalize_vectors_first` to detect and handle both flat and nested vector formats before dimension enforcement.

## [0.8.24] - 2026-04-23

### Fixed
- All AMQP transport messages (audit, metering, tool, escalation) now include identity headers (`x-legion-identity`, `x-legion-credential`, `x-legion-hostname`) extracted from the `caller` field. Previously only prompt audit events carried identity in the body — tool audit and metering messages had no identity at all.
- Embedding metering events now include `caller` context.
- Non-pipeline `chat_single` metering events now include `caller` context from kwargs.

## [0.8.23] - 2026-04-23

### Fixed
- `Call::StructuredOutput` parse-retry path passed `messages:` (plural) to `chat_single` which only accepts `message:` (singular), leaking the unknown kwarg into the provider chat call. Visible as repeated "unknown keyword: :messages" warnings during dream cycle contradiction detection. Flattened instruction + messages into a single string via `extract_user_content`.

## [0.8.22] - 2026-04-22

### Fixed
- Error paths in `Executor#run_provider_call_single` and `#step_provider_call_stream` now emit audit events (`Audit.emit_prompt`) before re-raising `RateLimitError`, `ProviderError`, and `ProviderDown`. Previously these errors produced no audit trail.
- Escalation exhaustion (`EscalationExhausted`) in the pipeline executor now emits an audit event with `status: 'escalation_exhausted'` before raising.
- `assert_external_allowed!` in the Inference module now emits an audit event with `status: 'privacy_blocked'` before raising `PrivacyModeError`, so enterprise privacy blocks are observable in the audit trail.
- `step_metering` in `Executor` now passes `request_id:` and `caller:` to `Steps::Metering.build_event` so every metering event carries caller identity and request correlation.
- `Steps::Metering.identity_fields` updated to include `request_id` and `caller` fields in the emitted metering event payload.
- `Call::Embeddings.generate` now emits a metering event via `Metering.emit` after each successful `RubyLLM.embed` call, covering the previously unmetered embedding path.
- `chat_single` in Inference now calls `emit_non_pipeline_metering` after a direct (non-pipeline) `session.ask` so token usage is recorded when the pipeline is disabled.
- `Call::StructuredOutput.generate` now logs `info` on successful parse and `warn` on `JSON::ParserError` for observability.

## [0.8.21] - 2026-04-22

### Fixed
- Tool audit events are now published to `llm.audit` exchange via `Audit.emit_tools` after each tool execution completes. Previously `emit_tools` was defined but never called — the `llm.audit.tools` queue was always empty.
- Metering events now include `request_type: 'chat'` so the routing key is `metering.chat` instead of `metering.` (empty suffix).

## [0.8.20] - 2026-04-22

### Fixed
- `tool_trigger_defaults[:tool_limit]` raised from 10 to 25. The v0.8.19 reduction from 50→10 was too aggressive — extension tools (Teams, etc.) are only injected via trigger matching, and a limit of 10 crowded them out when multiple extensions matched.

## [0.8.19] - 2026-04-22

### Fixed
- `Skills::Base#emit_event` passed a positional Hash to `Legion::Events.emit(**payload)`, causing `ArgumentError` on every skill activation. Now uses keyword splat correctly.
- `file_edit` client tool crashed with `TypeError: no implicit conversion of nil into String` when the LLM passed nil `old_text`/`new_text`. Now returns an error message to the LLM instead of crashing.
- `tool_trigger_defaults[:tool_limit]` reduced from 50 to 10 to prevent trigger word matching from injecting dozens of unrelated extension tools on normal user messages.

## [0.8.18] - 2026-04-22

### Fixed
- API caller identity no longer hardcoded as `api:inference`. The inference route now resolves the actual user via `env['legion.principal']` (from Identity::Middleware), `Legion::Identity::Process` (LDAP/Kerberos), or OS username (with email domain stripped). Adds `username` and `hostname` to the `requested_by` hash in audit trails.

## [0.8.17] - 2026-04-22

### Added
- Audit events now include `system_prompt` (full text sent to provider), `injected_tools` (list of tool names injected), and `identity` (extracted user identity from caller).

### Fixed
- `tokens` field in audit events was serialized as a `#<data ...>` inspect string instead of a proper hash. Now calls `.to_h` on Data.define objects.
- `enrichments` in audit events now compacted: array values (e.g. GAIA valence history) reduced to their last element.
- `timeline` in audit events filtered to only provider, escalation, and tool execution events — diagnostic trace entries (tracing:init, rbac, context:stored, etc.) are stripped.

## [0.8.16] - 2026-04-22

### Fixed
- Provider bad-request and context-length errors now trigger the provider retry chain instead of bubbling up as unhandled 500s. Both `run_provider_call_single` and `step_provider_call_stream` retry on the next available provider before giving up.
- Resolved provider/model is now logged (`log.info`) in `step_routing` so provider errors can be diagnosed from daemon logs without relying on SSE done events.

### Changed
- Extracted `try_fallback_or_raise` helper from duplicated retry logic in both rescue chains, reducing the auth/bad-request/context-overflow fallback pattern to a single call each.

## [0.8.15] - 2026-04-22

### Changed
- **5-tier routing model**: restructured from 3 tiers (local/fleet/cloud) to 5 tiers (local/fleet/openai_compat/cloud/frontier). Anthropic and OpenAI are now `:frontier` (direct API); Bedrock, Azure, Gemini are `:cloud` (managed providers). New `:openai_compat` tier for user-configured OpenAI-spec gateways.
- `Resolution`: added `frontier?`, `openai_compat?`, and `external?` predicates.
- `TierAssigner`: `user:*` and critical/high priority requests route to `:frontier` instead of `:cloud`.
- `GatewayInterceptor`: intercepts both `:cloud` and `:frontier` tiers, preserving original tier.
- Privacy enforcement (`assert_external_allowed!`) blocks all external tiers (cloud + frontier + openai_compat), not just cloud. `never_cloud` constraint now blocks both `:cloud` and `:frontier`. New `never_external` constraint blocks all three external tiers.
- `resolve_chain` fallback defaults changed from `:cloud`/`:bedrock` to `:frontier`/`:anthropic`.

## [0.8.13] - 2026-04-22

### Fixed
- Escalation loop now feeds `Router.health_tracker` with an `:error` signal on every failure so the circuit breaker trips when a provider is consistently down — auth failures, rate limits, and general errors all count.
- `AuthError` and `PrivacyModeError` in escalation are logged with `handled: true` so they appear in logs as gracefully-handled failures rather than uncaught exceptions.
- `RateLimitError` in escalation is handled the same way (was previously re-raised, aborting the entire chain).
- Extracted `attempt_escalation` and `record_escalation_failure` from `run_provider_call_with_escalation` to keep the method within Rubocop length limits and make each responsibility clear.

### Changed
- `CodexConfigLoader`: refactored to extract `read_config` helper (eliminates duplicate file-exist checks in `load` and `read_token`); added `read_openai_api_key` and `read_openai_credential` accessors for the multi-source credential probing chain.

## [0.8.12] - 2026-04-22

### Changed
- `ClaudeConfigLoader`: `settings_path` and `config_path` are now read from `Legion::LLM.settings.dig(:claude_cli, ...)` instead of hardcoded constants, making both paths configurable. `SECRET_URI_PATTERN` remains a constant — it's a protocol definition, not a runtime knob. Corresponding settings keys added to `Legion::LLM::Settings.claude_cli_defaults`.

## [0.8.11] - 2026-04-22

### Added
- Multi-source credential detection for all providers: `credential_available_for?` checks resolved env vars, not raw `env://` URI strings, so providers aren't falsely auto-enabled when the env var is unset.
- `probe_provider_credentials`: when multiple API keys exist for a provider (e.g. both `OPENAI_API_KEY` and `CODEX_API_KEY`), each candidate is tested in order and the first working key is committed; provider is disabled if all fail.
- `probe_via_model_list`: uses `RubyLLM::Provider.list_models` (a cheap GET with no token cost) to validate credentials before falling back to a lightweight chat probe.
- `recover_openai_with_codex`: automatically attempts Codex bearer-token fallback when all direct OpenAI keys fail.

### Fixed
- `configure_bedrock`/`configure_anthropic`/`configure_openai`: use `resolve_setting_reference` to unwrap `env://` placeholders before passing to RubyLLM config, preventing "key not found" errors when env var is absent.
- `ClaudeConfigLoader.apply_api_keys`: removed early-return pattern that prevented Bedrock bearer token import from running when no OpenAI key was found.

## [0.8.10] - 2026-04-22

### Changed
- `compliance_defaults`: `classification_scan` and `encrypt_audit` default to `false`; classification is opt-in, audit encryption is opt-in.
- `tool_trigger_defaults`: `scan_depth` raised to `10` (was `2`), `tool_limit` raised to `50` (was `10`).
- `trigger_match.rb`: hardcoded `|| 2` fallback updated to `|| 10` to match new setting default.

## [0.8.9] - 2026-04-22

### Fixed
- Classification spec: wholesale `Legion::Settings[:llm] = {...}` replacements converted to key-level writes (`[:llm][:default_provider] = :x`) to prevent wiping sibling settings.
- Audit `encrypt?` specs: updated to test toggle behavior (`false` by default, `true` when `encrypt_audit` setting is enabled) instead of expecting always-on.
- Trigger match spec: updated scan_depth expectation and before-block to match new defaults.

## [0.8.8] - 2026-04-22

### Changed
- `Legion::LLM.settings` now calls `Legion::Settings[:llm]` directly — dead `const_defined?('Settings')` branch and `Settings.default` fallback removed. No explicit `require 'legion/settings'` is needed in `llm.rb` because `legion-settings` is a gemspec dependency and is always activated by Bundler before `legion-llm` is required.
- `settings.rb` bootstrap call simplified from a guarded `begin/rescue` block to a direct `Legion::Settings.merge_settings(...)` call for the same reason.

## [0.8.7] - 2026-04-22

### Changed
- Eliminated scattered constants and duplicate settings files across the codebase:
  - `Skills::Settings` module deleted — defaults moved into `Legion::LLM::Settings.skills_defaults`; `Skills.start` no longer calls `Settings.apply` (merge happens at load time via the standard settings bootstrap)
  - `Fleet::Dispatcher` `DEFAULT_TIMEOUT`/`TIMEOUTS` constants removed — `resolve_timeout` now reads directly from `Legion::LLM.settings.dig(:routing, :tiers, :fleet, :timeouts, ...)`; dead `defined?(Legion::Settings)` guard removed
  - `Call::Embeddings` `PROVIDER_EMBEDDING_MODELS`, `TARGET_DIMENSION`, `OLLAMA_CONTEXT_CHARS`, `OLLAMA_DEFAULT_CONTEXT_CHARS`, `PREFIX_REGISTRY` constants removed — replaced with `target_dimension`/`embedding_settings` helpers reading from `settings[:embedding]`; `embedding_settings` corrected to use `Legion::LLM.settings` instead of bare `Legion::Settings.dig(:llm, :embedding)`
  - `Cache::Response` `DEFAULT_TTL`, `SPOOL_THRESHOLD`, `SPOOL_DIR` constants removed — replaced with private `default_ttl`/`spool_threshold`/`spool_dir` helpers reading from `settings[:prompt_caching][:response_cache]`
- `Settings.embedding_defaults` expanded: added `anthropic`/`gemini` to `provider_models`, added `ollama_context_chars`, `ollama_default_context_chars`, `prefix_registry`
- `Settings.prompt_caching_defaults.response_cache` gains `spool_threshold_bytes: 8MB`

## [0.8.6] - 2026-04-22

### Changed
- `Legion::LLM::Settings` is now the canonical module — content moved from `Legion::LLM::Config::Settings` directly into `lib/legion/llm/settings.rb`. The `Config::Settings` indirection and `lib/legion/llm/config/settings.rb` are removed. `service.rb` and any external callers using `Legion::LLM::Settings.default` continue to work unchanged.

## [0.8.5] - 2026-04-22

### Fixed
- All compliance settings now have explicit defaults defined in `Config::Settings.compliance_defaults` (merged under `llm.compliance`): `classification_scan`, `encrypt_audit`, `phi_block_cloud`, `cloud_providers`, `redact_pii`, `redaction_placeholder`, `strict_hipaa`, `default_level`. Previously these keys were read via `dig` with no guaranteed defaults.
- `Steps::Classification` now reads compliance settings via `Legion::LLM.settings.dig(:compliance, ...)` (consistent with all other llm settings) instead of bare `Legion::Settings.dig(:compliance, ...)` which targeted the wrong path.
- Removed dead `defined?(Legion::Settings)` guards in `Steps::Classification` — `legion-settings` is a hard dependency and is always present.

## [0.8.4] - 2026-04-22

### Fixed
- `Inference::Executor` now normalizes content-blocks arrays (`[{type: "text", text: "..."}]`) to a plain string before passing to `session.ask`. Previously the raw array was forwarded to RubyLLM, which serialized it as `{ type: 'text', text: [{...}] }` — an invalid Anthropic API payload causing HTTP 400 on every request when the Interlink sends structured content blocks.

### Added
- Audit encryption is now configurable: set `llm.compliance.encrypt_audit: true` in settings to encrypt payloads on the `llm.audit` exchange. Defaults to `false` (plaintext). Applies to `PromptEvent`, `ToolEvent`, and `SkillEvent`.

## [0.8.3] - 2026-04-22

### Fixed
- `EscalationEvent#routing_key` was called as a class-level DSL on load, raising `NoMethodError` and preventing `LLM::Transport.load_all` from completing. Converted to instance method to match all other message classes.
- Spec stub for `Legion::Transport::Message` also used the class-level DSL pattern, masking this bug. Updated to instance method.

## [0.8.2] - 2026-04-22

### Fixed
- `Escalation` exchange used class-level `exchange_name`/`exchange_type` DSL which doesn't exist on `Legion::Transport::Exchange`, raising `NoMethodError` at require time. Converted to instance methods `exchange_name` / `default_type`.
- `Legion::Settings[:llm][:connected]` writes were hitting an ephemeral overlay-merged hash copy; switched to `Legion::Settings.loader.settings[:llm][:connected]` to persist through restarts.

## [0.8.0] - 2026-04-21

### Changed
- BREAKING: Module hierarchy restructured — see compat.rb for full alias list
- Dead `lex-llm-gateway` references removed
- `hooks/metering.rb` + `hooks/cost_tracking.rb` collapsed into `Metering.install_hook`

### Added
- OpenAI-compatible API: POST /v1/chat/completions, GET /v1/models, POST /v1/embeddings
- Anthropic-compatible API: POST /v1/messages
- Config-driven /v1/ auth: settings[:llm][:api][:auth]
- Backward compat aliases via compat.rb with deprecation warnings

## [0.7.15] - 2026-04-20

### Added
- PHI cloud provider gate: `compliance.phi_block_cloud` (default: `false`) blocks restricted-classified requests from cloud providers when enabled. Warns on permit when disabled. Cloud provider list configurable via `compliance.cloud_providers`. Fixes #72

## [0.7.14] - 2026-04-20

### Added
- PII/PHI redaction mode: `compliance.redact_pii` (default: `false`) replaces detected patterns with configurable placeholder token before pipeline continues. Placeholder configurable via `compliance.redaction_placeholder` (default: `[REDACTED]`)
- `compliance.strict_hipaa` setting (default: `false`): when enabled, scans all 12 HIPAA patterns; when disabled, scans only core 3 (SSN, email, phone) for lighter processing. Closes #73

## [0.7.13] - 2026-04-20

### Fixed
- Classification step now always runs the PII/PHI scan, even on unclassified requests — defaults to `:public` baseline. Configurable via `compliance.default_level` (default: `:public`) and `compliance.classification_scan` (default: `true`). Fixes #70

## [0.7.12] - 2026-04-20

### Fixed
- RBAC step now respects `rbac.fail_open` setting (default: `true`) when `Legion::Rbac` is unavailable. Fleet callers are always blocked. Non-fleet callers are permitted with a warning when `fail_open` is true, or blocked with 503 when false. Fixes #69

## [0.7.11] - 2026-04-20

### Fixed
- RAG faithfulness check now logs a warning when RAG context is present but no `Hooks::RagGuard` is registered, instead of silently skipping. Fixes #71
- RAG faithfulness failure now logs at warn level in addition to appending to pipeline warnings array

## [0.7.10] - 2026-04-20

### Fixed
- `configure_anthropic` now passes `base_url` through to RubyLLM (`anthropic_api_base`) when present, enabling custom API gateways and proxies. Fixes #68
- `configure_openai` now passes `base_url` through to RubyLLM (`openai_api_base`) when present, for consistency with Anthropic and Ollama providers
- `configure_gemini` now passes `base_url` through to RubyLLM (`gemini_api_base`) when present, for consistency with Anthropic and Ollama providers

## [0.7.9] - 2026-04-18
### Added
- Expanded PII/PHI classification to cover 12 HIPAA Safe Harbor identifier patterns (was 3) and 20 PHI keywords (was 11). Partial fix for #73

### Fixed
- `web_fetch` client tool now delegates to `Legion::CLI::Chat::WebFetch.fetch` instead of bare `Net::HTTP.get` — gains SSL, redirect following, HTML-to-markdown conversion, and `maxLength` truncation (LegionIO/LegionIO#153)
- Added `web_search` client tool dispatch via `Legion::CLI::Chat::WebSearch.search` — previously fell through to generic "not executable server-side" error (LegionIO/LegionIO#154)

## [0.7.8] - 2026-04-17
### Fixed
- Guard `Embeddings.generate` against providers that don't support embeddings before calling `RubyLLM.embed` — prevents noisy `NoMethodError: undefined method 'render_embedding_payload'` warns when Bedrock (or Anthropic) is the active provider

## [0.7.7] - 2026-04-15

### Added
- Sticky runner tool injection: deferred tool runners stay injected for N human turns (trigger tier) or N deferred tool executions (execution tier) after activity, preventing the LLM from falling back to `legion_do` on follow-up messages
- Tool call history: every tool call is appended to a per-conversation enrichment block so the LLM can reference prior results (e.g. "the issue I created was #142")
- `Steps::StickyRunners`, `Steps::ToolHistory`, `Steps::StickyPersist` pipeline steps
- `ConversationStore#read_sticky_state` / `#write_sticky_state` for in-memory per-conversation state
- `Steps::StickyHelpers` shared settings helpers

## [0.7.6] - 2026-04-14

### Added
- `DaemonUnavailableError < LLMError` error class for fleet fail-closed semantics
- Metering wired as explicit pipeline executor step (`:metering` in STEPS)
- Router `exclude:` parameter — provider-keyed hash for anti-bias model exclusion (step 4.6 in `select_candidates`)
- `thinking:` forwarded to RubyLLM provider via `ruby_llm_chat_options`

### Fixed
- Tool injection suppression: `tools: []` (explicit empty array) now skips `inject_registry_tools` — prevents 60+ MCP tools from being injected into fleet LLM calls
- RBAC fail-closed for fleet: callers with `agent.id` starting with `fleet:` are blocked when RBAC is unavailable (scoped, does not affect non-fleet callers)
- `exclude:` normalized defensively — `nil` or non-Hash values treated as empty

## [0.7.5] - 2026-04-14

### Added
- `Legion::LLM::Prompt` module — clean API replacing `chat`/`ask`/`chat_direct` surface
  - `Prompt.dispatch(message, intent:, exclude:, tier:, tools:, ...)` — auto-routed via Router
  - `Prompt.request(message, provider:, model:, ...)` — pinned dispatch, full pipeline
  - `Prompt.summarize`, `Prompt.extract`, `Prompt.decide` — convenience methods (default `tools: []`)
  - Nil provider/model guard raises `LLMError` with actionable message
  - In-process pipeline execution (no DaemonClient HTTP roundtrip)
  - Backward compat: `Legion::LLM.chat` delegates to `Prompt.dispatch` for non-streaming calls
- `build_pipeline_request` uses `Pipeline::Request.from_chat_args` as base, preserving all pipeline kwargs

## [0.7.4] - 2026-04-14

### Fixed
- PHI/PII classification hard gate: `TierAssigner` now routes `contains_phi`/`contains_pii`/`:restricted` to `tier: :local` (fail closed). Previously routed to `:cloud`.

## [0.7.3] - 2026-04-13

### Added
- `system_baseline` setting — configurable default system prompt injected by `EnrichmentInjector` as the universal foundation layer for all pipeline-routed LLM calls; overridable via `Legion::Settings[:llm][:system_baseline]` or set to `nil` to disable
- `EnrichmentInjector.resolve_baseline` — reads `system_baseline` from settings and prepends it before GAIA advisory, RAG context, skills, and caller system prompt

### Fixed
- Replaced 11 bare `rescue StandardError` (swallowed exceptions) with `handle_exception` logging across `EnrichmentInjector`, `Skills`, `Skills::DiskLoader`, `Skills::ExternalDiscovery`, `ConversationStore`, `Pipeline::Executor`, and `Providers`

## [0.7.2] - 2026-04-13

### Fixed
- `transport_connected?` checks in audit, metering, fleet dispatcher, hooks/metering, and hooks/reflection all used `Legion::Transport.connected?` which does not exist at the module level — always returned `false`, silently dropping all AMQP publishes; replaced with canonical `Legion::Settings[:transport][:connected]` check (#61)

## [0.7.1] - 2026-04-13

### Fixed
- `Skills::Settings.apply` called undefined `[]=` on `Legion::Settings` module, raising `NoMethodError` that killed `LLM.start` before `@started` was set — caused all `/api/llm/inference` requests to 503 and all `llm_required?` extensions to be skipped (#60)
- Removed dead `defined?(Legion::Settings)` guard — `legion-settings` is a hard dependency
- Spec no longer relies on test-stub-only `[]=` that masked the production bug

## [0.7.0] - 2026-04-12

### Added
- `Legion::LLM::Skills` subsystem — first-class daemon-side skill execution
- `Legion::LLM::Skills::Base` — DSL base class with `skill_name`, `namespace`, `description`, `trigger_words`, `trigger`, `steps`, `follows`, `file_change_triggers`, `content` DSL
- `Legion::LLM::Skills::Registry` — thread-safe registry with `register`, `find`, `all`, `by_trigger`, `chain_for`, `reset!`, trigger word index, file trigger index, and cycle detection
- `Legion::LLM::Skills::StepResult` — result struct from individual skill steps (`inject:`, `gate:`, `metadata:`)
- `Legion::LLM::Skills::SkillRunResult` — aggregated result struct from a full skill run (`complete:`, `gated:`, `inject:`, `gate:`, `resume_at:`)
- `Legion::LLM::Skills::InvalidSkill` and `Legion::LLM::Skills::StepError` — typed skill validation and execution errors
- `Legion::LLM::Pipeline::Steps::SkillInjector` — pipeline step (step 10.5) that matches trigger words and file change patterns, activates matching skills, and injects results as `skill:active` enrichment
- `Legion::LLM::ConversationStore` skill state methods: `set_skill_state`, `skill_state`, `clear_skill_state` for resumable multi-turn skills
- `Legion::LLM::Audit::SkillEvent` — audit event for skill invocations

## [0.6.31] - 2026-04-10

### Fixed
- `ConversationStore#db_append_message` — coerce multi-part content blocks (arrays of `{type:, text:}` hashes) to plain string before Sequel insert, preventing `PG::UndefinedColumn` errors
- `ConversationStore#next_seq` — fall back to DB max seq when in-memory message list is empty, preventing seq collisions after eviction or restart

## [0.6.30] - 2026-04-10

### Added
- `Legion::LLM::Pipeline::Steps::TriggerMatch` — pipeline step that matches recent message words against `Legion::Tools::TriggerIndex` and populates `@triggered_tools`
- `tool_trigger` settings defaults (`scan_depth: 2`, `tool_limit: 10`) in `Legion::LLM::Settings`
- Trigger-matched tools are injected into the RubyLLM session in `inject_registry_tools` after always-loaded tools
- `:trigger_match` step inserted between `:rag_context` and `:tool_discovery` in `STEPS` and `PRE_PROVIDER_STEPS`
- `:trigger_match` added to all profile skip lists that skip `:tool_discovery` (`GAIA_SKIP`, `SYSTEM_SKIP`, `QUICK_REPLY_SKIP`, `SERVICE_SKIP`)

## [0.6.29] - 2026-04-09

### Changed
- `PythonVenv::VENV_DIR` reads `LEGION_PYTHON_VENV` env var first, falls back to `~/.legionio/python`

## [0.6.28] - 2026-04-09

### Added
- `Legion::LLM::Tools::Interceptor` — extensible tool call interception registry
- `Legion::LLM::Tools::Interceptors::PythonVenv` — rewrites `python3`/`pip3` commands to Legion-managed venv when available
- ToolAdapter#execute calls Interceptor.intercept before dispatching to tool class
- Interceptors loaded automatically during `Legion::LLM.start`

## [0.6.26] - 2026-04-09

### Changed
- Canonical exchange location is now `Legion::LLM::Transport::Exchanges::Metering` and `::Audit`
- `Legion::LLM::Metering::Exchange` and `Legion::LLM::Audit::Exchange` are now thin aliases for backwards compatibility
- `AuditEvent` and `EscalationEvent` inherit `Legion::LLM::Transport::Message` instead of `::Legion::Transport::Message`
- Event classes (`Metering::Event`, `Audit::PromptEvent`, `Audit::ToolEvent`) reference `Transport::Exchanges::*`

## [0.6.25] - 2026-04-08

### Added
- `Legion::LLM::Transport::Message` — LLM base message class with `message_context` propagation, LLM-specific headers (`x-legion-llm-provider`, `x-legion-llm-model`, `x-legion-llm-request-type`, `x-legion-llm-schema-version`), context header promotion, and `tracing_headers` stub for future OpenTelemetry integration
- `Legion::LLM::Fleet::Exchange` — declares `llm.request` topic exchange (source of truth for fleet routing)
- `Legion::LLM::Fleet::Request` — fleet inference request message with priority mapping, TTL-to-expiration conversion, and `req_` prefixed message IDs
- `Legion::LLM::Fleet::Response` — fleet inference response message with default-exchange publish override, Bunny error rescue, and `resp_` prefixed message IDs
- `Legion::LLM::Fleet::Error` — fleet error message with `ERROR_CODES` registry (12 codes), `x-legion-fleet-error` header, default-exchange publish override, and `err_` prefixed message IDs
- `Legion::LLM::Metering::Exchange` — declares `llm.metering` topic exchange
- `Legion::LLM::Metering::Event` — metering event message with tier header, `metering.<type>` routing keys, and `meter_` prefixed message IDs
- `Legion::LLM::Metering` module — `emit(event)` and `flush_spool` public API replacing gateway dependency for metering
- `Legion::LLM::Audit::Exchange` — declares `llm.audit` topic exchange (supersedes `Transport::Exchanges::Audit`)
- `Legion::LLM::Audit::PromptEvent` — prompt audit message (always encrypted) with classification, caller, retention, and tier headers
- `Legion::LLM::Audit::ToolEvent` — tool call audit message (always encrypted) with tool metadata headers
- `Legion::LLM::Audit` module — `emit_prompt(event)` and `emit_tools(event)` public API (no spool — audit data too sensitive for plaintext disk)
- `Fleet::Dispatcher.build_routing_key` — builds `llm.request.<provider>.<type>.<model>` routing keys with `:` to `.` sanitization
- `Fleet::Dispatcher` per-type timeout resolution (`embed: 10s`, `chat: 30s`, `generate: 30s`) from settings or `TIMEOUTS` constant
- `Fleet::Dispatcher` backwards-compatible shim supporting both old `(model:, messages:)` and new `(request:, message_context:)` dispatch signatures
- `Fleet::ReplyDispatcher.fulfill_return` — handles `basic.return` with `no_fleet_queue` error
- `Fleet::ReplyDispatcher.fulfill_nack` — handles `basic.nack` with `fleet_backpressure` error
- `Fleet::ReplyDispatcher` type-aware delivery dispatch — handles `llm.fleet.response`, `llm.fleet.error`, and legacy (no type) formats
- `routing.tier_priority` setting — default `[local, fleet, direct]` three-tier ordering
- `routing.tiers.fleet.timeouts` setting — per-request-type timeout configuration

### Changed
- `Fleet::Dispatcher#publish_request` now uses `Fleet::Request` message class (falls back to gateway `InferenceRequest` when `Fleet::Request` unavailable)
- `Pipeline::Steps::Metering#publish_event` now delegates to `Legion::LLM::Metering.emit` instead of `Gateway::Transport::Messages::MeteringEvent`
- `Pipeline::AuditPublisher#publish` now delegates to `Legion::LLM::Audit.emit_prompt` instead of raw `Transport::Messages::AuditEvent`
- `routing.tiers.fleet.queue` default changed from `llm.inference` to `llm.request` (fleet exchange rename)

## [0.6.24] - 2026-04-08

### Added
- `Legion::LLM::Patches::RubyLLMParallelTools`: monkey-patch that replaces RubyLLM's serial `handle_tool_calls` loop with concurrent thread execution so all tool calls in a batch run in parallel
- `ToolResultWrapper` struct exposes `tool_call_id`, `id`, `tool_name`, `result`, and `content` so bridge scripts can match results back to UI slots without falling back to name-based matching
- `emit_tool_result_event` in `Pipeline::Executor`: fires `tool_event_handler` with `type: :tool_result`, `duration_ms`, `started_at`, and `finished_at` after each tool completes
- `tool_event_handler` now also fires `type: :model_fallback` events (with `from_model`, `to_model`, `error`, `reason`) on auth-failed provider fallback in both regular and streaming paths
- `max_tool_rounds` setting (default `200`) in LLM settings; `install_tool_loop_guard` now reads it at call time so callers can override the cap per-session
- `started_at` timestamp stored in `Thread.current[:legion_current_tool_started_at]` for accurate per-call wall-clock duration even across parallel threads

### Changed
- Tool-loop round cap raised from `25` to `200` for the configurable `max_tool_rounds` setting.

### Fixed
- `ConversationStore#db_append_message` now serializes non-String `content` values (e.g., tool-call arrays) to JSON before writing to the database, preventing Sequel type errors when tool-use messages are persisted

## [0.6.23] - 2026-04-07

### Fixed
- `build_response_routing` now always sets `routing[:escalated]` (defaults to `false`) instead of conditionally omitting the key
- Schema spec annotations updated: Thinking, Cache, Config(Generation) corrected to reflect `from_chat_args` first-class field mapping; ErrorResponse annotation updated with complete error hierarchy including `EscalationExhausted`, `PrivacyModeError`, `TokenBudgetExceeded`, `DaemonDeniedError`, `DaemonRateLimitedError`

## [0.6.22] - 2026-04-07

### Fixed
- Classification LEVELS ordering: swapped `[:public, :internal, :restricted, :confidential]` to correct `[:public, :internal, :confidential, :restricted]` so severity comparisons work properly
- `Response.from_ruby_llm` now extracts actual `stop_reason` from provider response instead of hardcoding `:end_turn`
- `Request.from_chat_args` maps 16 fields (`tool_choice`, `generation`, `thinking`, `response_format`, `context_strategy`, `cache`, `fork`, `tokens`, `stop`, `modality`, `hooks`, `idempotency_key`, `ttl`, `metadata`, `enrichments`, `predictions`) to first-class struct members instead of dumping into `extra`
- `build_response` populates routing details (strategy, tier, escalation chain, latency), cost estimation via `CostEstimator`, and actual stop reason instead of hardcoded defaults
- `response_tool_calls` merges execution data (exchange_id, source, status, duration_ms, result) from timeline events into tool call hashes
- `step_conversation_uuid` now auto-generates `conv_<hex>` when no conversation_id is provided (was a no-op)
- `step_response_normalization` now normalizes all enrichment keys to string format (was a no-op)
- Enrichment key `[:conversation_history]` corrected to `['context:conversation_history']` for consistent `source:type` pattern

### Changed
- Schema spec (`docs/llm-schema-spec.md`) updated: ToolCall, Config(Generation), Cost, Routing(response), Stop status changed from Partial/Not-implemented to Implemented

## [0.6.21] - 2026-04-07

### Added
- Real-time tool call SSE streaming: tool-call, tool-result, and tool-error events emitted during execution, not after completion
- `ClientToolMethods` module extracted from inline tool class for cleaner separation
- Rich tool execution logging: command, path, pattern, url shown per tool type instead of just key names
- `summarize_tool_args` produces structured log details per tool type (sh, file_read, file_write, file_edit, grep, glob, web_fetch, list_directory)
- `tool_event_handler` callback on `Pipeline::Executor` for real-time tool event forwarding via `Thread.current`

### Fixed
- `install_tool_loop_guard` now uses `session.on_tool_call` instead of `session.on(:tool_call)` — RubyLLM callback was never firing, tool_call_id was always nil
- `list_directory` tool now expands `~` via `File.expand_path` — previously failed with `ENOENT` on tilde paths
- SSE text-delta events logged at debug level instead of info to reduce log noise

## [0.6.20] - 2026-04-06

### Added
- Per-step pipeline timing diagnostics: `[pipeline][timing]` log line with duration per step
- Pre-pipeline timing in inference route: `gaia_ingest`, `pre_pipeline_setup`, `executor_call` durations
- Tool-loop round cap (25) to prevent infinite cycling
- `install_tool_loop_guard` applied to both streaming and non-streaming provider paths

### Fixed
- fix Process namespace collision by using ::Process::CLOCK_MONOTONIC prefix inside Legion namespace

### Added
- `Legion::LLM::Pipeline::ToolAdapter` - wraps Tools::Base for RubyLLM sessions
- `Profile.derive` returns `:human` for `type: :human` and `type: :user` callers (Wire Format Phase 3)
- `Profile.derive` returns `:service` for `type: :service` callers (Wire Format Phase 3)
- `HUMAN_SKIP` constant (empty — humans get full pipeline)
- `SERVICE_SKIP` constant — services skip conversational steps (context, tools, knowledge)

### Changed
- Renamed `McpToolAdapter` to `ToolAdapter` (backwards compat alias kept)
- Pipeline step `McpDiscovery` renamed to `ToolDiscovery`
- Executor reads from `Legion::Tools::Registry`
- `chat_single` wraps registry tools with ToolAdapter
- Routes: executor handles all tool injection, routes only pass client tools

### Removed
- MCP server dependency for tool injection in routes

## [0.6.16] - 2026-04-03

### Fixed
- MCP tool adapter now correctly deserializes `MCP::Tool::Response` objects instead of returning raw `#<Response:0x...>` strings
- Removed `is_a?(Class)` guard in executor `inject_ruby_llm_tools` that silently dropped MCP adapter instances
- Added `cached_mcp_tools` to inference route with lazy caching (only persists when tools are available)

## [0.6.15] - 2026-04-03

### Changed
- Knowledge capture step (writeback + local ingest) now runs async in a background thread instead of blocking the pipeline response

## [0.6.14] - 2026-04-02

### Fixed
- Preserved fleet reply success and error state exactly as produced by the handler instead of forcing successful delivery metadata onto failures
- Preserved full fleet chat request fidelity by replaying prior messages locally and forwarding provider/model context through fleet chat, embed, and structured execution paths (closes #48)

## [0.6.13] - 2026-04-02

### Fixed
- Honored `llm.daemon.enabled` in `DaemonClient` so daemon-first behavior is fully disabled when operators turn the daemon off
- Honored nested `llm.routing.health.*` settings when building the router health tracker so custom health windows and circuit-breaker thresholds take effect (closes #45)

## [0.6.12] - 2026-04-02

### Fixed
- Fixed `Batch.flush` direct execution so grouped work preserves provider/model routing, executes the queued request, and bypasses scheduling deferral when draining the queue
- Fixed deferred `ask_direct` execution so direct asks enqueue the original message and return the deferred result cleanly instead of crashing on a deferred hash (closes #44)

## [0.6.11] - 2026-04-02

### Fixed
- Made response-cache spool overflow writes configurable via `llm.prompt_caching.response_cache.spool_dir` and updated the response-cache specs to use a hermetic temp directory instead of `~/.legionio`
- Updated README public API examples to match `Legion::LLM.ask(message: ...)` and to distinguish session creation from pipeline-backed `Legion::LLM.chat(message:/messages:)` calls (closes #46)

## [0.6.10] - 2026-04-02

### Changed
- Removed a redundant RuboCop block-length suppression in Sinatra route tool wiring after the `0.6.9` release cut

### Fixed
- Aligned streaming RubyLLM execution with the standard provider path so streamed requests now apply enriched system instructions and conversation breakpoints before provider execution, matching non-streaming prompt construction (closes #47)

## [0.6.9] - 2026-04-02

### Added
- Additional helper-based `info`/`error` logging across non-Sinatra runtime paths including native dispatch, prompt caching, GAIA caller helpers, billing and metering pipeline steps, provider and tool registries, compressor, reflection, shadow evaluation, and escalation tracking

### Changed
- Uplifted remaining non-Sinatra `lib/**/*.rb` runtime modules to `Legion::Logging::Helper`, replacing lingering wrapper-style `log_debug` calls with direct `log.debug/info/warn/error`
- Added catch-all `handle_exception` coverage for remaining non-Sinatra rescue paths, including RBAC pipeline failure handling
- Fixed pipeline request ID generation for `Request.from_chat_args` callers so response objects consistently retain a non-nil `request_id`
- Restored shared post-response tool-call serialization used by `PostResponse` and `KnowledgeCapture`, keeping audit publishing and local knowledge capture working in isolated step execution
- Guarded non-pipeline shadow-evaluation checks when `ShadowEval` is not loaded and cleared the remaining RuboCop regressions in `lib/` and route helpers

## [0.6.8] - 2026-04-01

### Added
- `ASYNC_SAFE_STEPS` constant and async dispatch for fire-and-forget post-provider pipeline steps (`post_response`, `knowledge_capture`, `response_return`) via a shared `Concurrent::FixedThreadPool` — frees Puma threads immediately after response normalization; `context_store` continues to run synchronously
- `pipeline_async_post_steps` setting (default `true`) controls sync vs async post-step dispatch
- Cached embed provider fallback chain at startup (`build_embedding_fallback_chain`, `provider_enabled?`) — stops re-probing on every embed failure
- Hard gate on disabled providers in `Embeddings.generate` and `generate_batch` — providers with `enabled: false` are never tried

### Changed
- `embedding_defaults[:provider_fallback]` no longer includes `azure` (leaked via `deep_merge` array concat)
- `find_fallback_provider` walks the cached startup chain instead of re-probing live

## [0.6.7] - 2026-04-01

### Added
- `PostResponse` pipeline step now calls `Legion::Gaia::AuditObserver.instance.process_event(audit_event)` after publishing the audit event, enabling GAIA partner awareness from LLM pipeline completions (guarded with `defined?` since legion-gaia is optional)

### Changed
- `gateway_defaults`: `enabled` changed from `false` to `true` — gateway is now on by default
- `prompt_caching_defaults`: `enabled` changed from `false` to `true` — prompt caching is now on by default

## [0.6.6] - 2026-04-01

### Added
- `McpToolAdapter` — wraps MCP server tool classes as RubyLLM::Tool instances for LLM session injection
- Pipeline `McpDiscovery` step discovers both server-side (Legion::MCP::Server) and client-side (MCP::Client::Pool) tools
- Tool name sanitization: dots replaced with underscores for Bedrock compatibility (`[a-zA-Z0-9_-]+`)

### Fixed
- Skip RubyLLM-based embedding health check for Azure provider since it uses direct HTTP with SNI host injection

## [0.6.5] - 2026-04-01

### Fixed
- Skip RubyLLM-based embedding health check for Azure provider since it uses direct HTTP with SNI host injection

## [0.6.4] - 2026-04-01

### Added
- Direct Azure OpenAI embedding provider with SNI host header injection, bypasses ruby_llm and DNS — connects to private endpoint IP with correct Host header
- Azure embedding supports single and batch requests, dimension enforcement, and settings-driven IP override (`llm.embedding.azure.ip`)
- Default embedding fallback chain: azure -> ollama -> bedrock -> openai

## [0.6.3] - 2026-03-31

### Changed
- Daemon defaults to `url: http://127.0.0.1:4567` and `enabled: true` so `legion chat` works out of the box

## [0.6.2] - 2026-03-31

### Fixed
- Reduce `OLLAMA_CONTEXT_CHARS` from 2048 to 1400 for 512-token models (mxbai-embed-large, bge-large, snowflake-arctic-embed) to account for real tokenization ratios (~3 chars/token)
- `generate_ollama` now catches context-length rejections and retries with chunking at 60% char limit instead of failing over to a potentially broken provider

## [0.6.1] - 2026-03-31

### Added
- Advisory step reads calibration_weights from Apollo Local, includes in advisory enrichment
- Advisory meta recording: classifies advisory types and calls `Legion::Gaia.record_advisory_meta`
- Advisory type classification based on partner context (tone, verbosity, format, context, hint)

## [0.6.0] - 2026-03-31

### Added
- `Legion::LLM::ProviderRegistry` — thread-safe registry for native lex-* provider extensions: `register(name, ext)`, `for(name)`, `available`, `registered?(name)`, `reset!`; cleared automatically on `Legion::LLM.shutdown` (closes #37)
- `Legion::LLM::NativeDispatch` — native provider dispatch layer: `dispatch_chat`, `dispatch_embed`, `dispatch_stream`, `dispatch_count_tokens` route calls to registered lex-* extension modules and return standardized `{ result:, usage: Usage }` hashes; raises `ProviderError` when provider is not registered (closes #37)
- `Legion::LLM::NativeResponseAdapter` — adapter wrapping native dispatch result hash to expose the same `.content`, `.input_tokens`, `.output_tokens`, `.usage` interface as a RubyLLM response object (closes #37)
- `provider_layer` settings section: `mode` (`'native'` / `'auto'`) and `native_providers` (default `['claude', 'bedrock']`) for native provider dispatch (closes #37)
- Auto-registration in `Legion::LLM.start`: detects loaded lex-* extensions via `Object.const_defined?` and registers them — `lex-claude` → `:claude`/`:anthropic`, `lex-bedrock` → `:bedrock`, `lex-openai` → `:openai`, `lex-gemini` → `:gemini`; no hard dependencies added (closes #37)
- `Pipeline::Executor` provider layer integration: `use_native_dispatch?` checks `provider_layer.mode`; `execute_provider_request_native` calls `NativeDispatch.dispatch_chat` and wraps result in `NativeResponseAdapter` (closes #37)
- Optional adversarial debate pipeline step for high-stakes decisions (closes #28): `Pipeline::Steps::Debate` runs a multi-round advocate/challenger/judge debate after `provider_call`; the initial response is the advocate, a challenger model critiques it, the advocate rebuts, and a judge model synthesizes all sides into the final response; activation via `debate: true` in `chat()` kwargs, or `Legion::Settings[:llm][:debate][:enabled]`, or GAIA auto-trigger when `gaia_auto_trigger: true` and `high_stakes`/`debate_recommended` are set in the advisory enrichment; debate is disabled by default; GAIA auto-trigger defaults to false in v0.6.0; different models are required for each role (advocate, challenger, judge) to avoid training bias — model rotation picks from enabled providers automatically when not explicitly configured; model strings use `provider:model` format; all LLM calls use `chat_direct` to avoid pipeline recursion; configurable via `debate.default_rounds` (default 1), `debate.max_rounds` (cap, default 3), `debate.advocate_model`, `debate.challenger_model`, `debate.judge_model`, `debate.model_selection_strategy` (default `'rotate'`); debate metadata (`enabled`, `rounds`, `advocate_model`, `challenger_model`, `judge_model`, `advocate_summary`, `challenger_summary`, `judge_confidence`) stored in `enrichments['debate:result']`; gracefully degrades to single-model mode with a warning when fewer than 2 models are available
- Async context curation (`Legion::LLM::ContextCurator`): keeps LLM context lean without compaction (closes #38). Heuristic curation runs async in `Thread.new` after each `step_context_store` — zero latency impact. Curated messages are used in `step_context_load` when available, falling back to raw history. Heuristic pipeline: `strip_thinking` removes `<thinking>` blocks; `distill_tool_result` summarizes large tool outputs by tool type (`read_file` → line count + first/last, `search`/`grep` → match counts, `bash` → exit code + last lines, default → char count + preview); `fold_resolved_exchanges` detects multi-turn clarification reaching agreement and folds to a system note; `evict_superseded` keeps only the latest read of each file path; `dedup_similar` removes near-duplicate messages via Jaccard similarity (delegates to `Compressor.deduplicate_messages`). LLM-assisted mode is built but off by default (`llm_assisted: false`); when enabled with `mode: 'llm_assisted'`, a configurable small/fast model produces better summaries with automatic fallback to heuristic on any error. All behavior gated by `Legion::Settings[:llm][:context_curation]`: `enabled` (default `true`), `mode` (`'heuristic'`), `llm_assisted` (`false`), `llm_model` (`nil`), `tool_result_max_chars` (2000), `thinking_eviction` (`true`), `exchange_folding` (`true`), `superseded_eviction` (`true`), `dedup_enabled` (`true`), `dedup_threshold` (0.85), `target_context_tokens` (40000).
- Message chain architecture with parent links and sidechain support in `ConversationStore` (closes #39): every message now carries `id` (UUID), `parent_id`, `sidechain` (default `false`), `message_group_id`, and `agent_id` fields; `build_chain(conversation_id, include_sidechains: false)` reconstructs ordered message history from parent links with rooted-leaf selection, parallel sibling recovery via `message_group_id`, and orphan appending; `sidechain_messages(conversation_id, agent_id: nil)` queries background/subagent messages with optional agent filter; `branch(conversation_id, from_message_id:)` creates a new conversation by copying history up to the given message; `store_metadata` / `read_metadata` provide tail-window session metadata storage; `migrate_parent_links!` backfills parent links on pre-migration sequential data; `messages()` backward-compatible flat array uses chain reconstruction when parent links are present, seq ordering otherwise; DB persistence adds `message_id`, `parent_id`, `sidechain`, `message_group_id`, `agent_id` columns when present (graceful degradation without migration)
- Per-pipeline-step OTEL child spans for distributed tracing (closes #21): `Pipeline::Steps::SpanAnnotator` maps step audit/enrichment data to OTEL span attributes (`rbac.outcome`, `classification.pii_detected`, `billing.estimated_cost_usd`, `rag.entry_count`, `routing.strategy`, `gen_ai.usage.input_tokens`, `confidence.score`, etc.); `Pipeline::Executor#execute_step` wraps each step in a `Legion::Telemetry.with_span("pipeline.<name>", kind: :internal)` child span; `annotate_top_level_span` sets `legion.pipeline.steps_executed`, `legion.pipeline.steps_skipped`, and `gen_ai.usage.cost_usd` on the top-level span after all steps complete; all wrapping gracefully no-ops when `Legion::Telemetry` is not defined or `enabled?` returns false, or when `telemetry.pipeline_spans` is set to `false`; telemetry errors never crash the pipeline
- Proactive model tier routing by task role and caller context (`Pipeline::Steps::TierAssigner`, step 8a): assigns routing tier before `step_routing` fires, based on GAIA routing hints, caller identity pattern matching (via `File.fnmatch?`), content classification (PHI/PII), and request priority; overrides are suppressed when the caller already sets an explicit `tier:`; default role mappings cover `gaia:tick:*`, `gaia:dream:*`, `system:guardrails`, `system:reflection`, and `user:*`; custom mappings configurable via `Legion::Settings[:llm][:routing][:tier_mappings]`; `step_routing` consumes the proactive assignment when no explicit caller intent is present (closes #22)
- `:quick_reply` pipeline profile for latency-sensitive conversational turns — skips 12 non-essential steps (idempotency, conversation_uuid, context_load, classification, gaia_advisory, rag_context, mcp_discovery, confidence_scoring, tool_calls, context_store, post_response, knowledge_capture), retaining only the 8 steps required for a valid provider round-trip (closes #27)
- Conversation auto-summarization at token threshold: `Compressor.auto_compact` compacts history when estimated tokens exceed `conversation.summarize_threshold` (default 50,000); preserves the most recent N turns (`preserve_recent`, default 10); older turns are summarized via `Compressor.summarize_messages` with LLM or stopword fallback; `Compressor.estimate_tokens` provides character-count/4 approximation; `ConversationStore.replace` atomically replaces in-memory history after compaction; wired into `Pipeline::Executor#step_context_load`; controlled by `conversation.auto_compact` (default `true`) (closes #26)
- `Legion::LLM::Usage` standard struct (`lib/legion/llm/usage.rb`): immutable `::Data.define` value object with `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, and `total_tokens` fields; `total_tokens` auto-calculated as `input + output` when not explicitly provided; all fields default to 0 (closes #35)
- Pipeline `extract_tokens` now returns a `Usage` struct instead of a plain hash when the provider response exposes token counts; populates `cache_read_tokens` and `cache_write_tokens` from response when available
- Asymmetric embedding prefix injection by task type: `generate` and `generate_batch` accept a `task:` keyword (`:document` or `:query`, default `:document`). `PREFIX_REGISTRY` maps model names to task-specific prefixes (`nomic-embed-text` gets `search_document:` / `search_query:`, `mxbai-embed-large` gets a query prefix). Prefix injection is controlled by `Legion::Settings.dig(:llm, :embedding, :prefix_injection)` (default `true`). Unknown models are passed through unchanged (closes #24).
- Prompt caching pipeline step (`Pipeline::Steps::PromptCache`): `apply_cache_control` marks the last system block with `cache_control: { type: 'ephemeral' }` when content exceeds `min_tokens * 4` chars; `sort_tools_deterministically` sorts tool schemas by name for stable cache keys; `apply_conversation_breakpoint` marks the last stable prior message with a cache breakpoint; all behavior gated behind `Legion::Settings.dig(:llm, :prompt_caching, :enabled)` (default: `false`); individual sub-features controlled by `cache_system_prompt`, `cache_tools`, `cache_conversation`, `sort_tools` flags; `scope` defaults to `'ephemeral'`; wired into `Pipeline::Executor#execute_provider_request` for system prompt and conversation history (closes #36)
- Escalation chain wired into `Pipeline::Executor#step_provider_call`: when `routing.escalation.enabled` and `pipeline_enabled` are both `true`, the provider call runs through the `EscalationChain` with per-attempt `QualityChecker` evaluation; non-retryable errors (`AuthError`, `RateLimitError`, `PrivacyModeError`) bubble up immediately; quality failures and transient errors advance to the next resolution in the chain; raises `EscalationExhausted` when all attempts are exhausted; timeline records an `escalation:attempt` event per try; `step_routing` populates `@escalation_chain` via `Router.resolve_chain` when escalation is enabled; `pipeline_enabled: true` added to `routing.escalation` defaults (closes #23).
- Token budget enforcement at the LLM call boundary (closes #25): `Legion::LLM::TokenTracker` thread-safe per-session accumulator (`record`, `total_tokens`, `session_exceeded?`, `session_warning?`, `reset!`, `summary`); `Pipeline::Steps::TokenBudget` pipeline step runs before `provider_call` — raises `TokenBudgetExceeded` when the estimated request input exceeds `max_input_tokens` (from `request.extra`) or the session total hits `session_max_tokens`; logs a warning at `session_warn_tokens`; `TokenBudgetExceeded` added to typed error hierarchy; token counts recorded automatically via `Pipeline::Steps::PostResponse#record_token_usage` after each successful provider call; budget settings under `Legion::Settings[:llm][:budget]`: `session_max_tokens` (nil = off), `session_warn_tokens` (nil = off), `daily_max_tokens` (nil = off, future enforcement).

## [0.5.24] - 2026-03-31

### Added
- `DaemonClient.inference` accepts optional `caller:` and `conversation_id:` kwargs, forwarded in POST body
- `/api/llm/inference` route accepts `caller` and `conversation_id` from POST body, forwards to `Legion::LLM.chat`

## [0.5.23] - 2026-03-31

### Added
- `Hooks::Reciprocity` — after_chat hook that records a `:given` social exchange event via `Social::Social::Client#record_exchange` when a caller with identity receives an LLM response; silently no-ops when social extension or identity is absent
- Partner context enrichment in `Pipeline::Steps::GaiaAdvisory` (step 7) — when the caller identity is registered as a partner in `Legion::Gaia::BondRegistry`, the advisory data is enriched with a `:partner_context` hash containing standing, compatibility, recent_sentiment, and interaction_pattern; sourced from Apollo Local `partner`-tagged entries with full graceful degradation when Apollo is unavailable

## [0.5.22] - 2026-03-31

### Added
- Auto-chunking for oversized Ollama embedding inputs via `lex-knowledge` Chunker with character-split fallback
- `average_vectors` for document-level embedding from multiple chunks
- Per-model Ollama context limits (`OLLAMA_CONTEXT_CHARS`): mxbai-embed-large 2048, nomic-embed-text 32768
- `lex-knowledge` added as a dependency for semantic chunking

### Fixed
- `handle_embed_failure` no longer permanently mutates `@embedding_provider` — failover is per-request only
- `ollama_preferred` order corrected: `mxbai-embed-large` (1024 dims) first, `nomic-embed-text` (768 dims) second

## [0.5.21] - 2026-03-31

### Added
- Provider health checks at boot: each SaaS provider is pinged with a test request; failures disable the provider with a log warning
- `resolve_llm_secrets` — resolves `env://` and `vault://` URIs in LLM settings before provider configuration (fixes late-loaded settings not being resolved)
- `CodexConfigLoader.read_token` — extracts valid Codex auth token for fallback credential recovery
- Credential recovery: when OpenAI fails health check, automatically tries `~/.codex/auth.json` token as fallback
- Provider summary log after health checks listing all available providers
- All-providers-down error log when no providers survive health checks
- Embedding health check for SaaS providers during boot (Ollama skipped — model-pulled check is sufficient)
- Direct Ollama embedding via `POST /api/embed` — bypasses RubyLLM which doesn't support Ollama embeddings
- Pipeline executor provider fallback: on auth/forbidden errors, automatically retries with next enabled provider
- `RubyLLM::Error` subclasses now caught in pipeline executor (previously only Faraday errors were rescued)

### Changed
- Bedrock default model corrected from `us.anthropic.claude-sonnet-4-6-v1` to `us.anthropic.claude-sonnet-4-6`
- Ollama default model changed from `llama3` to `qwen3.5:latest`
- `nomic-embed-text` added as first preference in `ollama_preferred` embedding models
- `Discovery::Ollama.model_available?` now uses prefix matching (`mxbai-embed-large` matches `mxbai-embed-large:latest`)
- Removed redundant `ping_provider` — replaced by `verify_providers` which checks all enabled SaaS providers
- `ModelNotFoundError` during health check no longer disables the provider (RubyLLM registry gap, not auth failure)

## [0.5.20] - 2026-03-30

### Added
- `CodexConfigLoader`: auto-imports OpenAI bearer token from `~/.codex/auth.json` when `auth_mode` is `chatgpt` and no existing OpenAI API key is configured (#15)
- JWT expiry validation — expired codex tokens are skipped with a debug log (#15)
- Non-JWT tokens (plain API keys) accepted without validation (#15)
- Falls back to vault/settings/env when codex auth file is absent or token is expired (#15)
- `Legion::LLM::Helper` module at `lib/legion/llm/helper.rb` — canonical helper following cache/transport pattern (#20)
- Layered defaults: `llm_default_model`, `llm_default_provider`, `llm_default_intent` (LEX-overridable) (#20)
- `llm_embed_batch` — batch embedding convenience (#20)
- `llm_structured` — structured JSON output convenience (#20)
- `llm_ask` — daemon-first single-shot convenience (#20)
- `llm_connected?` / `llm_can_embed?` / `llm_routing_enabled?` — status helpers (#20)
- `llm_cost_estimate` / `llm_cost_summary` / `llm_budget_remaining` — cost and budget helpers (#20)
- Layered model/provider/intent defaults applied to `llm_chat` and `llm_session` (#20)

### Changed
- `lib/legion/llm/helpers/llm.rb` is now a backward-compat shim that includes `Legion::LLM::Helper` (#20)

## [0.5.18] - 2026-03-29

### Fixed
- `Legion::LLM::Embeddings` now eagerly required at load time — previously lazy-required only inside `embed_direct`/`embed_batch`, causing `uninitialized constant Legion::LLM::Embeddings` when extensions (e.g. lex-apollo) referenced the constant directly

## [0.5.17] - 2026-03-28

### Added
- `Legion::LLM::ConfidenceScore` value object (`lib/legion/llm/confidence_score.rb`): immutable struct with `score` (Float 0.0–1.0), `band` (`:very_low/:low/:medium/:high/:very_high`), `source` (`:heuristic/:logprobs/:caller_provided`), and `signals` hash. `#at_least?(band)` for band comparison. `BAND_ORDER` constant for ordered band comparison.
- `Legion::LLM::ConfidenceScorer` module (`lib/legion/llm/confidence_scorer.rb`): computes `ConfidenceScore` from three strategy sources in priority order — (1) caller-provided score via `confidence_score:` option, (2) model-native logprobs (detected via `class.method_defined?(:logprobs)` to avoid test-double interference), (3) heuristic analysis (refusal, truncation, repetition, too_short, json_parse_failure, hedging language penalties; structured output bonus for valid JSON). Band boundaries are read from `Legion::Settings[:llm][:confidence][:bands]` at call time, per-call overrides accepted via `confidence_bands:` option.
- `Legion::LLM::Pipeline::Steps::ConfidenceScoring` module (`lib/legion/llm/pipeline/steps/confidence_scoring.rb`): new pipeline step `step_confidence_scoring` inserted after `response_normalization`. Reads `confidence_score:`, `confidence_bands:`, and `quality_threshold:` from `request.extra`; propagates `json_expected:` from `request.response_format`. Errors are soft-caught (appended to `@warnings`, step skipped).
- `confidence_defaults` settings method: band boundaries `{ low: 0.3, medium: 0.5, high: 0.7, very_high: 0.9 }` under `Legion::Settings[:llm][:confidence][:bands]`.
- `confidence_score` attr_reader on `Pipeline::Executor` for post-pipeline inspection.
- `quality:` field of `Pipeline::Response` is now populated with `@confidence_score.to_h` (score, band, source, signals).
- 54 new specs across `confidence_score_spec.rb`, `confidence_scorer_spec.rb`, `confidence_settings_spec.rb`, and `pipeline/steps/confidence_scoring_spec.rb`.

### Changed
- `Pipeline::Executor::STEPS` and `POST_PROVIDER_STEPS` now include `:confidence_scoring` after `:response_normalization`.
- `Legion::LLM.start` now requires `confidence_score` and `confidence_scorer` after `quality_checker`.

## [0.5.16] - 2026-03-28

### Fixed
- `POST /api/llm/inference` endpoint now routes through the 18-step pipeline when `pipeline_enabled?` is true — previously it created a bare `RubyLLM` session and called `session.ask` directly, bypassing RAG (step 8), GAIA advisory (step 7), knowledge capture (step 19), billing, and classification
- `POST /api/llm/chat` sync fallback path now routes through the pipeline (previously called `session.ask` on a bare session the same way)
- `_dispatch_chat` pipeline gate now fires when `messages:` array is present in addition to `message:` string — `Legion::LLM.chat(messages: [...])` was silently falling through to the legacy path even with `pipeline_enabled: true`
- `Pipeline::Executor#step_provider_call` and `#step_provider_call_stream` now inject prior messages via `session.add_message` before the final `ask` — multi-turn conversations passed as a `messages:` array now correctly preserve history at the provider level

### Added
- `spec/legion/llm/pipeline/executor_multi_turn_spec.rb`: specs verifying prior-message injection in single-turn, multi-turn, two-message, and streaming cases
- `spec/legion/llm/routes_inference_spec.rb`: specs verifying that `Legion::LLM.chat(messages: [...])` routes through the pipeline, carries tracing/timeline, handles multi-turn history, passes tool classes, and falls back gracefully when pipeline is disabled

## [0.5.15] - 2026-03-28

### Added
- `Legion::LLM::Routes` Sinatra extension module (`lib/legion/llm/routes.rb`): contains all `/api/llm/*` route definitions (chat, inference, providers) extracted from `LegionIO/lib/legion/api/llm.rb`. Self-registers with `Legion::API.register_library_routes('llm', Legion::LLM::Routes)` at the end of `Legion::LLM.start`.

### Changed
- `Legion::LLM.start` now calls `register_routes` after setting `@started = true`, mounting routes onto the API if `Legion::API` is available.

## [0.5.14] - 2026-03-27

### Added
- `CodexConfigLoader`: auto-imports OpenAI bearer token from `~/.codex/auth.json` when `auth_mode` is `chatgpt` and no existing OpenAI API key is configured
- JWT expiry validation — expired codex tokens are skipped with a debug log
- Non-JWT tokens (plain API keys) accepted without validation
- Falls back to vault/settings/env when codex auth file is absent or token is expired
- `DaemonClient.inference` method for conversation-level routing — accepts a full `messages:` array and optional `tools:`, `model:`, `provider:`, and `timeout:` keyword args, posts to `POST /api/llm/inference`, and returns a structured `{ status: :ok, data: { content:, tool_calls:, stop_reason:, model:, input_tokens:, output_tokens: } }` hash on success
- `http_post` now accepts an optional `timeout:` keyword argument (default `DEFAULT_TIMEOUT = 60`) so callers like `inference` can pass a longer timeout (120s) without affecting existing `chat` calls
- `interpret_inference_response` private helper that maps the `/api/llm/inference` HTTP response — 200 returns `:ok` with structured fields, 4xx/5xx follow the same error handling as `interpret_response`

## [0.5.13] - 2026-03-27

### Changed
- Classification step (step 6) now auto-enables when `Settings.dig(:compliance, :classification_level)` is set, making it opt-out instead of opt-in when compliance profile is active

## [0.5.12] - 2026-03-26

### Added
- RagContext (step 8): `apollo_available?` now also returns true when `Legion::Apollo.started?`; `apollo_retrieve` calls `Legion::Apollo.retrieve(scope: :all)` to merge global + local results when the core library is available
- KnowledgeCapture (step 19): after global writeback, also writes response content to `Legion::Apollo::Local` when started — tags with `['llm_response', model]`
- `local_capture_enabled?` guard — only writes to local store when `Apollo::Local.started?`, no-op otherwise
- `ingest_to_local` rescues errors and appends to `@warnings` — pipeline never crashes on local ingest failure

## [0.5.11] - 2026-03-25

### Added
- `Legion::LLM.can_embed?` — cached boolean for embedding capability
- `Legion::LLM.embedding_provider` — current embedding provider symbol
- `Legion::LLM.embedding_model` — current embedding model string
- Boot-time embedding detection with configurable provider fallback chain (ollama -> bedrock -> openai)
- 1024-dimension enforcement on all embedding responses (truncate if larger, reject if smaller)
- Runtime failover: if cached embedding provider fails, walks fallback chain for next available
- `llm.embedding.*` settings block with `provider_fallback`, `provider_models`, `ollama_preferred`, `dimension`, `enforce_dimension`

### Changed
- `Embeddings.generate` now uses cached provider/model from boot detection when no explicit provider given
- `Embeddings.generate` enforces exactly 1024 dimensions by default (configurable via `enforce_dimension: false`)
- Bedrock Titan model updated to `amazon.titan-embed-text-v2:0`

## [0.5.10] - 2026-03-25

### Added
- Pipeline step 19: KnowledgeCapture — automatic writeback of LLM research synthesis to Apollo

## [0.5.9] - 2026-03-25

### Added
- Provider-aware embedding model resolution: `Embeddings.generate` and `generate_batch` accept `provider:` parameter
- `PROVIDER_EMBEDDING_MODELS` constant maps providers to their default embedding models (bedrock: `amazon.titan-embed-text-v2`, openai: `text-embedding-3-small`, gemini: `text-embedding-004`, ollama: `mxbai-embed-large`)
- Embedding fallback chain: explicit `provider:`/`model:` -> `llm.embeddings.provider`/`default_model` settings -> derive from `llm.default_provider` -> `text-embedding-3-small`
- Embedding results now include `:provider` key in response hash

## [0.5.8] - 2026-03-25

### Added
- Wire shadow evaluation sampling into `chat_single` dispatch path (closes #3)
- ToolRegistry spec coverage: 8 examples covering register, dedup, clear, thread safety (closes #4)
- Arbitrage as router fallback: `Router.resolve` consults `Arbitrage.cheapest_for` when no rules match (closes #5)
- Batch thread safety: Mutex around queue, priority-sorted flush, auto-flush via `Concurrent::TimerTask` (closes #6)
- Scheduling deferral in `chat_direct`: defers to Batch during peak hours when scheduling is enabled (closes #7)
- `publish_escalation_event` now publishes to `Legion::Events` and AMQP transport (closes #8)
- Arbitrage `quality_floor` filtering via `QualityChecker.model_score` when available (closes #9)

### Fixed
- `OffPeak.should_defer?` now checks `Scheduling.enabled?` before returning true (closes #9)
- Pre-existing ordering-dependent spec failure in `llm_spec.rb` (ToolRegistry bleed)
- Fix namespace collision: use `::Data.define` instead of `Data.define` in Pipeline Request and Response to prevent resolution to `Legion::Data`

## [0.5.6] - 2026-03-24

### Fixed
- `AuditPublisher` now uses dedicated `Transport::Messages::AuditEvent` message class instead of `Messages::Dynamic` (Dynamic ignores `exchange:`/`routing_key:` kwargs and requires a `function_id` DB lookup — audit events were never reaching RabbitMQ)
- Added `Transport::Exchanges::Audit` exchange class for the `llm.audit` topic exchange
- Added `Transport::Messages::AuditEvent` message class with `routing_key 'llm.audit.complete'`

## [0.5.5] - 2026-03-24

### Changed
- RAG context step now fires on almost all queries, not just long conversations
- RAG only skips trivial queries (greetings, pings) when strategy is auto
- All RAG thresholds configurable via `Legion::Settings[:llm][:rag]`: `full_limit`, `compact_limit`, `min_confidence`, `utilization_compact_threshold`, `utilization_skip_threshold`, `trivial_max_chars`, `trivial_patterns`
- Strategy logic inverted: low utilization gets full RAG (room for context), high utilization gets compact, very high skips

## [0.5.4] - 2026-03-24

### Added
- Declare `faraday` as explicit dependency (used in Ollama discovery and pipeline error handling)
- Declare `concurrent-ruby` as explicit dependency (used in fleet reply dispatcher)
- Declare `legion-json` as explicit dependency (used throughout for serialization)
- Declare `lex-bedrock` as explicit dependency (enterprise AWS provider out of the box)

## [0.5.3] - 2026-03-24

### Changed
- Add debug logging to 13 swallowed `rescue StandardError` blocks: `pipeline_enabled?`, ConversationStore (load_from_db, db_conversation_exists?, db_available?), BudgetGuard (budget_setting), ReplyDispatcher (parse_payload), OverrideConfidence (sync_to_l1, sync_to_l2, lookup_l1, lookup_l2), Metering (transport_metering?), Reflection (apollo_transport?), Fleet::Handler (valid_token?)

## [0.5.1] - 2026-03-24

### Fixed
- add `:caller` to `FRAMEWORK_KEYS` so caller identity is stripped before reaching `RubyLLM.chat` — fixes `unknown keyword: :caller` crash in non-pipeline paths (session creation, escalation)

## [0.5.0] - 2026-03-24

### Changed
- **Pipeline enabled by default** (`pipeline_enabled: true`) — all `Legion::LLM.chat(message:)` calls now route through the 18-step pipeline with RBAC, classification, billing, audit, and tracing
- Minor version bump: this is the culmination of Plans 1-6, Phase B governance, and consumer migration Waves 0-5 across 48 call sites in 9 repos

### Added
- Pre-rollout integration test suite (20 specs) covering caller propagation, profile skip lists, streaming, conversation round-trip, error typing, and graceful degradation

### Fixed
- OpenInference spec compatibility with pipeline-enabled default

## [0.4.7] - 2026-03-23

### Fixed
- `Legion::LLM.chat(message:) { |chunk| chunk.content }` now streams when `pipeline_enabled: false`; block is forwarded through `chat_single` to `session.ask` rather than silently ignored

### Added
- Integration specs verifying pipeline streaming yields chunks with `.content`, `caller:` flows through to `response.caller`, and non-pipeline streaming works

## [0.4.6] - 2026-03-23

### Changed
- `Pipeline::GaiaCaller.chat` and `.structured` now accept an explicit `caller:` keyword parameter and forward it to `Pipeline::Request.build`; falls back to `gaia_caller(phase)` when nil (default, no behaviour change)

## [0.4.5] - 2026-03-23

### Fixed
- `llm_chat` and `llm_session` helpers now accept and forward `caller:` to pipeline (unblocks consumer migration)

## [0.4.4] - 2026-03-23

### Added
- `Pipeline::Steps::Rbac`: real RBAC enforcement using `Legion::Rbac.authorize!`, graceful degradation when unavailable
- `Pipeline::Steps::Classification`: real PII/PHI scan (SSN, email, phone regex + PHI keyword list); upgrade-only classification levels
- `Pipeline::Steps::Billing`: real budget enforcement via `CostEstimator`; spending cap rejection

### Changed
- Extracted all three governance stubs from Executor into dedicated step modules

## [0.4.2] - 2026-03-23

### Added
- `Pipeline::Steps::RagContext` (step 8): context strategy selector (full/rag_hybrid/rag/none) based on utilization, queries Apollo via `retrieve_relevant`
- `Pipeline::Steps::RagGuard`: post-response faithfulness check against retrieved RAG context via `Hooks::RagGuard`
- `Pipeline::EnrichmentInjector`: converts RAG and GAIA enrichments into system prompt text before provider call
- `Pipeline::GaiaCaller`: privileged helper for GAIA/GAS LLM calls with system profile (skips governance steps)
- `Pipeline::AuditPublisher`: publishes audit events to `llm.audit` exchange for GAS subscriber consumption
- RAG/GAS full cycle integration test (4 examples: enrichment, injection, degradation, feedback loop prevention)
- `OverrideConfidence` module with 4-tier degrading storage (L0 memory, L1 cache, L2 SQLite, L3 Apollo)
- Catalog-driven auto-override in `ToolDispatcher`: settings override first, then Catalog + confidence gate
- Shadow mode execution: when confidence is 0.5-0.8, execute both MCP and LEX, compare results, update confidence
- `hydrate_from_l2` and `hydrate_from_apollo` for override confidence persistence across restarts

## [0.4.1] - 2026-03-23

### Added
- Typed error hierarchy (`AuthError`, `RateLimitError`, `ContextOverflow`, `ProviderError`, `ProviderDown`, `UnsupportedCapability`, `PipelineError`) with `retryable?` predicate
- `ConversationStore` with in-memory LRU hot layer (256 conversations) and optional DB persistence via Sequel
- Streaming pipeline support via `Executor#call_stream` — pre/post steps run normally, chunks yielded to caller
- Pipeline steps `context_load` (Step 3) and `context_store` (Step 15) now functional
- `Pipeline::Steps::McpDiscovery` (step 9): discovers tools from all healthy MCP servers via `Legion::MCP::Client::Pool`
- `Pipeline::ToolDispatcher`: routes tool calls to MCP client, LEX extension runner, or RubyLLM builtin
- `Pipeline::Steps::ToolCalls` (step 14): dispatches non-builtin tool calls from LLM response via `ToolDispatcher`
- `pipeline/steps.rb` aggregator for all step modules

### Changed
- Executor `step_provider_call` classifies Faraday errors into typed hierarchy
- `chat`, `embed`, and `structured` route directly without gateway delegation
- `_dispatch_embed` and `_dispatch_structured` removed; dispatch inlined

### Removed
- `lex-llm-gateway` auto-loading (`begin/rescue LoadError` block removed)
- `gateway_loaded?` and `gateway_chat` helper methods
- `_dispatch_embed` and `_dispatch_structured` indirection methods

## [0.4.0] - 2026-03-23

### Added
- `Pipeline::Request`: Data.define struct with `.build` and `.from_chat_args` for unified request representation
- `Pipeline::Response`: Data.define struct with `.build`, `.from_ruby_llm`, and `#with` for immutable responses
- `Pipeline::Profile`: Caller-derived profiles (external/gaia/system) with step skip logic
- `Pipeline::Tracing`: Distributed tracing with trace_id, span_id, and exchange_id generation
- `Pipeline::Timeline`: Ordered event recording with participant tracking
- `Pipeline::Executor`: 18-step pipeline skeleton with profile-aware step execution
- `Pipeline::Steps::Metering`: Metering event builder absorbed from lex-llm-gateway
- `CostEstimator`: Model cost estimation with fuzzy matching, absorbed from lex-llm-gateway
- `Fleet::Dispatcher`: Fleet RPC dispatch absorbed from lex-llm-gateway
- `Fleet::Handler`: Fleet request handler absorbed from lex-llm-gateway
- `Fleet::ReplyDispatcher`: Correlation-based reply routing for fleet RPC
- Feature-flagged `pipeline_enabled` setting (default: false) for incremental rollout
- Pipeline path in `_dispatch_chat` activated by `pipeline_enabled: true`

## [0.3.32] - 2026-03-23

### Added
- `Hooks::Reflection`: after_chat hook that extracts knowledge from conversations
- Detects decisions, patterns, and facts using regex markers
- Publishes extracted entries to Apollo via AMQP or direct ingest
- Cooldown-based dedup (5 min) and async extraction to avoid blocking
- `summary` method for introspection of extraction history

## [0.3.31] - 2026-03-23

### Added
- `Compressor.deduplicate_messages`: removes near-duplicate messages from conversation history using Jaccard similarity on word sets
- Configurable similarity threshold (default 0.85), keeps last occurrence, same-role-only comparison
- Skips short messages (< 20 chars) to avoid false positives

## [0.3.30] - 2026-03-23

### Added
- `Scheduling.status`: returns hash with current scheduling state (peak hours, defer intents, next off-peak)
- `Batch.status`: returns hash with queue size, priority breakdown, oldest entry, config

## [0.3.29] - 2026-03-23

### Added
- `EscalationTracker`: global escalation history with summary analytics
- Tracks model escalations (from_model, to_model, reason, tier changes)
- `summary` aggregates by reason, source model, and target model
- `escalation_rate` reports escalation frequency within configurable time windows
- Capped at 200 entries with automatic eviction

## [0.3.28] - 2026-03-23

### Added
- QualityChecker: truncation detection for responses cut off mid-sentence
- QualityChecker: refusal detection for model refusal patterns ("I can't", "as an AI")
- REFUSAL_PATTERNS constant with configurable regex patterns
- 6 new specs covering truncation and refusal detection

## [0.3.27] - 2026-03-23

### Added
- `Compressor.summarize_messages` for LLM-based conversation summarization
- Uses configurable model (default: gpt-4o-mini) for context window compression
- Falls back to aggressive stopword compression when LLM unavailable
- Short conversations returned uncompressed to avoid unnecessary API calls

## [0.3.26] - 2026-03-23

### Changed
- Enhanced ShadowEval with result history, cost comparison, and summary analytics
- `compare` now includes primary_cost, shadow_cost, and cost_savings ratio
- Added `history`, `clear_history`, and `summary` class methods
- History capped at 100 entries with automatic eviction
- Cost estimation uses CostTracker pricing when available

## [0.3.25] - 2026-03-23

### Added
- `Hooks::BudgetGuard` before_chat hook: blocks LLM calls when session cost budget is exceeded
- `BudgetGuard.status` returns enforcing state, spent, remaining, and ratio
- `BudgetGuard.remaining` returns remaining budget in USD
- Configurable via `llm.budget.session_usd` in settings (disabled when 0 or unset)
- Auto-installed during `LLM.start` only when budget is configured
- 10 specs covering blocking, passthrough, remaining, status, and enforcing checks

## [0.3.24] - 2026-03-23

### Added
- Auto cost-tracking hook: records per-request cost via `CostTracker` after every LLM call
- `Hooks::CostTracking.install` registers an `after_chat` hook during `LLM.start`
- Extracts usage tokens and model from response, feeds into in-memory `CostTracker.record`
- Opt-out via `llm.cost_tracking.auto: false` in settings
- 9 specs covering hook installation, token extraction, model fallback, and edge cases

## [0.3.23] - 2026-03-23

### Added
- Auto-metering hook: records token usage after every LLM call via gateway MeteringWriter or AMQP transport
- `Hooks::Metering.install` registers an `after_chat` hook during `LLM.start`
- Extracts input/output tokens, provider, model, status from response
- Opt-out via `llm.metering.auto: false` in settings
- 11 specs covering hook installation, data extraction, availability checks, and edge cases

## [0.3.22] - 2026-03-23

### Changed
- `Batch.submit_single` now calls `Legion::LLM.chat_direct` instead of returning a stub response
- Batch flush returns `status: :completed` on success or `status: :failed` with error on exception
- `OffPeak` module now delegates to `Scheduling` (consolidated duplicate peak-hour logic)
- `Scheduling.peak_hours?` and `Scheduling.next_off_peak` accept optional `time` parameter

## [0.3.21] - 2026-03-23

### Added
- `Legion::LLM::ToolRegistry` thread-safe tool class registry for auto-attaching tools to chat sessions
- Wire ToolRegistry into `chat_single` so globally registered tools are available in every session

### Fixed
- Fix `CostTracker.settings_pricing` reading from wrong settings key (`:'legion-llm'` instead of `:llm`)
- Fix `ShadowEval.evaluate` not passing `messages:` to shadow model (shadow got no context to respond to)

## [0.3.20] - 2026-03-22

### Changed
- Tightened gemspec dependency version constraints: `legion-logging >= 1.2.8`, `legion-settings >= 1.3.12`

## [0.3.19] - 2026-03-22

### Changed
- Added `Legion::Logging` calls to all silent rescue blocks (28 total) so no exception is swallowed without a trace
- `arbitrage.rb`, `batch.rb`, `scheduling.rb`, `router.rb`, `gateway_interceptor.rb`: `.warn` on settings unavailable
- `cache.rb`: `.warn` on llm_settings failure
- `claude_config_loader.rb`: `.debug` on JSON read failure (expected for missing files)
- `cost_tracker.rb`: `.warn` on settings_pricing failure
- `daemon_client.rb`: `.warn` on health check failure and fetch_daemon_url failure, `.debug` on JSON parse failure
- `discovery/ollama.rb`: `.debug` on base_url and discovery_settings failures
- `discovery/system.rb`: `.debug` on discovery_settings failure
- `embeddings.rb`: `.warn` on batch embedding failure
- `hooks/rag_guard.rb`: `.debug` on individual evaluator failure
- `hooks.rb`: `.warn` on before_chat and after_chat hook failures
- `providers.rb`: `.debug` on Ollama connection check failure
- `quality_checker.rb`: `.debug` on JSON validation failure
- `structured_output.rb`: `.warn` on retry failure
- `llm.rb`: `.debug` on lex-llm-gateway LoadError, `.warn` on escalation attempt failure, publish_escalation_event failure, and apply_response_guards failure

## [0.3.18] - 2026-03-22

### Added
- Logging across routing, health tracking, caching, and discovery subsystems
- `Router.resolve`: `.info` on route decision (tier/provider/model/rule), `.debug` on candidate filtering counts, `.debug` when no rules match
- `Router::HealthTracker`: `.warn` on circuit state transitions (closed->open, half_open->open, open->half_open, any->closed), `.debug` on latency penalty applied
- `Router::Rule`: `.debug` on intent mismatch, schedule constraint rejections (valid_from, valid_until, hours, days)
- `Cache`: `.debug` on cache miss and cache write, `.warn` on swallowed get/set errors
- `ResponseCache`: `.warn` on spool overflow to disk, `.debug` on async poll status, `.warn` on fail_request
- `DaemonClient`: `.warn` on mark_unhealthy, `.warn` on 403/429 responses, `.info` on health check result
- `StructuredOutput`: `.warn` on JSON parse failure with attempt count, `.debug` when using prompt-based fallback
- `Compressor`: `.debug` on compression applied (level, original length, compressed length)
- `Discovery::Ollama`: `.warn` on HTTP failure, `.debug` on model list refresh with count
- `Discovery::System`: `.warn` on system command failures (sysctl, vm_stat, /proc/meminfo)
- `ShadowEval`: `.debug` on evaluation triggered, `.warn` on failure
- `Scheduling`: `.debug` on defer decision
- `OffPeak`: `.debug` on peak hour check result
- `Arbitrage`: `.debug` on model selection result

### Changed
- `Router::Rule#within_schedule?` refactored to extract `schedule_rejection` helper (reduces cyclomatic complexity)

## [0.3.17] - 2026-03-22

### Added
- `Legion::LLM::OffPeak` module for off-peak scheduling: `peak_hour?`, `should_defer?(priority:)`, `next_off_peak` — defers non-urgent LLM requests during configurable peak hours (default 14:00-22:00 UTC)
- `Legion::LLM::CostTracker` module for per-request cost tracking: `record(model:, input_tokens:, output_tokens:)`, `summary(since:)` with by-model breakdown, configurable pricing table via settings, thread-safe accumulator

## [0.3.16] - 2026-03-22

### Fixed
- `chat_single` now accepts and forwards `message:` kwarg, calling `session.ask(message)` when present instead of returning a bare session object
- `chat_direct` passes `message:` through to `chat_single` in the non-escalation branch
- Add `FRAMEWORK_KEYS` constant to strip Runner.run metadata kwargs (`task_id`, `source`, `timestamp`, etc.) before passing to RubyLLM
- Move `FRAMEWORK_KEYS` out of `private` scope (constants are not affected by `private` in Ruby)

## [0.3.15] - 2026-03-21

### Changed
- Pin ruby_llm dependency from `>= 1.0` to `~> 1.13` to prevent breaking changes from a future 2.0 release

## [0.3.14] - 2026-03-21

### Added
- `Legion::LLM::Arbitrage` module for cost-aware model selection: configurable cost table (per-1M-token input/output prices), `cheapest_for(capability:, max_cost:)` filters eligible models and returns the cheapest, `estimated_cost` for per-request USD estimates, settings-defined cost_table overrides, quality_floor and capability-tier filtering
- `Legion::LLM::Batch` module for non-urgent request batching: `enqueue` stores requests in an in-process queue with UUID tracking, `flush` groups by provider/model and invokes callbacks, configurable window_seconds and max_batch_size, `reset!` for test isolation
- `Legion::LLM::Scheduling` module for off-peak deferral: `should_defer?(intent:, urgency:)` checks configurable peak hours and intent eligibility, `peak_hours?` evaluates UTC hour against configurable range, `next_off_peak` returns next off-peak window capped at max_defer_hours
- Default settings for all three features under `llm.arbitrage`, `llm.batch`, `llm.scheduling` — all disabled by default (opt-in)
- 3 new spec files: `arbitrage_spec.rb` (18 examples), `batch_spec.rb` (16 examples), `scheduling_spec.rb` (24 examples)

## [0.3.13] - 2026-03-21

### Added
- `Legion::LLM::Hooks::RagGuard` module with `check_rag_faithfulness` for post-generation RAG faithfulness evaluation via lex-eval
- `Legion::LLM::Hooks::ResponseGuard` module with `guard_response` as the central dispatch point for post-generation safety checks
- Response guard wired into `_dispatch_chat`: fires when `Legion::Settings[:llm][:response_guards][:enabled]` is true, attaches `_guard_result` metadata to the response hash without blocking
- RAG guard skips gracefully when lex-eval is unavailable (returns `reason: :eval_unavailable`) or context is not provided (returns `reason: :no_context`)
- Settings keys: `llm.rag_guard.enabled`, `llm.rag_guard.threshold` (default 0.7), `llm.rag_guard.evaluators` (default `[:faithfulness, :rag_relevancy]`)
- 19 new specs in `spec/legion/llm/hooks/rag_guard_spec.rb` and `spec/legion/llm/hooks/response_guard_spec.rb`

## [0.3.12] - 2026-03-19

### Added
- `Legion::LLM::Cache` module with deterministic SHA256 key generation, guarded `get`/`set`, and `enabled?` check
- Application-level response caching in `chat_direct` via `legion-cache` (Legion::Cache guard required)
- Cache skip conditions: `cache: false` option, `temperature > 0`, nil message, or cache disabled
- Cache hits return `{ cached: true }` merged into response metadata
- Anthropic prompt caching support: injects `cache_control: { type: "ephemeral" }` into system messages longer than `min_tokens` when provider is anthropic
- `prompt_caching` settings section with `enabled`, `min_tokens`, `response_cache.enabled`, `response_cache.ttl_seconds` defaults
- 25 new specs in `spec/legion/llm/cache_spec.rb` covering key determinism, hit/miss flows, skip conditions, and Legion::Cache unavailability guard

## [0.3.11] - 2026-03-20

### Added
- `Legion::LLM::Hooks` module with before/after chat hook registry
- `Hooks.before_chat` and `Hooks.after_chat` for registering interceptor blocks
- `Hooks.run_before` and `Hooks.run_after` with `:block` action support for guardrail enforcement
- `Hooks.reset!` for test isolation
- Before/after hook invocation wired into `_dispatch_chat` for transparent request interception

## [0.3.10] - 2026-03-20

### Added
- `PrivacyModeError` raised when cloud LLM tier is used with `enterprise_data_privacy` enabled
- `assert_cloud_allowed!` guard in `chat_single` and `ask_direct` blocks cloud-tier dispatch
- `Router.tier_available?(:cloud)` returns false when enterprise privacy mode is active
- Cloud provider detection covers bedrock, anthropic, openai, gemini, and azure

## [0.3.9] - 2026-03-20

### Added
- OpenInference OTel span wrapping for chat, embed, and structured methods

## [0.3.8] - 2026-03-20

### Added
- Azure AI Foundry provider: `api_base`, `api_key`, `auth_token` settings
- `configure_azure` wires RubyLLM for Azure OpenAI endpoints (api-key or bearer token auth)
- Azure added to auto-detection priority chain (position 5, between Gemini and Ollama)
- Credentials support `vault://` and `env://` resolver URIs via settings secret resolver

## [0.3.7] - 2026-03-19

### Added
- `ResponseCache` module for async response delivery via memcached with spool overflow at 8MB
- `DaemonClient` module for HTTP routing to LegionIO daemon with health caching (30s TTL)
- `Legion::LLM.ask` one-shot method: daemon-first routing with direct provider execution
- `DaemonDeniedError` and `DaemonRateLimitedError` error classes
- Daemon settings: `daemon.url` and `daemon.enabled` in defaults
- HTTP status code contract: 200 (cached), 201 (sync), 202 (async poll), 403, 429, 503

## [0.3.6] - 2026-03-18

### Added
- Add `lex-claude`, `lex-gemini`, `lex-openai` as runtime dependencies (AI provider extensions)

## [0.3.5] - 2026-03-18

### Added
- Gateway integration: `chat`, `embed`, `structured` delegate to `lex-llm-gateway` when loaded for automatic metering and fleet dispatch
- `chat_direct`, `embed_direct`, `structured_direct` methods bypass gateway (used by gateway runners to avoid recursion)
- Gateway integration spec (8 examples)

## [0.3.4] - 2026-03-18

### Added
- Auto-configure LLM providers from environment variables (`AWS_BEARER_TOKEN_BEDROCK`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `CODEX_API_KEY`, `GEMINI_API_KEY`)
- `ANTHROPIC_MODEL` env var sets default model for Anthropic and Bedrock providers
- Import Claude CLI config from `~/.claude/settings.json` and `~/.claude.json`
- Auto-detect Ollama via local port probe (no env var needed)
- Auto-enable providers when credentials are found in environment

## [0.3.3] - 2026-03-17

### Added
- `Router::GatewayInterceptor`: optional gateway routing mode for cloud-tier LLM calls
- Gateway settings: endpoint, API key, model policy per risk tier, fallback_to_direct
- Identity header builder: X-Agent-Id, X-Tenant-Id, X-AIRB-Project-Id, X-Risk-Tier
- Model selection policy: fnmatch-based allowlist per risk tier
- Wired gateway interceptor into `chat_single` for automatic cloud-tier interception

## [0.3.2] - 2026-03-16

### Added
- `Legion::LLM::Embeddings` module — structured wrapper around RubyLLM.embed with `generate`, `generate_batch`, `default_model`
- `Legion::LLM::ShadowEval` module — parallel evaluation on cheaper model with configurable sample rate for quality comparison
- `Legion::LLM::StructuredOutput` module — JSON schema enforcement with native `response_format` for capable models and prompt-based fallback with retry logic
- `embed_batch` and `structured` convenience methods on `Legion::LLM`
- `Settings.dig` support in spec_helper for nested settings access in tests

## [0.3.1] - 2026-03-16

### Removed
- `vault_path` provider setting (superseded by universal `vault://` resolver in legion-settings 1.3.0)
- `resolve_credentials` and related methods from Providers module

## [0.3.0] - 2026-03-16

### Added
- Model escalation on retry: automatic fallback to more capable models on hard or quality failures
- `Router.resolve_chain` returns ordered `EscalationChain` of fallback resolutions
- `QualityChecker` module with built-in heuristics (empty, too_short, repetition, json_parse) and pluggable checks
- `EscalationHistory` mixin tracks attempts on response objects (`escalated?`, `escalation_history`, `final_resolution`)
- `chat(escalate: true, message:)` retry loop with configurable `max_escalations:` and `quality_check:`
- HealthTracker `:quality_failure` signal with half-weight failure counting (6 quality failures to trip circuit)
- AMQP transport: `llm.escalation` exchange + `EscalationEvent` message for fleet-wide observability
- Settings: `routing.escalation.enabled`, `max_attempts`, `quality_threshold`
- Helper passthrough: `llm_chat` accepts `escalate:`, `max_escalations:`, `quality_check:`

## [0.2.3]

### Added
- Timezone support for routing schedule windows via TZInfo
- `within_schedule?` converts `now` to the schedule's IANA timezone before evaluating hours and days
- `tzinfo` (>= 2.0) runtime dependency

## [0.2.2]

### Added
- `Legion::LLM::Discovery::Ollama` module — queries Ollama `/api/tags` for pulled models with TTL cache
- `Legion::LLM::Discovery::System` module — queries OS memory (macOS `vm_stat`/`sysctl`, Linux `/proc/meminfo`) with TTL cache
- Router step 4.5: rejects Ollama rules where model is not pulled or exceeds available memory
- Discovery settings: `enabled`, `refresh_seconds`, `memory_floor_mb` under `Legion::Settings[:llm][:discovery]`
- Startup discovery: logs available Ollama models and system memory when Ollama provider is enabled

### Changed
- Added SimpleCov for test coverage reporting

## [0.2.1]

### Added
- `Legion::LLM::Compressor` module for deterministic prompt compression
- Three compression levels: light (articles/filler), moderate (+connectives), aggressive (+low-signal words, whitespace collapse)
- Code block protection (fenced and inline code preserved)
- `compress_level` field on `Router::Resolution` for routing-driven compression
- `compress:` parameter on `llm_chat` helper for opt-in compression
- Routing rules can specify `compress_level` in target to auto-compress for cost-sensitive tiers

## [0.2.0]

### Added
- Dynamic weighted routing engine (`Legion::LLM::Router`)
- Intent-based dispatch with privacy, capability, and cost dimensions
- Priority-based rule matching with time-based schedule windows
- Cost multipliers for economic routing (e.g., provider promotions)
- HealthTracker with circuit breaker pattern and latency rolling window
- Pluggable signal handlers for extensible health monitoring
- `intent:` and `tier:` parameters on `chat`, `llm_chat`, and `llm_session`
- Routing rules configurable via `Legion::Settings[:llm][:routing]`
- Three-tier routing: local (Ollama), fleet (Transport/AMQP), cloud (API providers)

## v0.1.0
* Initial release
* Core module with start/shutdown lifecycle
* Provider configuration (Bedrock, Anthropic, OpenAI, Gemini, Ollama)
* Vault credential resolution for all providers
* Chat, embed, and agent convenience methods
* Extension helper mixin for LEX extensions
* Auto-detection of default model from enabled providers
