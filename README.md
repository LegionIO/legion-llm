<h1 align="center">Legion LLM</h1>

<p align="center"><b>One endpoint. Any client. Any model. Every direction.</b></p>

<p align="center">
  A <b>universal translation proxy</b> for LLM traffic — point any OpenAI- or Anthropic-compatible
  tool at it and reach <i>any</i> backend (Bedrock, Anthropic, OpenAI, vLLM, Ollama, or a shared GPU
  fleet), with routing, escalation, mid-stream failover, metering, audit, and aggressive context
  curation handled in between.
</p>

<p align="center">
  <img alt="License" src="https://img.shields.io/badge/license-Apache--2.0-blue.svg">
  <img alt="Ruby" src="https://img.shields.io/badge/ruby-3.4%2B-CC342D.svg">
  <img alt="Version" src="https://img.shields.io/badge/version-0.16.104-informational.svg">
  <img alt="Tests" src="https://img.shields.io/badge/tests-3200%2B%20examples%20·%200%20failures-success.svg">
  <img alt="RuboCop" src="https://img.shields.io/badge/rubocop-0%20offenses-success.svg">
</p>

```
┌───────────────────────────────┐     ┌─────────────────┐     ┌──────────────────────────┐
│ CLIENTS · any dialect         │     │ CANONICAL CORE  │     │ PROVIDERS · any backend  │
├───────────────────────────────┤     ├─────────────────┤     ├──────────────────────────┤
│ OpenAI    /v1/chat/completions│     │ parse once      │     │ Bedrock · Anthropic      │
│ OpenAI    /v1/responses       │ ──▶ │ route · execute │ ──▶ │ OpenAI · vLLM · Ollama   │
│ Anthropic /v1/messages        │     │ render once     │     │ Fleet GPUs  (local = $0) │
└───────────────────────────────┘     └─────────────────┘     └──────────────────────────┘
       request parses once ───▶   route · execute · curate · meter   ───▶ provider's wire format
       caller's dialect   ◀─── render once from canonical  ◀───   provider response normalized
```

> Every request is parsed **once** into a single canonical form, routed and executed, then rendered
> **once** back into whatever dialect the caller asked for. No passthrough. No provider-name
> branching outside the translators. A Claude Code session can be served by an OpenAI Responses
> backend — or the reverse — and never know the difference.

### Highlights

- 🔀 **N × N any-to-any.** N client formats × N providers, in every direction, through one canonical core.
- ✂️ **86.8% less context, validated** against actual wire-payload size — not an estimate. In a same-task head-to-head review of a 152-file PR: **34.5× less** conversation context, **4× faster**, **$0** on a local GPU, with **equivalent answer quality** on the review and recall tasks. ([details](#context-curation-that-actually-works))
- 🧰 **True execution proxy.** Server-side tools run server-side and come back as results; the client never sees a phantom pending action, and the upstream model always sees what happened.
- 🔌 **Drop-in compatible.** Works with existing OpenAI and Anthropic SDKs by changing one `base_url`. ([usage](#usage))
- ♻️ **Self-healing routing.** Five tiers, automatic escalation, **mid-stream provider failover**, per-instance circuit breakers, capability-aware model selection.
- 🛡️ **Compliance built in.** `model_whitelist`/`model_blacklist` enforced at dispatch, fail-closed; every request exit emits metering + audit.
- ✅ **Proven by a millisecond test matrix.** A real in-process Sinatra app replays the full client × scenario matrix on every run, so the contracts above can't silently regress.

## Why Legion LLM

### N × N: any client, any provider, every direction

Most LLM gateways are passthroughs: they shuttle bytes from one OpenAI-shaped client to one OpenAI-shaped backend. Legion is different. The hard problem is the **combinatorial explosion** of client dialects against provider backends:

- **N client formats** — callers speak whatever API they already use: OpenAI Chat (`/v1/chat/completions`), OpenAI Responses (`/v1/responses`), Anthropic Messages (`/v1/messages`).
- **N provider backends** — a request can land on any provider: Bedrock, Anthropic, OpenAI, vLLM, Ollama, fleet GPUs.

Instead of maintaining a bespoke adapter for every client × provider pair (N × N adapters), **every request is parsed once into a single canonical representation, routed and executed, then rendered once back into the caller's dialect.** Each provider's wire-format translation lives entirely inside its `lex-llm-*` gem — nothing in the router, executor, or routes ever branches on a provider name.

The result: **any client → any provider, in every direction.** A Claude Code session hitting `/v1/messages` can be served transparently by an OpenAI Responses backend (or the reverse), and gets a faithful response in exactly the dialect it asked for.

### Execution proxy, not a passthrough

To the **client**, Legion looks like a server-side execution surface: LegionIO-resolved tools run *server-side* and appear in canonical server-tool shapes — the client never sees a pending action for a tool Legion already executed. To the **provider**, Legion looks like the client: the same tool-use/tool-result exchange shows up in the next turn in that provider's wire format, so the model always knows what happened. This "always translate, never passthrough" contract is verified on every test run by an in-process matrix harness that replays the full client × scenario matrix in milliseconds.

Local tools use the MCP SDK adapter in-process. `/v1/responses` exposes these executions as documented `mcp_call` items with arguments, results, and streaming lifecycle events. `/v1/messages` retains its server-tool blocks; `/v1/chat/completions` includes a visible call/result transcript in assistant content. Tool execution makes no HTTP request back into the daemon.

### Context curation that actually works

Long agentic sessions die by a thousand tokens: every turn re-sends the entire history, thinking blocks, and stale tool output, and context grows without bound. Legion's **Curator** (`Legion::LLM::Context::Curator`) runs asynchronously after each turn and keeps the payload bounded — without losing the information the model needs to stay coherent.

**Validated against ground truth** (actual wire-payload size, not estimates), across 29 turns over 8 conversations:

| Metric | Without curation | With curation | Result |
|--------|------------------|---------------|--------|
| Tokens that *would* have been sent | 2,556,548 | — | — |
| Tokens *actually* sent | — | 337,608 | **86.8% reduction** |

A head-to-head review of the *same* 152-file pull request — Claude → Bedrock (Opus) directly vs. Claude → Legion → vLLM (Gemma 4 31B on an H200) — shows what that means in practice:

| Metric (turn 3) | Claude direct | Through Legion | Ratio |
|-----------------|---------------|----------------|-------|
| Conversation/messages tokens | 41.4K (growing ~7K/turn, unbounded) | 1.2K (flat, sub-2K) | **34.5× less** |
| Response time | 29s | 7s | **4× faster** |
| Cost | frontier pricing | $0 (local GPU) | **∞** |

Both produced correct, specific technical answers and passed a multi-question recall test that required context from earlier turns — so on this class of task the savings are *not* paid for in quality. (Separate reasoning-ceiling testing found the 31B local model handles 80%+ of tasks but can stumble on genuinely hard reasoning; that work should still route to a frontier tier — which is exactly what the router's escalation does automatically.) The Curator composes several deterministic strategies:

| Strategy | Effect |
|----------|--------|
| `strip_thinking` | Removes reasoning blocks from prior turns (e.g. 69K chars → ~240) |
| `distill_tool_result` | Summarizes tool results larger than ~2K chars |
| `fold_resolved_exchanges` | Collapses completed tool-use/tool-result pairs |
| `evict_superseded` | Drops a file read once a later read of the same file supersedes it |
| `dedup_similar` | Jaccard-similarity dedup at a 0.85 threshold |
| `drop_and_archive` | Archives overflow to the knowledge store rather than discarding it |

Per-turn summary computation is queued after the turn, outside the tool loop. Context-load compaction and archival still run synchronously; this change does not remove their latency. With a 60K-token target the previously validated payloads stayed in the 40–56K range.

### The knowledge loop

`drop_and_archive` is the strategy that makes curation more than a bigger trash can: instead of discarding overflow context, it sends it to the Apollo knowledge store, where it stays retrievable on future turns. Client-side compaction is lossy truncation — once it's gone, it's gone. This is archival: a fact from turn 3 can resurface at turn 300.

Archive-driven removal occurs only after confirmed persistence, including a confirmed existing-content duplicate. Failed, malformed, unknown, or async-only acknowledgments retain the frozen archive submission for a later attempt. Independent automatic compaction can still replace active history. A mixed-backend response must contain a confirmed persisted result; publishing an archive request alone is insufficient.

Replay-safe storage and append-preserving archival address
[#207](https://github.com/LegionIO/legion-llm/issues/207) and [#214](https://github.com/LegionIO/legion-llm/issues/214).
The [approved design](https://github.com/LegionIO/legion-llm/issues/207#issuecomment-7535369738)
and [regression/release contract](https://github.com/LegionIO/legion-llm/issues/207#issuecomment-7537995986)
cover the following behavior:

- **Interrupted retries.** If an HTTP client retries a previously delivered submission, the new answer enters visible history after its own write completes. A failed write leaves the earlier answer available where the conversation still has it. After a cold start the client may supply that transcript. A new question with the same wording can still receive its own answer.
- **Delivery intent:** native and public Ruby requests default to `history_mode: :replay`, matching full-history callers such as `legion chat` and Kai. Set `history_mode: :delta` when every supplied message is new, including repeated system/user pairs and multi-message turns. Chat Completions and Anthropic Messages use replay; Responses uses delta when its body supplies `conversation` or `previous_response_id`, otherwise replay. A stable conversation/thread header alone does not imply delta. This selects ingestion behavior, not previous-response recovery or a different conversation-ID resolver.
- **Contextual replay:** multi-message replay is reconciled against an ordered occurrence journal, including archived history. Full, suffix, mixed, and reordered replays retain recognized identities. A singleton or direct append remains new. Delta occurrences also enter the journal so later replay recognizes them.
- **Concurrency:** one maintenance owner handles compaction/archive I/O; another request takes a nonblocking read-only snapshot instead of waiting. It may apply existing curated records to its prompt but skips optional LLM compaction and cannot publish that projection or duplicate the owner's archive submission. Final context-budget enforcement still applies. Journal alignment runs outside the payload write lock; reads and internal writes continue.
- **Uncertain acknowledgments:** retry the exact frozen payload, backend, and covered IDs. Independent compaction continues while acknowledgment is pending or archival is disabled. Later confirmation removes only still-resident archived IDs when compaction superseded the old projection; it never restores old retained rows. Commits preserve concurrent appends and current internal records. Confirmation finishes local cleanup before fallible bookkeeping; backend delivery is not claimed exactly-once.
- **Curation identity:** summaries substitute only by source UUID, never recycled sequence or equal text. Delayed jobs cannot write into a recreated or evicted conversation.

The journal contains signatures and UUID bindings, not archived bodies. It grows with admitted
occurrences for that in-memory record's lifetime and ends on reset, explicit recreation, or eviction.
General reordered-history alignment retains quadratic worst-case time and linear working memory.
An immutable signature-position index accelerates changed-prefix replay and sparse LCS rows without
changing deterministic matching. This does not solve
[#215](https://github.com/LegionIO/legion-llm/issues/215)'s remaining synchronous curation work or
[#216](https://github.com/LegionIO/legion-llm/issues/216)'s derived-record retention.
Provider adapters and Apollo remain unchanged.

Apollo is two stores. The local per-node store ([legion-apollo](https://github.com/LegionIO/legion-apollo)) starts knowledge at confidence 0.5, corroborates at +0.15, decays at 0.005 per pass, and archives below 0.1 ([confidence.rb](https://github.com/LegionIO/legion-apollo/blob/main/lib/legion/apollo/helpers/confidence.rb)). The shared cross-node store ([lex-apollo](https://github.com/LegionIO/lex-apollo)) corroborates at +0.3 — only when a ≥0.9-cosine match arrives from a *different* provider — and begins time decay after 168 hours. The pipeline steps here use the local store (`Legion::Apollo::Local`).

Lifecycle status in the local store moves through `pending` → `confirmed` / `disputed` → `deprecated` / `archived`. The shared store is backed by PostgreSQL+pgvector (`lib/legion/extensions/apollo.rb`).

The inference pipeline uses these stores in three ways.

- When enabled, `knowledge_capture` evaluates eligible responses for Apollo writeback.
- `rag_context` (`lib/legion/llm/inference/steps/rag_context.rb`) queries Apollo — via the shared-store runner when available, falling back to `Legion::Apollo.retrieve(scope: :all)`, which merges local and shared results — and injects relevant knowledge into the request before it goes out.
- `gaia_advisory` asks GAIA for guidance. The executor budgets both the standing profile in system instructions and the current task guidance on a dispatch copy of the admitted user turn.

RAG merges general and conversation-history results in retrieval order, removes excluded sources and duplicate facts, then applies one combined `llm.rag.full_limit` or `compact_limit`. A smaller GAIA context limit takes precedence. Duplicate identity uses a content hash when available, then a source-scoped entry ID, then content type and text. Failed retrievals contribute no entries; an explicit successful empty response remains distinct from an unavailable or skipped retrieval.

The receipts for this loop aren't a separate claim: RAG-injected tokens are a recorded column in the lex-llm-ledger aggregates already published in [docs/curation-production-metrics.md](docs/curation-production-metrics.md).

### Live context-reduction logs

At INFO level, curation, compaction, thinking removal, and tool-result trimming
report `stripped N characters`, retaining their existing `action=` and
conversation/request IDs. `chars_removed` is the actual net text-character
reduction for that transformation, not a token estimate, byte count, or memory
reclamation claim. Media data and message metadata are not counted.

`action=curate_turn_complete` reports the background worker's completed curation
snapshot, including zero-reduction runs. Stale/discarded publications do not emit
that completion event. This is a per-snapshot summary: do not add it to the
individual transformation counts or treat repeated snapshots as cumulative savings.
The new summaries contain counts, not conversation content.

```bash
tail -F ~/.legionio/logs/legion.log |
  grep --line-buffered -E 'stripped [0-9]+ characters|action=(curate_turn|archive_committed|rejected|deferred|discard)'
```

### Warning diagnostics

Tool output beginning with `{` or `[` can still be ordinary text. If the JSON
probe fails, Legion keeps the text fallback and reports a warning through
`handle_exception`. These probe diagnostics share one 60-second interval per
process. The next malformed result after that interval can produce another
warning.

The probe diagnostic includes the error class and content length. It excludes
the original tool output, parser cause and backtrace. Failures during optional
identity loading and provider timing also use sanitized warning diagnostics, keeping
dependency paths and provider metadata out of those reports. Missing optional
identity support and unavailable timing measurements retain their existing
fallbacks.

### And everything else you'd expect from a production gateway

Dynamic weighted routing across five tiers, automatic escalation and mid-stream provider failover, per-instance circuit breakers, capability-aware model selection, prompt compression, structured output, embeddings, fleet dispatch over AMQP, unified metering/audit on every request exit, and config-driven model-policy compliance (`model_whitelist`/`model_blacklist`, fail-closed). All of it is documented below.

## Installation

```ruby
gem 'legion-llm'
```

Or add to your Gemfile and `bundle install`.

## OpenAI / Anthropic API Compatibility

Any tool built for the OpenAI or Anthropic API can talk to Legion by changing its `base_url`. No custom headers, no special config — path determines the response format.

### Routes

| Method | Path | Description |
|--------|------|-------------|
| `POST` | `/v1/chat/completions` | OpenAI-compatible chat (streaming via `data: [DONE]`) |
| `GET`  | `/v1/models` | Unified model catalog across all providers |
| `GET`  | `/v1/models/:id` | Single model detail |
| `POST` | `/v1/embeddings` | OpenAI-compatible embedding generation |
| `POST` | `/v1/messages` | Anthropic-compatible messages (streaming via typed events) |

### Usage

Point any OpenAI SDK at Legion:

```python
from openai import OpenAI

client = OpenAI(base_url="http://localhost:4567/v1", api_key="your-legion-key")
response = client.chat.completions.create(
    model="us.anthropic.claude-sonnet-4-6-v1",
    messages=[{"role": "user", "content": "Hello"}]
)
```

Or any Anthropic SDK:

```python
from anthropic import Anthropic

client = Anthropic(base_url="http://localhost:4567/v1", api_key="your-legion-key")
response = client.messages.create(
    model="us.anthropic.claude-sonnet-4-6-v1",
    max_tokens=1024,
    messages=[{"role": "user", "content": "Hello"}]
)
```

Requests flow through the full Inference pipeline — routing, metering, audit, quality checks — then the response is translated back into the caller's expected format.

### Image inputs

Anthropic `image` source envelopes, OpenAI Chat `image_url` parts, and Responses
`input_image` parts normalize to canonical image blocks. Supported sources are
absolute HTTP(S) URLs and nonempty base64 data with an explicit image MIME type.
MIME types are lowercased and `image/jpg` becomes `image/jpeg`. ASCII whitespace
and omitted base64 padding are normalized; invalid encodings still return 400.
Image formats such as HEIC remain available to providers that support them;
the selected provider determines format support.

Mixed text/image order is preserved. Anthropic `tool_result` images retain their
tool-call association. Image `detail` and `cache_control` survive the canonical
inference boundary; their provider-wire rendering belongs to the selected
`lex-llm-*` adapter. Image requests require a vision-capable routing candidate.

Malformed sources, provider-specific `file_id` references, Responses
`image_generation_call` history, and unsupported content block types are rejected with HTTP 400
(`invalid_request_error`) before an event stream opens. They are not silently
converted to empty images or discarded.

### Canonical execution and routing ownership

Equivalent text fragments preserve their exact whitespace across all three client
dialects. Plain text converges to one string; annotated text and mixed media retain
their ordered canonical blocks.

Text-block citations and metadata survive ingress without changing the original
client history. System instructions use the canonical string contract, including
cached OpenAI Chat system text. History reduction applies leading-thinking removal
and `tools.result_max_dispatch_chars` to both strings and annotated text blocks;
surviving blocks retain their metadata and media remain in order. The tool-result
cap is shared across text blocks in a message, not applied separately to each block.
The same limit applies to active server tool results. Plain text previews
end with a truncation notice. With `tools.preserve_active_json` enabled
by default, an active JSON object or array stays intact when it fits the
selected provider's context, including the system prompt, available tools
and reserved output. Set this switch to `false` for a strict character
limit on those results as well. Large JSON previews are clearly marked
strings, so a model can distinguish them from a complete object.

Set `tools.result_max_dispatch_chars` to zero to disable trimming. The
router still checks the complete request before dispatch. Client responses
and the conversation journal keep the full result and original call ID.
A follow-up can reuse a matching tool exchange without another execution
or a second copy of its result in the system prompt.

For a tool name longer than the provider's 64-character limit, the proxy
keeps a readable prefix and a stable digest suffix. Registry lookup and named
selection use the same projection. A valid name of 64 characters or fewer
keeps its spelling.

`Router.new(request:, operation:, body_model:, **)` creates one Router for the
logical request. Its included `Routing::Requirements` module initializes required
capabilities, input/output bounds, modality, explicit pins, the body-model hint
decision and the attempt limit once during construction. The shared
`Legion::Extensions::Llm::Routing::RequestRequirements` contract validates and
freezes those values before they become Router instance fields. Callers use direct
readers such as `router.maximum_attempts` and `router.required_capabilities`; there
is no standalone requirements builder or nested requirements API.

Canonical tool history requires tool capability even when no new tool definitions
are supplied. Request policy uses the settings generation captured at ingress.
Each lane decision reads one immutable live Inventory snapshot; filters compare
the Router's request facts with published evidence, ranking consumes stored weights,
and dispatch preserves the resulting exact Selection. Retries retain the same
Router, immutable facts and request-local attempt state.

Rejection classification uses candidates inside the request's hard pins and
operation scope. An unrelated provider's unknown or initializing state cannot
soften a settled failure into a retryable error. Initializing publications remain
relevant when their authoritative provider/instance keys match; their future
model and tier membership is not inferred. Diagnostic counts still cover the
captured inventory snapshot.

Chat Completions `reasoning_effort` is translated into canonical thinking controls
and preserved through inference and dispatch. Supported efforts, including `none`,
use the canonical validation vocabulary; invalid values return HTTP 400 before
provider execution. An omitted effort remains absent and no budget is invented.

The client or configured output allowance remains the request's context reservation.
Before each provider call, canonical dispatch caps that allowance to the selected
lane's native maximum output when Inventory has known evidence. Unknown limits
leave the allowance unchanged. Retries and tool continuations derive the cap anew
from the original request and their selected lane; direct and fleet calls receive
the same effective canonical Params. The execution timeline records requested and
effective limits, evidence source, and attempt identity. Exhausting the effective
output limit still produces a token-limit stop, including `incomplete` Responses.

Fleet serialization preserves canonical media source enums through the shared
rehydration boundary. Signed binding/media tampering and Inventory mismatches
raise before provider execution. Boundary regressions exercise real provider
callables and signed worker execution with only external HTTP/key provisioning
substituted; they do not certify live model-service availability.

### Streaming

Both formats supported with correct SSE shapes:
- **OpenAI**: `data: {"choices":[{"delta":{"content":"..."}}]}` chunks, terminated by `data: [DONE]`
- **Anthropic**: Typed events — `message_start`, `content_block_start`, `content_block_delta`, `content_block_stop`, `message_delta`, `message_stop`
- **Native**: `/api/llm/inference` streams `text-delta`, optional `thinking-delta` events when `include_thinking: true`, tool lifecycle events, and a final `done` event. Structured provider content blocks are flattened to plain text in both streaming and non-streaming native responses so `content` remains a string for daemon clients.

Server-executed tool calls and results reach the shared stream observer as typed
Canonical tool calls when execution starts and completes. Responses and Anthropic
emit their corresponding lifecycle events before any subsequent model round
finishes; finalization does not replay already delivered events. Client-owned
calls never receive fabricated server results.

A server tool can call `Legion::LLM::Tools::Progress.report(message: 'Reviewing findings')`
while it runs. Messages, Responses and Chat Completions stream updates against
the current tool call. The final answer and token totals exclude status updates.

Tool-call fragments retain their authoritative IDs, names and incremental JSON
arguments. Provider-index correlation resets for each completion. An explicit
named tool choice remains enforced until the matching server call completes,
then continuation uses automatic choice without mutating the original request.
Typed Hash arguments are replaceable snapshots: their final value is emitted at
tool-call completion. Raw JSON argument fragments continue streaming incrementally;
an intermediate snapshot cannot prematurely close the client's argument JSON.
Anthropic tool blocks start with an empty `input` object; their arguments arrive
through `input_json_delta`, never through a premature opening snapshot.

### API Authentication

Config-driven via `settings[:llm][:api][:auth]`. Disabled by default for local dev and lite mode.

```json
{
  "llm": {
    "api": {
      "auth": {
        "enabled": false,
        "api_keys": ["key-1", "key-2"],
        "pass_through": false
      }
    }
  }
}
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `enabled` | Boolean | `false` | Enable auth for `/v1/` routes |
| `api_keys` | Array | `[]` | Accepted Bearer tokens and `x-api-key` values |
| `pass_through` | Boolean | `false` | Forward client token to the upstream provider instead of using Legion's own credentials |

When enabled, validates `Authorization: Bearer <token>` or `x-api-key` headers against the configured `api_keys` list. The client authenticates to Legion; Legion authenticates to providers separately.

## Configuration

Runtime tunables and their defaults are owned by [`settings.rb`](lib/legion/llm/settings.rb)
and its existing `settings/` modules. See [runtime settings](RUNTIME_SETTINGS.md)
for units, override behavior, storage paths and pool lifecycle.

Provider defaults now live in each `lex-llm-*` provider extension. `legion-llm` ships an empty `providers: {}` hash; settings files and extension registrations populate it at runtime.

Add to your LegionIO settings directory (e.g. `~/.legionio/settings/llm.json`):

```json
{
  "llm": {
    "default_model": "us.anthropic.claude-sonnet-4-6-v1",
    "default_provider": "bedrock",
    "providers": {
      "bedrock": {
        "enabled": true,
        "region": "us-east-2",
        "bearer_token": ["vault://secret/data/llm/bedrock#bearer_token", "env://AWS_BEARER_TOKEN"]
      },
      "ollama": {
        "enabled": true,
        "base_url": "http://localhost:11434",
        "instances": {
          "default": { "base_url": "http://localhost:11434" },
          "gpu_server": { "base_url": "http://gpu-server:11434" }
        }
      }
    }
  }
}
```

Credentials are resolved automatically by the universal secret resolver in `legion-settings` (v1.3.0+). Use `vault://` URIs for Vault secrets, `env://` for environment variables, or plain strings for static values. Array values act as fallback chains -- the first non-nil result wins.

### Provider Extensions (lex-llm-*)

Each provider is a standalone `lex-llm-*` gem that ships its own `default_settings`, model catalog, capability declarations, and optional provider-owned fleet worker actor. When a provider gem is loaded, `legion-llm` discovers it through the shared `lex-llm` provider contract and registers provider instances for routing. Provider gems implement:

- **`default_settings`** -- Connection defaults (base_url, region, API key env vars)
- **`model_allowed?(model_name)`** -- Provider-level model filtering
- **`Model::Info`** -- Real capabilities, context lengths, and parameter counts for each model

The routing layer only sees models the provider has already filtered and annotated.

### Multi-Instance Providers

Local and fleet providers (Ollama, vLLM, MLX) support multiple named instances:

```json
{
  "ollama": {
    "enabled": true,
    "instances": {
      "macbook":    { "base_url": "http://localhost:11434" },
      "gpu_server": { "base_url": "http://gpu-server:11434" }
    }
  }
}
```

Discovery scans all instances in parallel, enriches models with `/api/show` metadata, and generates per-instance routing rules. Each instance appears independently in the routing table so the router can target the exact hardware.

### Capability-Aware Routing

Routing rules and auto-generated rules carry `model_capabilities`, `context_length`, and `parameter_count` from provider-supplied `Model::Info`. The router uses these to match capability requirements (e.g., `thinking`, `vision`, `tools`) without a static lookup table.

### Generic Dispatch

`Call::Dispatch.call` accepts a `capability:` parameter (`:chat`, `:stream`, `:embed`) and routes to the registered `lex-llm-*` adapter. This replaces the old provider-specific dispatch paths.

### Memory Gate

Discovery checks available system memory (macOS `vm_stat`/`sysctl`, Linux `/proc/meminfo`) before routing to local models. Models that exceed available RAM minus `discovery.memory_floor_mb` are silently skipped.

### Credential Resolution

All credential fields support the universal `vault://` and `env://` URI schemes provided by `legion-settings`. Use array values for fallback chains:

```json
{
  "bedrock": {
    "enabled": true,
    "api_key": ["vault://secret/data/llm/bedrock#access_key", "env://AWS_ACCESS_KEY_ID"],
    "secret_key": ["vault://secret/data/llm/bedrock#secret_key", "env://AWS_SECRET_ACCESS_KEY"],
    "bearer_token": ["vault://secret/data/llm/bedrock#bearer_token", "env://AWS_BEARER_TOKEN"],
    "region": "us-east-2"
  }
}
```

By the time `Legion::LLM.start` runs, all `vault://` and `env://` references have already been resolved to plain strings by `Legion::Settings.resolve_secrets!` (called in the boot sequence after `Legion::Crypt.start`). The `env://` scheme works even when Vault is not connected.

### Auto-Detection

If no `default_model` or `default_provider` is set, legion-llm auto-detects from the first enabled provider. The detection order and default models are defined by each `lex-llm-*` provider extension's `default_settings`.

## Core API

### Lifecycle

```ruby
Legion::LLM.start       # Configure providers, warm discovery caches, set defaults, ping provider
Legion::LLM.shutdown     # Mark disconnected, clean up
Legion::LLM.started?     # -> Boolean
Legion::LLM.settings     # -> Hash (current LLM settings)
```

### One-Shot Ask

`Legion::LLM.ask` is a convenience method for single-turn requests. It routes daemon-first via the LegionIO REST API when configured, otherwise it uses the native provider router:

```ruby
# Synchronous response
result = Legion::LLM.ask(message: "What is the capital of France?")
puts(result[:response] || result[:content])

# Daemon immediate/created responses return the daemon body hash.
# Native direct routing and async poll completion return:
#   { status: :done, response: "...", meta: { ... } }
# HTTP 403 raises DaemonDeniedError; HTTP 429 raises DaemonRateLimitedError.
```

Configure daemon routing under `llm.daemon`:

```json
{
  "llm": {
    "daemon": {
      "enabled": true,
      "url": "http://127.0.0.1:4567"
    }
  }
}
```

Answer caching runs after the executing Router attempt projects its Canonical input.
Only complete synchronous text responses without tools are eligible, at temperature zero
with caching enabled. The key includes that lane's provider, model, authoritative
revision (or exact instance when unknown), and projected inputs. Replay retains
producer usage separately and records no new callable invocation. Response audit
`effective_input` exposes per-attempt material, field byte digests and observed
callable outcomes. Transport submission and provider consumption remain unknown
unless established by the executing transport. `execution_policy` reports the
resolved Router attempt limit separately from physical submissions.

Large async responses that overflow the cache spool to disk under
`llm.prompt_caching.response_cache.spool_dir` (default:
`~/.legionio/data/spool/llm_responses`).

### Chat

`Legion::LLM.chat` executes request-shaped calls through native provider dispatch. Provide `message:` or `messages:` so the request can be routed through the Inference pipeline.

```ruby
# Immediate execution through the request path
result = Legion::LLM.chat(message: "What is the capital of France?")
puts result.message.fetch(:content)

# Explicit multi-message request
result = Legion::LLM.chat(
  messages: [
    { role: :user, content: "Summarize the meeting notes" },
    { role: :assistant, content: "Notes received." },
    { role: :user, content: "Now produce the summary" }
  ]
)

```

### Embeddings

```ruby
embedding = Legion::LLM.embed("some text to embed")
embedding[:vector]  # -> Array of numbers
embedding[:embedding_provenance][:space_id]  # -> Stable identity for comparison

# Specific model
embedding = Legion::LLM.embed("text", model: "text-embedding-3-small")
```

`Legion::LLM.can_embed?` shares the embedding call's request builder and checks
live Router eligibility, including model policy, capabilities, instance
availability, and enabled weights. It does not dispatch,
consume an attempt, or log a rejection when no embedding lane is eligible.
Optional consumers such as Gaia/Apollo can skip embeddings in that case.
This check does not reserve a lane: explicit embedding calls still route and
enforce the current policy independently.

Fresh, batch, and cached Ruby results include `embedding_provenance` with the
routed provider/model, selected instance, authoritative model revision when
available, actual dimensions, document/query prefix pair, normalization, task,
and `space_id`. Document and query tasks share a space when their prefix policy
matches. Instances share a space only when they publish matching revision
evidence; unknown revisions remain isolated by instance. Persist this provenance
with vectors and compare only compatible spaces.

The `/v1/embeddings` response body, routing headers, and prompt audit identify the
selected model that generated the vectors. An incoming auto-routing alias such as
`legionio` does not replace that model attribution, for either single inputs or batches.

The embedding path validates every vector and chunk before returning a result.
Malformed output is retried through the existing Router policy rather than
silently dropping chunks. Legacy cache entries without provenance and entries
with incompatible provenance or invalid vectors are regenerated.

Embedding metering counts served request workload on both cache misses and cache
hits. A cache hit preserves the cached input-token count in `input_tokens` and
`total_tokens`, while emitting `cache_hit: true`, `output_tokens: 0`, and
`cost_usd: 0`. Ledger can use those tokens to calculate counterfactual spend and
framework savings without charging for another provider execution. Missing
provider usage remains zero; embedding dimensions are not counted as output tokens.

### Tool Use

To find an exact model or lane for Plexus, call `legion_list_llm_offerings` with
`chat_eligible: true`. The list reflects policy and availability at lookup time.
The router checks the actual prompt and tools again at dispatch.

Tool discovery and selection reuse framework registry views within each inference request. MCP client discovery invalidates the view because it can publish new or updated tools, even before reporting a discovery failure. Native injection then reads a fresh view on the same request. New requests also read fresh registry state. Inventory-listing tools and execution-time override lookups query the live registry. Selection order, trigger limits, sticky behavior, and tool execution ownership are preserved.

For registry tools, use Legion MCP 0.9.9 or later. The executor reserves short
literal names and assigns a distinct provider name to each longer or conflicting
registration before selecting tools. Deferred requests accept the registered
name or its advertised alias. Use the exact tool name from the current request.
Remote tools retain their original name and server through dispatch. Removing or
reassigning the registration stops the stale call.


Define tools as native tool definitions or registered Legion tool classes. The inference executor forwards tool definitions to native providers and dispatches tool calls through `Inference::ToolDispatcher`:

```ruby
response = Legion::LLM.chat(
  message: "What's the weather in Minneapolis?",
  tools: [
    {
      name: "weather_lookup",
      description: "Look up current weather for a location",
      parameters: {
        type: "object",
        properties: {
          location: { type: "string" },
          units: { type: "string", enum: %w[celsius fahrenheit] }
        },
        required: ["location"]
      }
    }
  ]
)
```

### Structured Output

Use structured output with a JSON schema:

```ruby
result = Legion::LLM.structured(
  messages: [{ role: :user, content: "Analyze: 'I love this product!'" }],
  schema: {
    type: "object",
    properties: {
      sentiment: { type: "string", enum: %w[positive negative neutral] },
      confidence: { type: "number" },
      reasoning: { type: "string" }
    },
    required: %w[sentiment confidence reasoning]
  }
)
```

## Types

v0.8.0 introduces first-class immutable value types implemented as `Data.define` structs. These replace plain hashes throughout the pipeline, API translators, audit, and metering flows.

| Type | Module | Purpose |
|------|--------|---------|
| `Message` | `Legion::LLM::Types::Message` | Conversation message with role, content, tool_calls, token counts |
| `ToolCall` | `Legion::LLM::Types::ToolCall` | Tool invocation with name, arguments, status, duration, result |
| `ContentBlock` | `Legion::LLM::Types::ContentBlock` | Typed content block (text, thinking, tool_use, tool_result) with cache_control |
| `Chunk` | `Legion::LLM::Types::Chunk` | Streaming delta (content, thinking, tool_call, done) |

Each type provides factory methods (`build`, `from_hash`, `text`, `tool_use`, etc.) and serialization helpers (`to_provider_hash`, `to_audit_hash`). All types are immutable after construction.

## Module Structure

```
Legion::LLM (lib/legion/llm.rb)          # Thin facade — delegates to Inference, Call, Discovery
├── Errors                               # Typed error hierarchy (LLMError base + subtypes, retryable?)
├── Types                                # Immutable Data.define structs
│   ├── Message      # role, content, tool_calls, tokens, conversation_id, task_id
│   ├── ToolCall     # name, arguments, source, status, duration_ms, result
│   ├── ContentBlock # type, text, data, tool_use/result fields, cache_control
│   └── Chunk        # Streaming delta: content_delta / thinking_delta / tool_call_delta / done
├── Config                               # Settings and defaults
│   └── Settings     # Default config, provider settings, routing defaults, API auth defaults
├── Call                                 # Native provider call layer
│   ├── Providers        # Provider configuration, auto-detect, verify
│   ├── Registry         # Thread-safe lex-* provider extension registry
│   ├── Dispatch         # Native provider dispatch to registered lex-* extensions
│   ├── Embeddings       # generate, generate_batch, default_model, fallback chain
│   ├── StructuredOutput # JSON schema enforcement with native response_format and prompt fallback
│   ├── DaemonClient     # HTTP routing to LegionIO daemon with 30s health cache
│   ├── ClaudeConfigLoader # Import Claude CLI config from ~/.claude/settings.json
│   └── CodexConfigLoader  # Import OpenAI bearer token from ~/.codex/auth.json
├── Context                              # Prompt and conversation context management
│   ├── Compressor   # Deterministic prompt compression (3 levels, code-block-aware)
│   └── Curator      # Async conversation curation: strip thinking, distill tools, fold resolved exchanges
├── Discovery                            # Runtime introspection
│   ├── Ollama       # Queries Ollama /api/tags for pulled models (TTL-cached)
│   ├── Vllm         # Queries vLLM /v1/models and /health for model/context discovery
│   └── System       # Queries OS memory: macOS (vm_stat/sysctl), Linux (/proc/meminfo)
├── Quality                              # Response quality evaluation
│   ├── Checker      # Quality heuristics (empty, too_short, repetition, json_parse) + pluggable
│   ├── ShadowEval   # Parallel shadow evaluation on cheaper models with sampling
│   └── Confidence/
│       ├── Score    # Immutable ConfidenceScore value object (score, band, source, signals)
│       └── Scorer   # Computes ConfidenceScore from logprobs, heuristics, or caller-provided value
├── Metering                             # Unified token/cost accounting and AMQP event emission
│   ├── Usage        # Immutable Usage struct (input_tokens, output_tokens, cache tokens)
│   ├── Pricing      # Model cost estimation with fuzzy matching
│   ├── Recorder     # Per-request in-memory cost accumulator
│   └── Tokens       # Thread-safe per-session token budget accumulator
├── Inference                            # Request and response pipeline
│   ├── Request      # Data.define struct for unified request representation
│   ├── Response     # Data.define struct for unified response representation
│   ├── Profile      # Selects pipeline steps for each caller type
│   ├── Tracing      # Distributed trace_id, span_id, exchange_id generation
│   ├── Timeline     # Ordered event recording with participant tracking
│   ├── Executor     # Profile-aware execution and call_stream
│   ├── Conversation # In-memory LRU (256 slots) + optional Sequel DB persistence
│   ├── Prompt       # Clean dispatch API: dispatch, request, summarize, extract, decide
│   ├── ToolDispatcher # Routes tool calls: MCP client / LEX runner / native tool execution
│   ├── AuditPublisher # Publishes audit events to llm.audit exchange
│   ├── EnrichmentInjector # Converts RAG/GAIA enrichments into system prompt
│   └── Steps/       # Pipeline steps, including human_turn and gaia_advisory
├── Router                               # Dynamic weighted routing engine
│   ├── Resolution   # Value object: tier, provider, model, rule name, metadata, compress_level
│   ├── Rule         # Routing rule: intent matching, schedule windows, constraints
│   ├── HealthTracker # Circuit breaker, latency rolling window, pluggable signal handlers
│   ├── EscalationChain # Ordered fallback resolution chain with max_attempts cap
│   ├── Arbitrage    # Cost-aware model selection when no rules match
│   └── Escalation/
│       └── History  # EscalationHistory mixin
├── Fleet                                # Fleet dispatch over AMQP; provider responders live in lex-llm-* gems
│   ├── Dispatcher   # Fleet RPC dispatch with routing key building, per-type timeouts
│   ├── TokenIssuer  # Request-side JWT minting for provider-owned responders
│   └── ReplyDispatcher # Correlation-based reply routing
├── API                                  # All external HTTP interfaces
│   ├── Auth         # Config-driven Bearer/x-api-key auth for /v1/ routes
│   ├── Native/
│   │   ├── Inference  # POST /api/llm/inference
│   │   ├── Chat       # POST /api/llm/chat
│   │   ├── Providers  # GET /api/llm/providers, GET /api/llm/providers/:name
│   │   ├── Models     # GET /api/llm/models, GET /api/llm/models/:id, GET /api/llm/providers/:name/models
│   │   └── Helpers    # Shared: parse_request_body, json_response, emit_sse_event
│   ├── OpenAI/
│   │   ├── ChatCompletions # POST /v1/chat/completions (streaming via data: [DONE])
│   │   ├── Models          # GET /v1/models, GET /v1/models/:id
│   │   └── Embeddings      # POST /v1/embeddings
│   ├── Anthropic/
│   │   └── Messages        # POST /v1/messages (streaming via message_start/stop events)
│   └── Translators/
│       ├── OpenAIRequest / OpenAIResponse
│       └── AnthropicRequest / AnthropicResponse
├── Audit                                # Prompt, tool, and skill audit event emission
├── Transport                            # Centralized AMQP exchange and non-fleet message definitions
│   ├── Message      # LLM base message: context propagation, LLM headers
│   ├── Exchanges/   # Fleet, Metering, Audit, Escalation
│   └── Messages/    # MeteringEvent, prompt/tool audit, escalation, and compatibility wrappers
├── Scheduling                           # Deferred execution
│   ├── Batch        # Non-urgent request batching with priority queue and auto-flush
│   └── OffPeak      # Peak-hour deferral
├── Tools                                # Tool call layer
│   ├── Confidence   # 4-tier degrading confidence storage
│   ├── Dispatcher   # Routes tool calls to MCP/LEX/native execution
│   ├── Interceptor  # Extensible pre-dispatch intercept registry
├── Hooks                                # Before/after chat interceptor registry
│   ├── RagGuard, ResponseGuard, BudgetGuard, Reflection
├── Cache                                # Application-level response caching
│   └── Response     # Async delivery via memcached with spool overflow at 8MB
├── Skills                               # Daemon-side skill execution subsystem
│   ├── Base, Registry, Steps::SkillInjector
└── Helper           # Extension helper mixin (llm_chat, llm_embed, llm_session, compress:)
```

## Usage in Extensions

Any LEX extension can use LLM capabilities. The gem provides helper methods that are auto-loaded when legion-llm is present.

### Basic Extension Usage

```ruby
module Legion::Extensions::MyLex::Runners
  module Analyzer
    def analyze(text:, **_opts)
      response = Legion::LLM.chat(message: text, system: 'Analyze the supplied text.')
      { analysis: response.message.fetch(:content) }
    end
  end
end
```

### Declaring LLM as Required

Extensions that cannot function without LLM should declare the dependency. Legion will skip loading the extension if LLM is not available:

```ruby
module Legion::Extensions::MyLex
  def self.llm_required?
    true
  end
end
```

### Helper Methods

Include the LLM helper for convenience methods in any runner:

```ruby
# One-shot chat
result = llm_chat("Summarize this text", instructions: "Be concise")

# Chat with tools
result = llm_chat("Check the weather", tools: [WeatherLookup])

# With prompt compression (reduces input tokens for cost/speed)
result = llm_chat("Summarize the data", instructions: "Be concise", compress: 2)

# Embeddings
embedding = llm_embed("some text to embed")

```

### Inference Pipeline

`Legion::LLM.chat` calls that include `message:` or `messages:` flow through `Legion::LLM::Inference`. The caller profile selects the steps for access control, classification, context retrieval, tool discovery, metering, billing, audit and GAIA guidance.

```ruby
# Request-shaped calls enter the pipeline
result = Legion::LLM.chat(message: "hello")

puts result.message.fetch(:content)
```

The pipeline accepts a `caller:` hash describing the request origin:

```ruby
Legion::LLM.chat(
  message: "hello",
  caller: { requested_by: { identity: "user@example.com", type: :human, credential: :jwt } }
)
```

System callers (type: `:system`) derive the `:system` profile, which skips governance steps to prevent recursion.

### How the proxy uses GAIA

Native inference, OpenAI Chat Completions and Responses, and Anthropic Messages
use the same check after translation. The server must resolve a human principal,
and the current text must match the final canonical user message. Client metadata
cannot establish identity. Regenerations, history, tool results and internal helper calls do not
count as new human input. The server keeps conversation history separate for
different principals even when clients reuse the same conversation ID.

For reliable retries, send the same idempotency key for the same submission and
a fresh key for the next one. Without a submission ID or a verified reply
reference, a replayed transcript needs one new user message after the last
assistant reply in that principal's in-memory history. The proxy skips learning
from ambiguous replays, including transcripts it cannot match after a restart.
When a new submission carries its own ID after a restart, a compatible GAIA
can request one earlier human message from the same replay. The proxy offers
only the immediately preceding question for independent verification against
GAIA's retained proof. This fallback requires an empty local journal and
excludes assistant answers, tools and deleted conversations. The earlier
question cannot earn a new observation.
The same eligibility rules apply to current and earlier messages. Worker
names, sidechains, refusal fields, commentary and user reasoning fragments
exclude a row from learning without changing what the client sends to the
model.
For example, a client resuming a long conversation can send
`Idempotency-Key: submission-42` on the new question and reuse that value on
its network retry. A session identifier alone applies to the whole conversation.
The proxy verifies the original text before stripping a leading
`<system-reminder>…</system-reminder>` from GAIA's view. A reminder by itself
cannot establish a human submission. Provider input and replay signatures
keep their original content.

When the owner, conversation, submission ID and original user message match,
the executor omits the earlier attempt's prompt and generated rows from the
provider's history. The stored transcript stays intact. Identical wording
under a fresh ID still represents a new question. On a retry after confirmed
delivery, GAIA can reauthorize the same standing profile without making a
second observation, issuing another turn suggestion or crediting a second
delivery.

Look for `[llm][human_turn] action=admission` at the logger's `ANY` level to
see the result, reason, elapsed time and number of prior messages offered.
`reason=unverified_occurrence` means no independent submission or matching
answer established that the input was new. `[llm][gaia] action=projection`
reports the actual profile and guidance on each provider submission.
The exchange ID links these events. Delivery still requires a successful write.

For structured inference, `Legion::LLM.structured(..., include_metadata: true)`
adds a `metadata` hash for the terminal inference response. It includes
`request_id`, `conversation_id`, `routing`, `stop` and `tokens`. A truncated
reply retains the stop reason and available usage without returning partial
content. Omitting the option keeps the existing result shape.

With a compatible GAIA running, the proxy can use selected guidance on eligible
turns. It checks the guidance again before dispatch and before reporting
delivery. Ordinary inference still works without GAIA or a resolved human
principal.

The proxy keeps guidance out of response metadata. It skips Apollo writeback
for guided responses and subsequent turns that inherit their history.
Principal-specific history still supports in-memory curation, compaction
and eviction. The proxy keeps this history out of public archives and excludes
conversation archives from general retrieval for these callers.

For JSON and streaming responses, the proxy reports applied guidance only after
the Rack server confirms a successful write of a completed assistant reply.
Interrupted streams, tool-only replies and servers without a
`rack.response_finished` callback produce no delivery receipt. Native replies
include a `response_id` in the JSON payload or final stream event.

For ordinary guidance, the existing completion callback also makes the
confirmed plain answer available to a compatible GAIA for a single comparison.
The reader expires after delivery. It never scans conversation history.
Interrupted, deleted, mismatched or narrated responses cannot supply plain
comparison evidence. A second Rack completion cannot discard earlier progress.

After a restart the client may supply the previous rendering with a matching
reply ID. The host can check one bounded assistant answer against its own
delivery receipt. It must validate the complete rendering before treating
the new words as a copy. This comparison does not restore assistant dialogue.

For plain text, GAIA can suggest one approved line, such as a clarification,
milestone or change in behavior. The model may omit it. The proxy leaves the answer intact and
credits the suggestion only if the exact wording appears on its own final line
in both the provider answer and the delivered reply. This works across stream
chunks. The receipt identifies the matching adjustment by ID. Structured
requests and older GAIA versions skip these optional suggestions.

A preference conflict check uses the verified owner, conversation and current
applied guidance. It can report a measured output length or a successfully
parsed JSON format. A conflict adds a warning and a confidence value. The
check never triggers a second provider call or confirms delivery.

Client request IDs keep their ordinary wire behavior when GAIA is unavailable
or declines a turn. An admitted human turn can use a separate reply ID for
feedback. Native inference always retains the original request ID alongside
its response ID.

The input budget includes the injected system prompt. Each provider submission
rechecks the final messages, tool definitions and output reservation against
the selected context limit. Use `tool_choice: { mode: :none }` to omit optional
tools. The same setting works on the native inference endpoint.

### Which GAIA guidance belongs to this turn?

GAIA provides two types of context. A standing profile goes into the system
prompt. When the partner bond qualifies, `|gaia:active|` marks this section.
It can describe how the person works with GAIA in LegionIO and
include supported long-term preferences. Current task advice goes into a
separate canonical text block on a copy of the admitted user message at
dispatch. The original user text and tool transcript stay unchanged.

For example, a preference for short answers can stay in the profile across
a conversation. A request to compare rollback options can add a check to
that one turn. The next question about an unrelated subject does not
receive a new rollback instruction.

The proxy binds that block to the original prompt and a verified delivery.
On a full replay, a still-authorized note can appear at the same historical
position. A delta with a current scoped GAIA selection can retain a note
on a plain question and answer restored from local history. An echoed
transcript must match the latest confirmed exchanges in order. A retry
rechecks the original parent and skips its own earlier attempts. These notes
affect only the messages sent to the provider. Delta ingestion is unchanged,
and replay earns no second credit. A pending client tool handoff must
match the corresponding request, tool calls and results before it can
continue the original work. A suggested check for the current answer can
remain on the original user block through these pending rounds. It expires
when the answer finishes. Replayed notes never create human observations,
tool calls or replies. A one-time prompt to ask a question is excluded from
historical replay.

If Curator removes or rewrites the original turn, the proxy drops the linked
note. An ambiguous replay, deleted turn or withdrawn source cannot supply the
note. For a delta client that omits the turn, the proxy does not promote its
note into a system-level conversation summary. Conversation bindings are
in memory. A restart can restore GAIA's supported facts without restoring
an old provider transcript.

Keeping variable advice after the stable prefix helps prompt caching.
Provider, model, prior context, tool definitions and rewritten history still
affect prefix reuse. The router counts the rendered guidance against the
input budget before provider dispatch.

### Provider usage and retries

The client receives the terminal provider's usage. Prompt audits and metering
include each actual submission in `context_accounting.usage_by_submission`.
`reported_usage` adds the available measurements across the execution and
`usage_complete` indicates whether every submission reported input and output.
The top-level token counts cover the responding provider, instance and model.
A mixed-provider request has no single-provider cost. A combined estimate is
available in the accounting context only when every submission is priced.

### Ruby chat streaming

Pass a block to receive each canonical chunk and keep the terminal response.
An explicit `stream: true` also selects streaming when the caller only needs
the final reply. An automatic model leaves explicit provider, instance and tier
constraints in place.

```ruby
require 'legion/llm/api/stream_assembler'

reply = llm_chat(message: "Summarize the report", max_tokens: 256) do |chunk|
  print Legion::LLM::API::StreamAssembler::ChunkAdapter.delta_text(chunk.delta) if chunk.text_delta?
end
summary = reply.message.fetch(:content)
```

Embedding requests validate input before contacting the provider. A valid
binary-tagged UTF-8 string is read as UTF-8 without changing the caller's
string. The selected offering's supported vector widths apply to both fresh
results and cache hits. Both embedding routes accept an optional positive
`dimensions` value and keep duplicate batch items in their original positions.
Supply `input` as a nonempty string or an array of nonempty strings. This
implementation is text-only. Token ID arrays and mixed or malformed batches
return HTTP 400 before dispatch. The default `encoding_format` is `float`.
For `base64`, decode little-endian float32 words. Versions before 0.16.76
encoded those words in big-endian order.
Omitting `model` selects an eligible embedding provider independently from
the chat default. An explicit model is honored unless overridden by
`X-Legion-Model`. The provider, instance, tier and attempt headers also apply.

A server tool result belongs to a particular execution. A matching name or
an ID from another round cannot supply a missing result. The proxy rejects
ambiguous IDs in one provider round. Interrupted or incomplete replies do
not authorize a tool handoff.

Deleting a conversation item hides it from subsequent item reads and provider
history. Internal reconciliation retains its deletion marker. After deletion,
explicit item references and requests for the closed conversation return 404
across Chat, Responses, Messages and native inference in the same owner scope
while the in-process record is retained. Repeating a deletion is idempotent.
Responses accepts a conversation ID as a string or as an object with an
`id` field. Replay recognition excludes deleted exchanges and checks the
latest reply after regeneration.

Messages streams close each thinking block with its signature before emitting
the next block. A published tool call that cannot finish ends with a protocol
error. After a completed tool, the proxy can deliver the remaining assistant
text when the provider confirms the same terminal and exact text prefix.

HTTP embeddings report one aggregate token count, including for duplicate
inputs or a batch split into chunks. If the provider omits usage, the response
uses zero for compatibility and its accounting record marks usage incomplete.
Ruby `embed` and `embed_batch` return their usual hash or ordered array. Both
methods and their `llm_embed` and `llm_embed_batch` helpers accept a block
that receives the measured total, or `nil` when the count is unknown.

For a tool-free request, use `tool_choice: { mode: :none }`. The request skips
trigger matching and sticky runner selection. It emits no names for those
steps and leaves prior runner selections on their existing expiry schedule.
A provider that still requests an action cannot trigger a tool, a retry or
a follow-up submission. An explicit named tool remains distinct from a requirement to
use any tool. Ruby `schema:` requests keep their public shape and use the
same provider payload and input budget as an HTTP JSON schema.

Chat Completions preserves system and developer instructions in order.
A streamed reply earns delivery credit only when its final assistant text
matches the provider response and the transport finishes successfully.
A completed server-tool transcript can also match the original scoped turn
by exact signature. Failed writes and edited transcripts cannot establish
that match.

`Legion::LLM.structured` returns `valid: false` and `data: nil` for an
interrupted, filtered or failed provider reply, even if it contains valid
JSON. The same rule applies to the corrective response after a parse error.

Client requests use Apollo’s global knowledge scope. A login identifier or
conversation tag does not authorize a private database lookup. Existing
process-bound retrieval remains available to internal work. GAIA guidance
and scoped conversation state remain separate from general retrieval.

Both Responses registrations accept a returned `function_call` item and its
matching `function_call_output`. Replay each output with the original
`call_id`. A replayed server result remains part of the history.

The compatibility routes accept the same inline image forms as the current
Chat and Messages APIs. Media and tool-result turns stay outside human
observations. A later standalone user question remains eligible.

Call `legion_list_all_tools` with `{"extension":"*"}` or omit `extension` to
include every registered extension. Both forms preserve full registry names
and respect the optional `deferred` filter.

### Routing and generation controls

Native inference, Chat Completions, Responses and Messages apply
`X-Legion-Provider`, `X-Legion-Instance`, `X-Legion-Model`, `X-Legion-Tier`
and `X-Legion-Max-Attempts` before selecting a provider. The last header sets
a positive attempt limit up to the configured maximum. Invalid headers and
unsatisfiable routing constraints return an HTTP error before streaming starts.

The native endpoint and `DaemonClient.inference` accept canonical
`thinking` options. For example, `{ enabled: false }` disables reasoning
when supported. A provider can treat `{ enabled: true, budget: 1024 }` as
a hint. Omitting the option leaves the existing policy in effect.
`include_thinking` controls response content separately.

The native endpoint keeps explicit provider, instance and model controls.
Headers override them individually. A body tier is a hint. Send
`X-Legion-Tier` to require a particular tier. Protocol body models on the compatibility
endpoints follow the configured body hint policy. The router reserves the
requested output budget and checks structured output support before dispatch.

Preferred context ranges use the caller’s input, including system instructions,
and the reserved output. The full prompt, including server guidance and tool
results, must still fit the selected model’s context window.

`Legion::LLM::Call::DaemonClient.inference` accepts `system:`, `tokens:`,
`generation:`, `stop:`, `stop_sequences:` and `response_format:`. Pass
`tool_choice: { mode: :none }` to disable tool injection. It also
forwards `max_tokens:`, `max_output_tokens:`, `max_completion_tokens:`,
`num_predict:`, `temperature:`, `top_p:`, `top_k:`, `seed:`,
`frequency_penalty:` and `presence_penalty:` when supplied. These options
leave the ordinary CLI request unchanged.

Daemon inference is non-streaming. Use `instance:`, `instance_id:` or
`provider_instance:` to select a specific instance. The `tier:` option is
a native body hint. A positive `maximum_attempts:` or `max_attempts:` sets
the standard attempt header, subject to the daemon’s limit. The client also
forwards `history_mode:`, `schema:` and `json_schema:`. An `idempotency_key:`
can identify a repeated human observation. Each request still runs through
normal dispatch and accounting. Conflicting instance or attempt options,
raw routing overrides and stream requests raise `ArgumentError`.

If the configured daemon requires a human credential, pass `bearer_token:`
to `DaemonClient.inference`. It goes directly to that daemon in the HTTP
Authorization header. Use HTTPS outside loopback. The option is unnecessary
for a local daemon with authentication disabled. Use the final
`response_id` as `in_reply_to:` on the next related human turn.

### Pending tool calls

Native inference and Chat Completions expose only pending client functions in
`tool_calls`. The function name and JSON argument string remain under
`function`. Native clients should check `requires_tool_result` and verify
`source: "client"` and `status: "pending"` on each call before executing a
declared function. Completed server work appears as transcript text in JSON replies
and as activity events on the native stream. A failed server tool remains
server-owned. Clients should never execute transcript entries.

Streaming uses the tool declarations for the active provider round. Only
confirmed client functions can start streaming arguments before execution
ownership is settled. Server calls wait for the executor's activity events.

### Prompt audit capture

Upgrade all Ledger consumers to a version that recognizes matching
`exchange_id` and `message_context.exchange_id` values before deploying
this producer. Older consumers can collapse separately executed requests
or reject their events when a client repeats an ID.

The proxy preserves each distinct HTTP client request ID in `request_id`,
`message_context.request_id` and the `x-legion-llm-request-id` header.
When a client uses its conversation ID as its request ID, the event fields
and header continue to carry the server exchange ID.

The server assigns an exchange ID before preflight. The prompt, usage,
tool and failure events carry it in both exchange fields. Fleet carries
it in the message context. Use that ID to reference a specific parent
execution. Provider retries and server tool rounds within the execution
share the same ID, as do redeliveries. A separate HTTP submission gets
its own ID even when it repeats a client tool result. Ruby callers without
an HTTP path keep their existing request references.

For a terminal failure, the audit and metering events distinguish a rejection
before dispatch (`status: rejected`, `provider_submitted: false`) from an
attempted execution (`status: failed`, `provider_submitted: true`). Rejected
input stays out of both events. The proxy omits unknown usage and preserves the
original API error. A successful retry follows the normal success path.

Ledger versions that store an error in a response row can still mark the
request as `responded` and default absent numeric fields to zero. Check the
response's `error` status before interpreting those fields as measured usage.

Prompt audit capture is a projection, not a replacement for inference history:

- `llm.compliance.audit_max_messages` retains the newest 20 messages by default.
- `llm.compliance.audit_max_binary_data_bytes` replaces individual binary values
  larger than 131,072 bytes with `binary_fingerprint` metadata: byte count,
  SHA256, MIME type, and original source type. These fingerprints are not
  reusable base64 image data.
- `transport.max_payload_bytes` also bounds the complete attributed prompt
  event and its encoded/encrypted body. Aggregate overflow removes remaining
  binary content first, fingerprints oversized message fields and bulky event
  fields, then omits oldest messages if necessary. Message roles and tool-result
  associations survive field compaction. Essential identifiers, routing, and
  usage remain; an envelope that still cannot fit is dropped and logged.

The emitted `capture` object reports `full` versus `projected` mode, message
counts, binary redaction counts/bytes, omitted-field count, and reasons.
`request_content_hash` identifies the full original semantic message history,
including media and tool state, independently of projection or generated
message IDs. The separate embedding/RAG content hash is unchanged.

The post-response timeline records `published`, `spooled`, `disabled`, or `dropped`.
`spooled` means transport retained the event for later delivery; it does not
claim broker acceptance or successful delivery.
The proxy publishes prompt audits for human requests without using model output
as evidence of a person's preferences. For other profiles, GAIA can observe the
local event even when transport is disabled or drops the event. Transport can
compact the payload further. Check the transmitted `capture` metadata for the
fields that reached the consumer.

### Routing

Each inference request has a router. It checks live provider availability,
policy, capabilities and the input and output budget before selecting a
provider instance and model. The router prefers eligible offerings in their
configured context range. It ranks by effective weight and uses the request
seed to break ties. A retry keeps the original constraints and skips targets
already tried.

#### Routing tiers

| Tier | Example target |
|------|----------------|
| `direct` | A directly configured provider instance |
| `local` | A model running on the local machine |
| `fleet` | A remote worker reached over AMQP |
| `cloud` | A managed inference service |
| `frontier` | A provider offering configured for the frontier tier |

#### Ruby constraints

An `intent:` hash describes the task. Use an explicit `tier:`, `provider:`,
`instance:` or `model:` to constrain selection. Automatic model selection
preserves the other constraints.

```ruby
reply = llm_chat("Summarize this report", tier: :local)
puts reply.message.fetch(:content)

reply = Legion::LLM.chat(
  message: "Translate this paragraph",
  provider: :openai,
  model: "auto",
  maximum_attempts: 2
)
puts reply.routing[:model]
```

For a multi-turn request, pass the ordered conversation to
`Legion::LLM.chat(messages: history)`. A routing rejection raises
`Legion::LLM::Errors::RoutingRejected` and exposes the reason through
`error.rejection.kind`.

#### Settings

Add routing configuration under the `llm` key:

```json
{
  "llm": {
    "routing": {
      "enabled": true,
      "default_intent": { "privacy": "normal", "capability": "moderate", "cost": "normal" },
      "tiers": {
        "local": { "provider": "ollama" },
        "fleet": {
          "queue": "llm.fleet",
          "routing_style": "shared_lane",
          "timeout_seconds": 30,
          "timeouts": { "embed": 10, "chat": 30, "generate": 30, "default": 30 }
        },
        "cloud": { "providers": ["bedrock", "azure", "gemini"] },
        "frontier": { "providers": ["anthropic", "openai"] }
      },
      "health": {
        "window_seconds": 300,
        "circuit_breaker": { "failure_threshold": 3, "cooldown_seconds": 60 },
        "latency_penalty_threshold_ms": 5000
      },
      "rules": [
        {
          "name": "privacy_local",
          "when": { "privacy": "strict" },
          "then": { "tier": "local", "provider": "ollama", "model": "llama3" },
          "priority": 100,
          "constraint": "never_cloud"
        },
        {
          "name": "reasoning_cloud",
          "when": { "capability": "reasoning" },
          "then": { "tier": "cloud", "provider": "bedrock", "model": "us.anthropic.claude-sonnet-4-6-v1" },
          "priority": 50,
          "cost_multiplier": 1.0
        },
        {
          "name": "anthropic_promo",
          "when": { "cost": "normal" },
          "then": { "tier": "cloud", "provider": "anthropic", "model": "claude-sonnet-4-6" },
          "priority": 60,
          "cost_multiplier": 0.5,
          "schedule": {
            "valid_from": "2026-03-15T00:00:00",
            "valid_until": "2026-03-29T23:59:59",
            "hours": ["00:00-06:00", "18:00-23:59"]
          },
          "note": "Double token promotion — off-peak hours only"
        }
      ]
    }
  }
}
```

#### Routing Rules

Each rule is a hash with:

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | String | Yes | Unique rule identifier |
| `when` | Hash | Yes | Intent conditions to match (`privacy`, `capability`, `cost`) |
| `then` | Hash | No | Target: `{ tier:, provider:, model: }` |
| `priority` | Integer | No (default 0) | Higher wins when multiple rules match |
| `constraint` | String | No | Hard constraint (e.g., `never_cloud`) |
| `fallback` | String | No | Fallback tier if primary is unavailable |
| `cost_multiplier` | Float | No (default 1.0) | Lower = cheaper = routing bonus |
| `schedule` | Hash | No | Time-based activation window |
| `note` | String | No | Human-readable note |

#### Health Tracking

The `HealthTracker` adjusts effective priorities at runtime based on provider health signals:

- **Circuit breaker**: After consecutive failures, a provider's circuit opens (penalty: -50) then transitions to half_open (penalty: -25) after a cooldown period
- **Latency penalty**: Rolling window tracks average latency; providers above threshold receive priority penalties
- **Pluggable signals**: Any LEX can feed custom signals (e.g., GPU utilization, budget tracking) via `register_handler`

```ruby
# Report signals (typically called by LEX extensions)
tracker = Legion::LLM::Router.health_tracker
tracker.report(provider: :anthropic, signal: :error, value: 1)
tracker.report(provider: :ollama, signal: :latency, value: 1200)

# Check state
tracker.circuit_state(:anthropic)  # -> :closed, :open, or :half_open
tracker.adjustment(:anthropic)     # -> Integer (priority offset)

# Add custom signal handler
tracker.register_handler(:gpu_utilization) { |data| ... }
```

The inference pipeline still checks provider availability, capabilities and
the request budget when optional routing rules are disabled.

#### Local Model Discovery

When the Ollama provider is enabled, legion-llm discovers which models are actually pulled and checks available system memory before routing to local models. When vLLM is enabled, legion-llm discovers `/v1/models`, records `max_model_len` as the model context window, and checks `/health` for provider availability. This prevents the router from selecting models that are not installed, unhealthy, or too large for the requested context.

Discovery uses lazy TTL-based caching (default: 60 seconds). At startup, caches are warmed and logged:

```
Ollama: 3 models available (llama3.1:8b, qwen2.5:32b, nomic-embed-text)
vLLM: 1 model available (qwen3.6-27b ctx=32000)
System: 65536 MB total, 42000 MB available
```

Configure under `discovery`:

```json
{
  "llm": {
    "discovery": {
      "enabled": true,
      "refresh_seconds": 60,
      "memory_floor_mb": 2048
    }
  }
}
```

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `enabled` | Boolean | `true` | Master switch for discovery checks |
| `refresh_seconds` | Integer | `60` | TTL for discovery caches |
| `memory_floor_mb` | Integer | `2048` | Minimum free MB to reserve for OS |

When a routing rule targets a local Ollama model that isn't pulled or won't fit in available memory (minus `memory_floor_mb`), the rule is silently skipped and the next best candidate is used. If discovery fails (Ollama not running, unknown OS), checks are bypassed permissively.

### Model Escalation

The router can retry an eligible request after a provider error. Inspect the
response routing data to see which model finished the request and the attempts
that preceded it.

```ruby
response = Legion::LLM.chat(message: "Generate a SQL query for user analytics")
puts response.message.fetch(:content)
puts response.routing[:model]
attempts = Array(response.routing[:route_attempts])
```

An exhausted route raises `Legion::LLM::Errors::RoutingRejected`.

Configure globally in settings:

```yaml
llm:
  routing:
    escalation:
      enabled: true
      max_attempts: 3
      quality_threshold: 50
```

### Prompt Compression

`Legion::LLM::Context::Compressor` strips low-signal words from prompts before sending to the API, reducing input token count and cost. Compression is deterministic (same input always produces the same output), preserving prompt caching compatibility.

#### Levels

| Level | Name | What It Removes |
|-------|------|-----------------|
| 0 | None | Nothing |
| 1 | Light | Articles (a, an, the), filler adverbs (just, very, really, basically, ...) |
| 2 | Moderate | + sentence connectives (however, moreover, furthermore, ...) |
| 3 | Aggressive | + low-signal words (also, then, please, note, that, ...) + whitespace normalization |

Code blocks (fenced and inline) are never modified. Negation words are never removed.

#### Usage

```ruby
# Direct API
text = Legion::LLM::Context::Compressor.compress("The very important system prompt", level: 2)

# Via llm_chat helper (compresses both message and instructions)
result = llm_chat("Analyze the data", instructions: "Be very concise", compress: 2)
```

#### Router Integration

Routing rules can specify `compress_level` in their target to auto-compress for cost-sensitive tiers:

```json
{
  "name": "cloud_compressed",
  "priority": 50,
  "when": { "capability": "chat" },
  "then": { "tier": "cloud", "provider": "bedrock", "model": "claude-sonnet-4-6", "compress_level": 2 }
}
```

### Building an LLM-Powered LEX

A complete example of a LEX extension that uses LLM for intelligent processing:

```ruby
# lib/legion/extensions/smart_alerts/runners/evaluate.rb
module Legion::Extensions::SmartAlerts::Runners
  module Evaluate
    def evaluate(alert_data:, **_opts)
      instructions = <<~PROMPT
        You are an alert triage system. Given alert data, determine:
        1. Severity (critical, warning, info)
        2. Whether it requires immediate human attention
        3. Suggested remediation steps
      PROMPT

      result = Legion::LLM.chat(message: Legion::JSON.dump(alert_data), system: instructions)

      {
        evaluation: result.message.fetch(:content),
        timestamp: Time.now.utc,
        model: result.routing[:model]
      }
    end
  end
end
```

## Backward Compatibility

v0.8.0 reorganizes modules extensively. All old constant names continue to work via `lib/legion/llm/compat.rb`, which uses `const_missing` to resolve old names to new locations and emits a deprecation warning on first access.

Key aliases:

| Old Name | New Name |
|----------|----------|
| `Legion::LLM::Pipeline` | `Legion::LLM::Inference` |
| `Legion::LLM::ConversationStore` | `Legion::LLM::Inference::Conversation` |
| `Legion::LLM::NativeDispatch` | `Legion::LLM::Call::Dispatch` |
| `Legion::LLM::ProviderRegistry` | `Legion::LLM::Call::Registry` |
| `Legion::LLM::CostEstimator` | `Legion::LLM::Metering::Pricing` |
| `Legion::LLM::CostTracker` | `Legion::LLM::Metering::Recorder` |
| `Legion::LLM::TokenTracker` | `Legion::LLM::Metering::Tokens` |
| `Legion::LLM::QualityChecker` | `Legion::LLM::Quality::Checker` |
| `Legion::LLM::Compressor` | `Legion::LLM::Context::Compressor` |
| `Legion::LLM::ResponseCache` | `Legion::LLM::Cache::Response` |
| `Legion::LLM::DaemonClient` | `Legion::LLM::Call::DaemonClient` |
| `Legion::LLM::ShadowEval` | `Legion::LLM::Quality::ShadowEval` |

No code changes are needed in consumers immediately. The aliases will be maintained for at least one major version.

## Providers

| Provider | Config Key | Credential Source | Notes |
|----------|-----------|-------------------|-------|
| AWS Bedrock | `bedrock` | `vault://`, `env://`, or direct | Default region: us-east-2, SigV4 or Bearer Token auth |
| Anthropic | `anthropic` | `vault://`, `env://`, or direct | Direct API access |
| OpenAI | `openai` | `vault://`, `env://`, or direct | GPT models |
| Google Gemini | `gemini` | `vault://`, `env://`, or direct | Gemini models |
| Azure AI | `azure` | `vault://`, `env://`, or direct | Azure OpenAI endpoint; `api_base` + `api_key` or `auth_token` |
| Ollama | `ollama` | Local, no credentials needed | Local inference and embeddings |
| vLLM | `vllm` | Optional API key | OpenAI-compatible local/fleet inference with `/health` and `/v1/models` discovery |
| MLX | `mlx` | Optional API key | Local Apple Silicon inference through lex-llm provider adapters |

`env://NAME` credential placeholders resolve at provider configuration time, including array fallbacks such as `["env://OPENAI_API_KEY", "env://CODEX_API_KEY"]`. Unresolved placeholders do not auto-enable hosted providers.

## Integration with LegionIO

legion-llm follows the standard core gem lifecycle:

```
Legion::Service#initialize
  ...
  setup_data           # Legion::Data
  setup_llm            # Legion::LLM  <-- here
  setup_supervision    # Legion::Supervision
  load_extensions      # LEX extensions (can use LLM if available)
```

LegionIO hosts these routes through `mount_library_routes('llm', Routes::Llm, 'Legion::LLM::Routes')`. The route modules remain owned by `legion-llm`; LegionIO no longer registers provider gateway fallback routes when the library is available.

- **Service**: `setup_llm` called between data and supervision in startup sequence
- **Extensions**: `llm_required?` method on extension module, checked at load time
- **Helpers**: `Legion::Extensions::Helpers::LLM` auto-loaded when gem is present
- **Readiness**: Registers as `:llm` in `Legion::Readiness`
- **Shutdown**: `Legion::LLM.shutdown` called during service shutdown (reverse order)

## Development

```bash
git clone https://github.com/LegionIO/legion-llm.git
cd legion-llm
bundle install
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
```

### Running Tests

Tests run against real `Legion::Logging` and `Legion::Settings` implementations (hard dependencies, never stubbed). Each test resets settings to defaults via `before(:each)`. No full LegionIO stack required.

```bash
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop -A
```

## Dependencies

| Gem | Purpose |
|-----|---------|
| `concurrent-ruby` | Thread-safe primitives for routing and fleet coordination |
| `faraday` | HTTP client for provider and API calls |
| `legion-cache` | Shared and local cache integration |
| `legion-json` | Legion JSON serialization |
| `legion-logging` | Logging |
| `legion-settings` | Configuration defaults and file overrides |
| `legion-transport` (>= 1.4.31) | Encoded-payload validation and AMQP transport for fleet dispatch, metering, and audit |
| `lex-knowledge` | Optional knowledge chunking integration when loaded |
| `lex-llm` (>= 0.8.14) | Shared Canonical types, immutable `Routing::RequestRequirements`, Inventory/Selection contracts, canonical fleet controls, and streaming terminal preservation |
| Poppler (`pdftotext`) | PDF text extraction support; install the host package separately |
| `tzinfo` (>= 2.0) | IANA timezone conversion for schedule windows |

Publish `lex-llm` 0.8.14 or later before releasing this version of `legion-llm`.
CI and security checks use the same immutable `lex-llm` commit. For local
development, Bundler can use the sibling `../extensions-ai/lex-llm` checkout.
Packaged installs resolve the gemspec dependency from RubyGems.

## License

Apache-2.0
