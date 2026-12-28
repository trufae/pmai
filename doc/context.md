# Context strategies

`/set ctx.strategy` shows the current strategy. **`adaptive` is the default** for
new agents, requests and REPL sessions, and for agent configurations that omit
`context`. An explicitly saved strategy still takes precedence.

```text
/set ctx.strategy
/set ctx.strategy smart
/set ctx.strategy cache
/set ctx.strategy size
/set ctx.strategy tools
/set ctx.strategy adaptive
/set ctx.strategy rolling
/set ctx.strategy inline
/set ctx.strategy tool-loop
/set ctx.strategy tool-loop-summary
/reset ctx.strategy
```

The configuration key is the agent's `context`, for example `"context": "adaptive"`.
`/reset ctx.strategy` restores `adaptive`. Context strategy is independent of the
model's reasoning effort and of the durable compaction threshold.

## Indexed source recall

On a small model window, try these settings with the context tools enabled.

```text
/set ctx.window 16k
/set ctx.sources indexed
```

The default is `off`. The setting is independent of `ctx.strategy`. Use
`/reset ctx.sources` to restore the default. In an agent configuration, the
equivalent option is `"indexedSources": true` inside `options`. The agent needs
`context_recall` enabled to receive searchable excerpts.

A normal large `files_read` or `web_fetch` returns a preview and a source ID.
The agent can search the whole snapshot in one call, then follow the
identifiers in the results to their definitions.

```json
{"source_id":"…","queries":["loadProfile","resolveDefaults"]}
```

Pass up to eight search strings. With just `queries`, the tool searches the four
most recent sources for exact matches in one call. With a specific ID,
if a phrase has no literal match, sources up to 2 MB also support ranked
keyword search using the local sparse vector index. Hits show one-based line
numbers in the decoded text and zero-based character offsets. Omit the
queries and pass `offset` and `limit` to read a continuous excerpt. These
character offsets differ from the UTF-8 byte offsets used by `web_fetch` and
`files_read`. For complete enumeration use explicit pages or line ranges.
A ranked or limited result cannot establish that all matches were found.

Other large tool outputs, including explicit file ranges, grep and command
results, can appear as excerpts with a saved message `id`. Use that `id`
instead of `source_id` with `queries` to search the retained output. The
original result stays in chat history. Recall never repeats the command.
A batch shares a model-view allowance. If the estimated prompt still exceeds
its input allowance after reduction, pmai reports a context error. Token
counts are estimates and a provider may enforce a different limit.

Full source snapshots stay in memory, separate from the persistent project
`/vdb` index. Each runtime retains up to 32 snapshots totaling 32 MB of source
text, plus one active sparse index. Eviction or a restart can require a new
read. Recall requires the originating result in the current conversation.
File changes or a change to the workspace access policy invalidate the handle.
A child given a web snapshot ID can still use the existing `web_fetch`
paging interface subject to its own tool permissions.

### Comparing models

After `make repl-build`, run `python3 test/bench/indexed-sources.py --live`
to compare off and indexed at 16K and 32K. This opt-in benchmark calls the
configured provider with synthetic data and may incur charges. It uses
isolated state and a limited tool list. Compare answers and citations first,
then inspect peak input, total input, cached tokens, tool calls and rolling
projections. The code task should find lines 882, 1128 and 704, 7 attempts,
813 ms base and 2091 ms effective delay. The ferry task should use Quill803
and Hazel115 to compute (29 − 6 − 5) / 3 = 6 tandems.

## Comparison

| Strategy | Good | Bad | Use it when |
| --- | --- | --- | --- |
| `smart` | Uses the prepared request's window budget, including runtime instructions, schemas and reply reserve. Keeps every user message, pins, active instructions and the newest complete exchange exact. Reuses a disposable brief; original history stays available. | Older assistant/tool evidence can still lose details in a summary. Reductions add latency and model usage. A growing user history or one huge protected result can still fill the window. | Preserving every user message verbatim is important. |
| `cache` | Preserves the retained prefix. Can discard dispensable suffix messages without rewriting that prefix. No summary-model calls unless durable compaction is enabled separately. | Does not automatically discard substantive evidence. Context can keep growing. Cache hits depend on the provider and cached input still occupies the window. | Short sessions, exact replay, or workloads where provider cache reuse is particularly valuable. |
| `size` | Replaces old file-read bodies with read-again references without a model call. Keeps current-task reads intact. | Rewrites older messages, reducing eligible cache reuse from that point. Does not bound one long task or remove large shell/search output, tool arguments or prose. Files may need rereading. | Many separate coding tasks with large reads from previous tasks. |
| `tools` | Summarizes only large, already-consumed successful tool results. Keeps user/assistant prose and call arguments intact; saved results stay whole. | Can add frequent summary calls and change the cached prefix. Small results, errors, prose and arguments still accumulate. Summaries may omit exact values or code. | Tool output dominates and preserving conversation prose is important. |
| `adaptive` (default) | Keeps small requests whole, prepares briefs ahead of pressure on supported tool loops, and falls back to bounded excerpts. | Older evidence can need recall. Background briefs use additional input and output tokens. | General coding and long mixed tool conversations. |
| `rolling` | Always uses bounded excerpts when reducing context. Rebuilds the view from saved history after restart without model calls. | Excerpts can omit details and relationships between older events. | Small or local models, and interactive work where a separate summary call would delay the next reply. |
| `inline` | Asks the acting model for a running summary in the same response as the answer. | The summary uses reply tokens and may lose older details. The answer's text is buffered while the reply is checked. | Keeping the next request as small as possible with a model that reliably follows the summary format. |
| `tool-loop` | Reduces tool-capable requests early using excerpts. Carries the final answer forward and archives completed tool exchanges. | Excerpts favor recent evidence. Follow-up questions may need an exact recall. | Testing smaller tool-loop requests without summary-model calls. |
| `tool-loop-summary` | Uses a model brief to retain task-relevant evidence inside the loop. Carries the final answer and a private handoff forward. | Briefs spend additional tokens and can add latency. Final answer text is buffered once tools have run. | Testing whether semantic summaries reduce repeated tool work or preserve better follow-up context. |

## Smart: preserve evidence until there is pressure

Smart uses the model window configured with `/set ctx.window`, a limit learned
from a provider context-limit error, or the exact model's advertised catalog
window. A configured cap can lower a catalog window; it cannot enlarge one. A provider
rejection can tighten the cap further. Model listings populate the runtime's window cache.
If the window is still unknown when a request reaches the fallback trigger,
the runtime attempts catalog discovery once per connection before reducing.
Small requests do not wait for discovery; failed or empty automatic discovery
is remembered until an explicit listing refreshes it. Replacing or removing a
connection clears its limits, and an older in-flight catalog cannot repopulate
the replacement's cache. Before deciding to reduce,
the runtime assembles the request with its runtime instructions and tool
schemas. It reserves reply space and a safety margin:

- Reply reserve: `maxOutputTokens`, or `min(4096, window / 4)` when unset.
- Safety margin: `min(1024, window / 16)`.
- Trigger: 75% of the remaining input budget.
- Recent evidence: a quarter of the trigger, capped at 8,000 estimated tokens.

For example, a 32,768-token window with a 4,096-token reply reserve has a
27,648-token input budget. Reduction starts at about 20,736 estimated tokens,
with about 5,184 recent tokens retained. A 131,072-token window uses a much
later trigger, about 94,464 tokens, instead of summarizing at a fixed 16k.
Without a known window the fallback trigger is 16,000 estimated tokens and
the recent budget is 4,000 tokens. All counts remain estimates.

Older eligible assistant/tool exchanges become a reusable brief. Every user
message remains verbatim, preserving earlier constraints even if the brief
omits them. Pinned messages, active skill instructions and discovery results, binary evidence
and the newest complete tool exchange are also retained. A new result reaches
the acting model before it becomes eligible for summarization.

The summarizer sees full selected text and structured results, not an arbitrary
4k excerpt. It receives the exact user requests for relevance. Summary output
space scales with the trigger, from 2k to 8k tokens by default, subject to the
compact model's window and explicit output settings. Empty, truncated or
non-shrinking summaries do not replace the evidence.

Briefs are reused within a run until enough new evidence accumulates. Queued
corrections and changed source messages invalidate stale briefs. A failed
reduction is not retried at every unchanged tool step. Rebuilding reads the
original selected evidence, avoiding repeated summary-of-summary drift.
Original history remains stored; pin evidence that must stay exact in the
model view. Summarization cannot guarantee perfect retention of older facts.

Adaptive's foreground reduction starts at 90% of the available input budget,
or 32,000 estimated tokens when the window is unknown. A calibrated estimate
uses the input budget directly. Adaptive can include older user messages in
its brief. When using a model brief, smart and adaptive wait for
`min(4000, trigger / 8)` new eligible
tokens after an attempt before rebuilding a brief that remains over the soft
trigger. This also applies after a failed or non-shrinking summary: one more
small shell result must not repeatedly summarize the same history. At the
input budget or after a provider context rejection, reduction can run immediately.

Smart uses `/model -compact` and `prompts.smart` (`/edit smart`). Adaptive
uses the same model brief when either is configured. Smart and adaptive with a
custom prompt use the current model if there is no compact assignment.
Preparation calls count toward token/time limits and usage statistics.

## Background compaction

`ctx.background` is on by default for `adaptive`. In a tool-capable run,
pmai can start preparing a brief when the working request reaches two thirds
of its foreground reduction threshold, normally about 60% of the available
input budget. With an unknown window, the threshold is about 21,300 estimated
tokens and pmai starts model-window discovery in the background. Briefs use
the configured `/model -compact` agent, or the conversation model by default.
OpenAI-compatible and ChatGPT providers use a separate HTTP connection and
provider session for background calls. Providers without background support
use their existing context strategy.

The acting model and tools continue while the brief is prepared. At the next
request boundary, pmai can apply a completed, shrinking brief if its source
messages and user instructions still match. The current task and latest tool
exchange are kept available in full. If pmai reaches context pressure first,
it can build bounded excerpts locally. When excerpts cannot fit at the input
limit, pmai can wait for an already-running brief subject to the run deadline.
Original messages remain available in history. Finishing, stopping, or
hurrying the run cancels outstanding preparation.

`/set ctx.background off` disables the early calls for the current agent.
`/reset ctx.background` restores the default. In agent JSON this setting is
`autocompact.background`. It is independent of the `ctx.compact` threshold for
durable compaction. Background model calls count toward the run's token and
time budgets and appear in `/export debug trace.json` as `background-context`.
A single oversized result, pinned message, or attachment can still exceed
the available input budget.

## Rolling context and recall

Rolling starts at the same share of a known window as adaptive. Its unknown-window
trigger is 12,000 estimated tokens. Adaptive without a usable background brief,
configured compact model, or custom smart prompt uses excerpts at its own trigger. In
this path automatic window discovery can finish in the background. An
explicit `/set ctx.window 8192` can give a small model a reliable budget from
the first request.

The working view retains the active request, instructions, pins, and the
latest complete tool exchange. It includes a bounded selection of older
excerpts, with space for earlier user requests as well as assistant and tool
evidence. The full messages remain in the chat. The `context_recall` tool in
the `context` group can look up literal search text and read exact pages by
message ID. Pin instructions or evidence that must always be sent verbatim.

During a rolling run, pmai keeps the same excerpts and appends new exchanges
until the working view reaches its budget. Editing or pinning earlier messages,
changing recall availability or recovering from a rejected request forces a
fresh calculation. The saved conversation stays intact.

If older excerpts alone cannot make the request fit, and recall is available,
pmai can send the start and end of an oversized tool result with a reference
to its saved text. Calls, result IDs, error flags and attachments are kept.
Normal-sized results reach the model in full. Shell commands in automatic
output mode respect the current output budget and spill excess to a file
the model can read in pages.

If a long request times out before any model output, pmai tries a smaller
working view once before ordinary transport retries. The request must shrink
for this retry to run. The run deadline and provider timeouts still apply.

## Focused tool loops

`tool-loop` and `tool-loop-summary` apply an early target before the first
tool-capable model call and again between tool batches. The target is the
estimated cost of the instructions and offered schemas plus 4,000 tokens for
conversation, capped by the model's normal reduction threshold. This is a soft
target. A fresh large result can exceed it and still reach the model in full.
The model's input budget and overflow recovery still apply. The active user
request and corrections, pinned messages, and active skill instructions and
discovery results carry forward verbatim. Ordinary chat with tools disabled uses
the normal window-based trigger.

- `tool-loop` uses bounded excerpts of older history and tool exchanges. It
  budgets up to about 1,024 estimated tokens for the recent tail, with room
  for the newest exchange and protected messages even if they exceed that
  allowance. It uses no summary-model calls.
- `tool-loop-summary` uses the working-brief machinery from `smart` with the
  early target. It uses `/model -compact` when assigned and the current model
  otherwise. `/edit smart` can customize the brief prompt. Unchanged evidence
  reuses its brief. If generation fails, the evidence stays available, and
  the runtime can fall back to excerpts at the input limit.

After a completed answer, eligible tool call/result pairs leave the active
history. The original conversation, including its user messages, and the
visible final answer remain. Pinned exchanges, active skill exchanges and discovery results
and exchanges with attachments stay in the working conversation. In
`tool-loop-summary`, the acting model supplies a private
`<SUMMARY>…</SUMMARY>` block before its final text. The next turn sees that
handoff alongside the answer. If the model omits the block or supplies an
invalid one, the full exchanges remain active. Interrupted runs keep their
working history for resumption. Provider-managed loops manage their own traffic.

Use the `context` tool group for `context_recall`. It can search archived
exchanges or read exact pages by message ID. `/chat context rebuild` restores
the original working history and removes the private handoffs. A context
reset also clears access to archived exchanges through recall.

For a comparison, start fresh chats with `adaptive`, `tool-loop`, and
`tool-loop-summary`, keeping the model, tools, and tasks fixed. Use
`/export debug trace.json` to compare acting-model input tokens, summary-model
usage, tool calls, and cache usage when reported. Check task completion and an
exact follow-up against the original evidence. Smaller requests can trade
away cache hits or lead to extra recall calls. The tool schemas still count
toward every request where they are offered.

## Inline summaries

`/set ctx.strategy inline` asks the acting model to start its final reply
with `<SUMMARY>…</SUMMARY>`, followed by its answer. The summary should
carry forward relevant facts, instructions, and outcomes from the prior
summary and the completed exchange. Tool calls in progress use the full
current exchange. This strategy uses the same model response for the
summary and answer.

Pmai hides the leading summary block from the visible answer. After a
completed reply, a valid summary replaces the unpinned conversation in
the working context. The next request sends that summary, the new user
message, configured instructions, and pinned evidence. Restarting pmai
restores the same summary. Use `/chat context rebuild` to return the full
saved transcript to the working context.

Pmai keeps the existing context when a response has a missing, empty,
oversized, or incomplete summary. If the context grows before a valid
summary arrives, pmai can reduce it using the rolling excerpt strategy.
Inline blocks apply to plain-text replies from providers whose conversation
pmai manages.

## Cache: prefix preservation allows suffix removal

Cache reuse depends on the common prefix, not on keeping the previous request
as an indivisible whole. Dropping a suffix leaves the retained prefix unchanged
and eligible for reuse. Appending new messages can reuse that retained prefix.
Changing a message in the middle preserves eligibility only before that point.
Actual cache hits also depend on the endpoint, stable instructions/tool schemas,
cache lifetime and provider-specific minimum prefix sizes.

When compacting, pmai groups complete skill loads and tool discovery results
(including MCP schemas) at the front of their tool exchanges, after the user
request. Mixed batches stay intact. Ordinary tool output keeps its role and
relative order. The group is fixed at compaction time. Later discoveries append
normally, and the saved history keeps its original order.

A tool lookup appends its schema to the conversation as the result of that
call. Further lookups and follow-ups leave that result in place until history
is reduced. Automatic tool promotion uses the recent calls at task start.
A new task can change the offered schemas. Explicit tool changes still take
effect during a task.

Cache mode automatically drops only empty trailing assistant messages: unpinned
messages containing no content or only whitespace text, with no opaque provider
state. It stops at the first substantive or protected message. It never drops
an empty-looking tool call/result, reasoning, attachment or user message.
Empty messages in the middle are left alone so the retained prefix stays exact.
Explicit history trimming can discard a larger suffix when that evidence is no
longer needed; tool transaction boundaries must remain complete.

A suffix is not safe to discard merely because it is recent or expensive.
Fresh results may be the evidence needed for the next action. The runtime has
no reliable automatic policy for discarding arbitrary substantive suffixes.
Consequently, cache mode alone cannot guarantee a bounded context window.

## Size and tools

Size mode prunes file bodies read for earlier user tasks before model calls.
References identify the file and how to read it again. It leaves current-task
reads intact to avoid repeated reads while the model is still working.

Tools mode summarizes successful consumed results of at least 4,000 characters.
Errors, pinned calls and results, active skill bodies, loaded proxy catalogs and fresh unread results
are excluded. Binary attachments remain available. A changed user task
invalidates result summaries; edited results must be consumed again. Failed,
invalid or oversized summaries retain the original result. When a batch exceeds
the compact model's input or output budget, pmai summarizes each result separately
so its evidence stays associated with the tool call that produced it. Routine automatic
whole-transcript compaction is skipped in this mode; explicit compaction and
context-edit tools remain available.

## Durable compaction and limits

`ctx.strategy` controls the model's working view; `ctx.compact` controls a
separate durable context-action prompt. It defaults to 64k tokens; `/set
ctx.compact off` disables it. For example:

```text
/set ctx.window 32768
/set ctx.strategy smart
/set ctx.compact 20k
```

The context action can prune output, summarize history, keep it or stop. Durable
compaction saves exclusions and replacement versions alongside the original
messages. The model receives the reduced context; conversation history and JSON
archives retain the originals. Summary records identify the messages they replace.
Readable exports include the originals and mark context changes (tool traffic
still follows `export.tools`). Explicit chat clearing and message deletion remain
deletions. Older chats already compacted without originals cannot recover them.
Durable compaction excerpts long tool results from both ends and includes
structured output. File and resource attachments use a leading excerpt.

Provider overflow errors can tighten smart, adaptive and rolling reduction.
Recovery requires a smaller request. An oversized current user request,
immutable instructions, pinned evidence or an indivisible attachment can
still exceed the window. File ranges and paging keep individual inputs small.

## Inspecting, resetting and editing context

Pmai saves a diagnostic timeline with the chat even when `/set debug` is off.
`/export debug trace.json` includes it in `debug.diagnostics`, with a version,
coverage description, event counts, and chronological records. The records
survive restarting pmai, changing provider sessions, and reopening the chat.
Older chats have no retroactive call history; empty diagnostics cannot establish
that no compaction occurred before recording was available.

The timeline includes:

- Every runtime provider attempt, including conversation, tool-selection,
  approval, manual summary, working-context, tool-result, and durable compaction
  calls. Retries share a call ID; chunks and consolidation calls share a summary
  operation ID. Run/parent IDs identify child work.
- Request sizes, schema and reasoning sizes, generation options, output limits,
  provider/model, transport events, elapsed time, reported or estimated usage,
  stop reasons, errors, cancellations, and retries.
- Summary output, chunk splits, output-limit recovery, provider overflow
  recovery, and whether each summary operation completed or failed.
- Smart, adaptive and rolling decisions to retain or reduce context, including the reason,
  window, budget, trigger, selected message IDs, before/after estimates, fixed
  instruction/schema overhead, and applied/unchanged/failed outcomes.
- Run and tool lifecycle metadata and transcript edits, alongside the chat's
  original messages, command records, and saved child-agent transcripts.

`compactionAttempts` counts actual provider attempts for summary operations;
`compactionOperations` counts the outer operations. One operation can make
several calls because it splits input or recovers from truncation. These counts
cover recorded work, not unavailable older history or a remote agent provider's
internal calls.

Routine diagnostics record request metadata rather than copying full prompts
and tool output into every event. Summary text is retained so a disposable brief
can be inspected after the run. `/set debug true` additionally writes the verbose
request/response log (`/set debugfile` shows its path). Configuration-shaped
diagnostic values are sanitized; chat content and summary text remain evidence.
Unknown windows/budgets are null. Request sizes and context counts remain
estimates unless explicitly identified as provider-reported usage. If fixed
overhead is already near the trigger, repeated summaries cannot solve the
underlying capacity problem.

`/chat context` lists the active messages and estimates their size before runtime
instructions and tool schemas. `/export --context json context.json` exports that
working transcript; `/export json history.json` keeps originals and alternatives.
Smart, rolling and tool-result reductions are disposable projections.
Their decisions, and model calls used for summaries, are available in the
debug diagnostic timeline.

`/chat context reset` excludes conversation messages while keeping configured
instructions and saved history. `/chat context rebuild` restores original evidence
and discards context replacements, including manual edits made through the whole
conversation editor. The next request applies the selected model's context policy
and window. Both commands start a fresh provider session and require an idle chat.
`/chat clear` still deletes the conversation.

`/chat edit` (also `/edit chat`) opens all retained messages in the configured
editor. Text appears in fenced Markdown, with a message ID, role and active/excluded
state above each block. Edit the text or state; removing a block excludes it.
Existing IDs, roles and order must stay intact. New user/assistant blocks with ID
`new` can be appended. Attachments, reasoning and native tool records are preserved
outside the editable text. Broken tool pairs or malformed documents reject the
entire edit. Originals remain available in ordinary exports and context rebuilds.
This editing format is separate from presentation-only Markdown exports.

## Context, spending and reasoning

These are different quantities:

- **Context:** estimated prepared model input plus subsequently appended
  messages, including tool arguments/results, instructions and schemas.
- **Spent:** cumulative input plus output from completed model calls, including
  summary and approval calls. Cached input is part of input, not extra tokens.
- **Think:** the provider-reported reasoning-token subset of output. It must
  not be added to output again. Visible reasoning summaries are not the full
  hidden reasoning token count.

During active CLI runs, the status line shows spent tokens and reported thinking
tokens alongside the context estimate. Provider counts take precedence over
fallback estimates; estimated spending is marked with `~`. Counts generally
arrive at call completion, not continuously during generation. Missing hidden
reasoning usage is unknown, not zero. Failed/cancelled calls may have incomplete
usage. Tool-batch transcript growth is published at the batch boundary.

These strategies belong to the MaiCore agent runtime and CLI. Native iOS has
separate context/UI plumbing; its compaction also retains original messages and
recording references, and exports preserve context annotations. Remote managed tool-loop providers own their own
context; smart/adaptive do not summarize inside those managed loops. Selecting
a CLI strategy does not establish identical mobile or remote behavior.

## Context occupancy

The shell status line and native iOS chat title show `ctx ~12.0k/32.8k (37%)`
when capacity is known. The denominator is tokens, not message count. `~` marks
an estimate. The numerator describes the prepared model context, including
instructions and tools; provider input counts take precedence over byte-based
estimates. This is separate from tokens spent over multiple calls.

Without a known limit pmai shows only context tokens. Before iOS has prepared a
call, or after history/settings edits, the saved working transcript is a partial
estimate: `ctx ~12.0k+/32.8k`, without a percentage. Partially loaded shell history
also keeps the `+` marker. Request preparation and completed calls refresh the
measurement; this is not a per-keystroke tokenizer. Last-call telemetry is
transient; reopening a chat uses the transcript estimate until another call.

`/set ctx.window 8192` sets a lower shell context cap; `auto` removes it. In iOS,
Chat Settings → Context → Token limit persists a per-chat cap; clear the field
for automatic capacity. MLX uses the smaller of its loaded model's advertised
`max_position_embeddings`, configured KV cache and user cap, and bounds generation
by the remaining space. Apple uses the SDK's context size/token counter when
available, otherwise estimates. OpenAI-compatible catalogs can publish context
metadata; a plain catalog that omits it leaves capacity unknown. No model-name
lookup table is assumed.

ACP's standard `usage_update` supplies actual remote occupancy and capacity.
These snapshots replace previous occupancy and never become billable token
usage. OpenCode [reports these updates after a turn](https://opencode.ai/docs/cli/acp#usage)
when it knows the model's context size; `/usage` and the prompt show that
snapshot. OpenCode's forwarded child-session usage does not replace the main
chat's context. A remote agent owns its context policy: a host-side `ctx.window`
setting cannot reconfigure an arbitrary agent's native context. pmai hosts
forward their own occupancy over ACP too, marking estimates in `_meta.pmai.estimated`.

## Usage warnings

`/usage` includes the current chat's context, alongside the provider's allowance
and lifetime spending. `-models` and `-verbose` keep their ledger views and include
current context for the active provider. The iOS Statistics screen also shows the
last measured chat context and reported provider allowance.

`/set usage.warn 80` (alias `/set ui.usagewarn 80`) sets a persistent warning
threshold for both context occupancy and reported quota consumption. It defaults
to 80; use `0` to disable or `/reset usage.warn` to restore the default. iOS has the
same persistent preference under Chat Settings → Context → Warn at N%.
Warnings stay visible near the chat title/status prompt without modal interruptions.
They clear below the threshold, when capacity changes, or when a known quota resets.
Unknown limits and partial transcript estimates never produce percentage warnings.

While warnings are enabled, the shell refreshes the selected provider's quota in
the background at most once a minute when the prompt updates. iOS refreshes when
an idle chat updates/opens, also at most once a minute. Offline mode disables
refreshes. Quota sources remain the existing Ollama Cloud and supported ACP agent
status adapters; an ordinary OpenAI-compatible endpoint may publish no allowance.
These snapshots can lag actual spending and are advisory, never a spending cap.

## Model prices

`/model list` uses a Markdown table and omits metadata columns with no reported
values; missing values in mixed catalogs stay blank. Both `/model list` and the iOS
model picker display published USD input/output prices per **million** tokens,
with cached-input and per-request rates when advertised.
`/model list --sort input` and `--sort output` sort known prices first; the iOS picker
has the same choices. `/usage` includes the selected model's cached price.
A reported zero is free for that token category; missing, invalid, negative or
dynamic rates remain unknown. Variable tiers are marked as base rates. These
catalog snapshots are not invoices: tools, images/audio, routing, reasoning,
caching, long-context tiers and negotiated plans can affect the final bill.

OpenRouter-compatible `pricing.prompt`, `completion` and `input_cache_read`
are USD **per token** in the catalog, and `pricing.request` is USD per request.
The UI converts token rates to per-million units. See the
[provider catalog schema](https://github.com/OpenRouterTeam/docs/blob/main/guides/overview/models.mdx).
Direct providers that omit prices from `/models` remain unknown; pmai does not
substitute another provider's prices or infer a price from a model name.
`/model list` refreshes the data on demand.

For an API endpoint without catalog prices, explicit rates can be supplied in
that provider's `options.modelPricing`, keyed by exact model ID, using the same
per-token units. For example:

```json
"options": {
  "modelPricing": {
    "my-model": {"prompt": "0.0000025", "completion": "0.00001"}
  }
}
```

This displays `$2.5` input / `$10` output per million tokens, marked `configured`.
Configured prices override the catalog for that connection only; keep them up to
date when your provider changes its rates.
