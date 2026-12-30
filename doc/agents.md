# Agents and subagents

How MaiCore runs work in child agents, why it does, and what the API looks like
from the outside. This is the design reference; `MaiCore/README.md` covers the
configuration file and `PLUGIN_API.md` covers tools.

## Goal execution

`/goal TASK` makes the current chat agent own an objective across planning,
execution and review. It defines acceptance criteria, delegates focused work
through the existing `subagent_start` tools when useful, collects results, checks
the evidence and revises its plan. Derived workers focus on one brief; named
agents keep their configured capabilities. Enable the `agents` group to allow
delegation. Small goals can be completed directly.

The coordinator calls `goal_review` on its own with the outcome, evidence,
and acceptance checks. A `continue` review saves the next action while
workers run. If it tries to finish early, the runtime waits for the workers
within the run deadline and asks the coordinator to review their results.
Completion requires the coordinator to verify all required checks against
the final result. The model assesses the evidence and the runtime enforces
the checklist.

`/goal --iterations N TASK` sets the review allowance per run (default 8,
range 1–100). Exhausting it pauses the goal and saves its next step. Existing
turn, tool, time, token, concurrency and depth limits still apply; goals cap
an otherwise unlimited model-turn setting at 64. `/stop` and Ctrl+C use normal
runtime cancellation. `/goal` shows the current state, `/goal resume` grants
another review allowance, and `/goal clear` removes the goal after work stops.
The objective, latest review and acceptance checks survive reopening the chat. A
blocked goal can be resumed after supplying its missing input.

Coordinator and worker prompts are separate and adapt to `/set effort`:
low effort asks for a direct path and decisive checks; medium adds the main
assumptions and failure cases; high through maximum asks for closer examination
of risky assumptions and independent verification where useful. Every level
asks for concise reports and actual evidence. Derived workers inherit the
parent's effort; named agents retain their own effort. Effort does not increase
the review allowance or require more agents. Existing worker instructions and
delegation templates still apply alongside the goal-specific role guidance.

Goals require tools and a provider whose tool loop pmai controls. Providers
with managed tool loops, such as ACP, cannot use this command. `$goal` remains
the separate built-in research prompt.

## The problem

A chat with tools grows fast. Every call the model makes appends a tool-call
message and a tool-result message to the *main* transcript, and every following
turn re-sends all of it. Reading six files to answer one question can cost more
context than the answer is worth, and the noise stays in the window for the rest
of the conversation.

The context is also undifferentiated. A model deciding "which file holds the
parser?" needs the file listing; the model writing the final answer does not.
Both see everything.

Subagents fix both. A child runs the noisy part in its own transcript, returns
one answer, and disappears. The parent's transcript grows by a single tool
result instead of a dozen messages, and the parent never sees the intermediate
mess.

## Two vocabularies, deliberately kept apart

**An agent definition is a program. An agent process is a running instance.**

| | Definition | Process |
|---|---|---|
| Type | `AgentDefinition` | `AgentProcessInfo` |
| Identity | a string id (`researcher`) | a **pid** (`#4`) |
| Lives in | `pmai.json` under `agents` | the `AgentSupervisor`, for one session |
| Carries | description, provider, model, prompt, tools, limits | state, parent, transcript, usage, attention |
| Listed by | `/agent list` | `/job tree` |

A definition is also the unit people switch between: rather than changing
provider, then model, then system prompt, then the tool set one command at a
time, `/agent use researcher` swaps all of them at once. That makes a definition
a **preset**, and two fields exist for that role:

- **`description`** — one line saying what the setup is for. People read it when
  picking; a delegating model reads the same line to choose an agent for a task,
  so it is written as a capability ("reads code and finds definitions"), not as
  a label ("Researcher v2").
- **`enabled`** — a parked setup stays in the file and stays listed, but is
  hidden from pickers and never offered as a subagent. Deleting a setup you
  might want next week is worse than hiding it.

Both are edited from every host: `/agent describe ID TEXT` and
`/agent enable|disable ID` in the REPL and the same `MaiConfiguration` file
the iOS app reads.

### Bare preset

pmai installs an editable `bare` agent through the same setup as `plan`, including
for existing configurations. Select it with `/agent use bare` or launch with
`pmai -a bare` (`--agent bare` is equivalent).
It starts with an empty named system prompt, no tools, skills, or delegation,
and tool calling off. Unsolicited pmai tool calls are ignored. Like `plan`, it
uses `main`'s provider and model initially. ACP providers are supported with a
warning: their native tools and permissions are managed by the external agent.

Its `systemContext: false` setting suppresses runtime additions: memory,
AGENTS.md, SOUL.md, working directory, reasoning guidance, and redaction guidance.
Its automatic compaction is disabled. Other agents retain the existing context
behavior when this setting is absent. The configured system prompt stays
editable: `/edit agent bare` or the `bare` entry in `/prompt user`. Existing edits,
disabling, and deletion with a retained named prompt survive startup.

### Planning preset

pmai installs an editable `plan` agent alongside the general assistant, including
for existing configurations. It initially uses `main`'s provider and model (or
the selected setup when there is no `main`). The existing default-agent selection
is preserved. Select it with `/agent use plan` or launch with `--agent plan`.

The planner inspects files, compares approaches, and asks focused questions until
the important decisions are settled. It then adds pending implementation tasks
to the project's TODO list and asks you to switch to `main` or another agent.
Switching into or away from `plan` preserves the conversation, including the decisions
and final plan, for the implementation agent.

The planner can list, search, read, and index workspace files, inspect functions,
and view staged or unstaged patches with `git_diff` on CLI platforms. `web_fetch`
reads accessible HTTP pages into memory and `web_search` uses the configured
search provider. The GitHub tools browse repositories, files, commits, issues,
releases, and CI. Pass a pull request URL to `github_pr` or `github_pr_diff`.
Private repositories require a configured GitHub token with read access.
Select `plan` and run `/tools full` to see which tools are enabled.

`todo_list` and `todo_add` support the handoff. TODO creation is the only
permitted write in the default toolset. The tool policy's `localOnly` flag warns
when providers such as ACP run their own native tools outside pmai's permission
checks. The run continues; pmai's allowlist still applies to tools forwarded
through its MCP bridge. Native tool restrictions belong to the external agent.

Customize it through the same controls as any other agent: `/edit agent plan`,
`/agent model plan MODEL`, `/agent provider plan PROVIDER`, and the `plan` system
prompt in `/prompt user`. Tool settings can be changed after selecting it. These
edits persist. Startup adds the research tools to saved planners that still use
the original tool selection and updates the original built-in prompt. You can
disable the planner, or delete it while retaining its named prompt to prevent
reinstallation.

The process analogy is not decoration. `subagent_start` is fork+exec, `subagent_stop`
is kill, `/job tree` is pstree, and a pid is short enough to type. One
definition can back many concurrent processes; a process always names the
definition it was started from.

`subagent_start` accepts an optional `title` explaining why that child is running,
for example `"title": "Find the parser"`. `/job` and `subagent_status` show it
alongside the state and current activity. Without a title, or with a blank one,
they use a summary of `task`. Titles are collapsed to one line of at most 60
characters and saved with the job, so reopened chats keep them. The child's
instructions still come from `context`, `task`, and `output`.

## Interactive decisions

Enable `ask_user` for the current agent with `/tools enable ask_user`. The next
run can ask for a decision. No reset is needed. New planning presets include
it. Existing tool selections stay intact. Use `/tools proxy ask_user` to keep
its schema out of the direct catalog or `/tools disable ask_user` to turn it off.

In buffer mode, move with arrows or Tab, toggle multiple choices with Space
or clicks, and press Enter to submit. Esc skips the question and Ctrl+C stops
the run. In a terminal you can also type `/ask` to review the question,
`/ask 2` or `/ask 1,3` to choose by number, `/ask skip` to skip, or
`/ask cancel` to stop. Type a custom answer for a choice or text question.
Prefix it with `=` to send literal text such as `=123`.

The tool accepts one to five questions per call. Each has a short `question`,
a `type` of `confirm`, `select`, `multi`, or `text`, and an optional `title`.
For `select` and `multi`, supply 2–12 options with distinct labels. A
zero-based `recommended` index highlights a suggestion. The user decides.

```json
{"questions":[{"title":"Export","question":"Which formats?","type":"multi",
 "options":[{"label":"PDF","description":"Ready to print"},{"label":"HTML"}],
 "recommended":0},{"question":"Include notes?","type":"confirm"}]}
```

Answers return in order in the same run, for example
`{"answers":[{"selected":["PDF","HTML"]},{"selected":["No"]}]}`.
Written replies use `{"text":"..."}` and skips use `{"skipped":true}`.
Answers become part of the chat and are sent to the model. Avoid secrets.
A choice grants no tool permissions. Automatic approval still waits for you.

Interactive ACP clients negotiate question support when connecting. Enable
`ask_user` in the session tools on macOS and GNOME. For local chats on iOS,
select **Ask user** in the tools list. On Android enable tools and select
**Interaction → ask_user** in the Kotlin app, or turn on **Ask user tool**
in the portable app’s provider settings. One-shot CLI runs and delegated
children have no question handler.

## Hosts without the runtime

The family is not tied to `AgentRuntime`. `AgentProcessTools` holds the tool
schemas, the parsing of a `subagent_start` call, the registration and
bookkeeping of a child in the `AgentSupervisor`, and the answers to
`subagent_status`, `subagent_message`, `subagent_result`, `subagent_pause`,
`subagent_resume`, and `subagent_stop`.
The runtime is one caller of it. A host with a tool loop of its own brings the one thing MaiCore cannot
know — how a child actually runs — as a closure that returns an `AgentResult`,
and gets the same pids, the same queueing, and the same result wording.

PocketMai is such a host. An agent profile whose "Can spawn subagents" switch
is on sees the tools; `subagent_start` without a name runs a worker with the
caller's own model and tools, and with a name runs any other profile, whose
description is what the model reads to choose it. A child is an isolated run
of the app's tool loop in a Swift task — no process, no pipe, no ACP — that
reports each turn and tool to the supervisor, holds at its next turn while
paused, and reads the messages queued for it before its next model turn. The
chat shows its children in a bar above the composer, where they can be paused,
messaged, and stopped, and their transcripts read. A chat is one process for
its whole life, registered the first time an agent tool asks for it, reopened
for every turn, and completed between them, so a background child started
three turns ago is still the chat's to collect.

## The tree

Any agent that is allowed subagents can start them, including a subagent. That
makes a tree, not a two-level parent/child split:

```
#1  main            running      3 turns · 1.2k tok
├── #2  researcher  completed    2 turns · 0.4k tok
└── #3  coder       running      5 turns · 2.1k tok
    ├── #4  worker  completed    1 turn  · 0.2k tok
    └── #5  worker  approval?    waiting on write_file
```

Depth is bounded by `limits.maxSubagentDepth` (default 5, with the main agent
at depth 0). Unnamed workers inherit the ability to delegate unless their
`tools` subset excludes the agent tools; named agents need their own `agents`
tool group enabled. `/job` shows the full process hierarchy; `/agent list` shows definitions.

The turn, tool, token, and time budgets belong to one agent, not to its whole
tree: every child receives a fresh `RunBudget` from its own definition, so a
parent that has handed out a hundred tool calls through its children can still
start another child, and
that child can still call its tools. Budgets used to be summed across the
tree, which is what left a late child with no tool calls at all. What bounds
the tree as a whole is the parent's own allowance — each `subagent_start` is one
of its tool calls — together with the depth and the concurrency. Concurrency is
bounded by `limits.maxSubagents` per parent process, including when multiple
processes use the same named agent. Each parent keeps its own slots across
chat turns, so a running child can start grandchildren even with a limit of
one. A child started past the parent's limit is **queued** rather than refused:
the supervisor registers it in the `queued` state and admits it, oldest first,
when a sibling ends. A queued child holds no slot and no budget; `subagent_start`
with `wait` false answers `Queued … as #N`
with status `queued`, a blocking start just waits, and `subagent_stop` on a queued
child ends the wait like any other cancellation.

## Asynchronous calls

Two things make a tree actually run in parallel rather than one child at a
time, and both are properties of the tool call, not of the model.

**A concurrent tool call is started, not awaited.** `ToolAnnotations.concurrent`
marks a tool whose calls the run starts and leaves running while it goes on to
the next call of the same reply; the results still join the transcript in call
order once the last of them is in. The `subagent_*` tools are concurrent, so
a reply that carries three `subagent_start` calls starts three children together.
Only calls with `wait: true` keep the batch open until their children answer.
Tools run sequentially by default so later calls can read earlier writes.
Plugins can mark independent calls concurrent.

**A child started with `wait: false` reports by itself.** The start answers at
once with a pid, and when the child ends its answer — or the reason it ended
without one — is posted to the parent's inbox as a user-role message, in the
same step as the process is marked finished, and read at the parent's next
model turn like anything a person queued (`AgentProcessTools.deliveredChildPID`
tells the two apart; the runtime marks such a child collected and emits
`childFinished` for it, never `userMessage`). A parent never polls.
`subagent_result` still exists for taking the answer early; doing so drops the
pending delivery so nothing is read twice.

**A run waits for outstanding work.** If the parent answers with no more
tool calls, `AgentProcessTools.awaitChildren` waits for input. The CLI defaults
to `parallel`, so the parent resumes as results arrive and can use them to
unblock siblings. In `balanced` it takes the remaining answers in one model
turn. A person's message wakes either strategy immediately.
Both check again before ending the run, including for nested workers.
When a run exhausts its turn budget, pending deliveries stay queued for the
next turn on the same pid.

## Limits pause, they do not fail

A run that reaches `limits.maxModelTurns`, `limits.maxTotalTokens`, or
`limits.maxSeconds` stops at its next turn boundary — after the tool results of
the last reply, never between a call and its answer — and returns an
`AgentResult` whose `interruption` says which limit it was and whose transcript
is whole. Running that transcript again, on the same pid, picks the task up with
a fresh budget; pmai does this with `/continue`, and by itself when `tool.approval` is `yolo`
and the limit was the turn budget (a checkpoint), never for the token and time
caps a person set to bound the spend. The deadline also cuts a model call
short, and a tool call that would start past it is answered with an error
instead of run. A child that pauses reports to its parent as an error carrying
its last message, and shows as `stopped` in the tree. Failed model calls are
repeated under the agent's `retry` policy first, each announced with
`AgentEvent.retrying`.

## Saved with the chat

The process table lives for one session, but a chat does not. What a child
was told, which tools it called, and how it ended would otherwise be gone the
moment pmai exits, and `pmai -r` would reopen a chat whose runs had started a
dozen agents with nothing to show for them but the answers folded into the
main transcript.

So a chat file carries an `AgentProcessRecord` for every process its runs
started: what `AgentProcessInfo` knew — agent, task, state, depth, turns,
tools, tokens, failure, timestamps — plus the transcript. It is the same shape
the debug export writes as `subagents`, so an export and a saved chat agree.
Pids are session-scoped, so a record keeps them only as they were; `runID` is
its durable identity, and `parentRunID` names the record it hangs off (nil
for a direct child of the chat's own process), which is what lets a tree
restore under fresh pids.

`AgentSupervisor.records(under:)` takes the subtree of a chat's process as
records, parents before children, and `AgentProcessRecord.merging(saved:current:)`
folds them into what the chat already holds: a process the table still has
replaces its saved copy, a new one is appended, and one the table has since
forgotten — past its retention, or from an earlier session — stays as saved.
pmai does this whenever it writes the workspace: at the end of every turn,
before `/chat` and every other command, at exit, and after a one-shot run.

`AgentSupervisor.restore(_:under:)` puts records back under a chat's process
with fresh pids, once per chat and session, without ever running them: a
process that was still running when it was saved is listed as `killed` with
"its run ended with the session that started it" as its reason. From there
they are ordinary finished processes. `/job tree` lists them, `/job log
PID` and `subagent_status` with `log` read their transcripts, `subagent_result`
explains that the answer is in the transcript rather than waiting, and `/chat
info` counts them. pmai restores them as soon as a chat is opened — at start
with `-r`, or on `/chat use` — and says so.

Records are purged two ways. `/job clear` forgets the finished processes
and drops every record of the chat at the prompt that the table no longer
holds, so what stays in the file is what the tree still shows. `/chat clear`
drops them with the conversation, and forgets the finished
processes under the chat so the next save does not bring them back; children
still running keep going and are saved again when they end.

## Autocompact

An agent with `autocompact.tokens` above zero — the default is 64k, `/set
ctx.compact off` sets zero — has its conversation summarized
by the runtime, before a model turn, once it is estimated to hold that many
tokens — the provider's own input count from the last call when it reports
one, the character count otherwise. Everything except the system prompt and
the newest exchange is folded into one summary message through the same
`prompts.compact` template `/chat compact` uses, with a built-in focus on
finishing the task in hand; the outcome arrives as `transcriptEdited`, or
`compactionFailed` when the model produced nothing, in which case the run
carries on unchanged. The threshold is absolute because context windows differ
per model and few providers say how big theirs is.

**Scoping rule:** a process may only address pids inside its own subtree. `#3`
can stop `#5`; it cannot stop `#1` or inspect `#2`. This is enforced in the
supervisor, not in the prompt.

## The three-part brief

The parent — not the framework — decides what a child needs to know. That is the
whole token argument: the parent has the conversation, so only the parent can
say which 200 words of it matter. `subagent_start` therefore takes three separate
fields rather than one blob:

1. **`context`** — what the child must know that it cannot discover. Facts
   already established, decisions already made, paths already found.
2. **`task`** — the single thing to do. One task per process.
3. **`output`** — what to return, and in what shape. "A list of file paths, one
   per line, no prose." The parent is the consumer, so the parent writes the
   contract.

Splitting them beats one free-form prompt for two reasons. The model fills three
labelled slots more reliably than it writes a well-structured brief, and the
host can render them through a template it controls.

That template is the **delegation prompt**: a built-in default in MaiCore,
overridable per installation under `prompts.delegation` in the configuration and
editable with `/edit delegation`. Placeholders: `{{context}}`, `{{task}}`,
`{{output}}`, `{{agent}}`, `{{cwd}}`. Rendering happens in MaiCore, so pmai,
PocketMai, and any other host produce identical child prompts.

The child's transcript is exactly two messages: its definition's instructions as
system, and the rendered brief as user. Nothing from the parent leaks in
implicitly.

## Delegation mode: where tools actually run

`AgentDefinition.toolDelegation` decides whether an agent runs tools itself.

- **`inline`** (default, and what MaiCore has always done) — the agent sees its
  configured tools and calls them in its own transcript.
- **`subagent`** — the agent keeps its concrete tools and is offered the
  `subagent_*` family as well when its `agents` tool group is enabled. It can run a
  small call itself and send bulky work one level down, to a child that is
  discarded afterwards. Which tools an agent has is always its definition's
  list, whatever its depth in the tree.

The switch is off by default. Turning it on changes how the main agent thinks
about its work, costs an extra model round-trip per delegated task, and is worth
it only when tool output is bulky. It is set per agent with `/set delegation`,
persisted into the agent's definition, and readable and writable from the iOS
app through the same `MaiConfiguration` file.

### The derived worker

`subagent` mode with no configured subagents would give an agent nothing to
delegate to. So when the parent does not name a child definition, MaiCore
derives one: **`<parent>.worker`**, same provider and model, inheriting the
parent's tool allow-list, its delegation mode and its subagents, and taking its
instructions from the delegation prompt. A worker is a peer of its parent: it
can hand part of its task down in turn, and `limits.maxSubagentDepth` is what
stops the recursion; a parent that narrows the child's `tools` and leaves the
agent family out gets a leaf, since it said what the child may use. At the depth
limit the CLI hides `subagent_start` and keeps controls for existing jobs.

This is what makes the feature usable without configuration: switch delegation
on and the existing agent keeps working, with the option of moving bulky tool
traffic one level down, and a level below that when a piece of work is itself
too big for one context.

Naming a real definition instead (`agent: "researcher"`) is how you get a
*different* model or a *narrower* tool set for the child — a cheap local model
for grep-shaped work, an expensive one for the synthesis.

## Choosing the agent

Same idea as choosing a tool: the caller may pick, or the model may pick.

The `agent` parameter of `subagent_start` is a JSON Schema `enum` built from the
caller's `subagentNames`, with each definition's `displayName` in the
description. So the model selects an agent the same way it selects a tool, from
a list it can see, and an unknown name is rejected before anything starts.
Omitting the parameter falls back to the derived worker.

## The tool family

The runtime reserves these names in the `agents` tool group. Starting work
also requires a positive `limits.maxSubagents` and remaining depth. `/tools enable agents` and `/tools
disable agents` change that permission on the current agent; `/agent tools ID
+agents` and `-agents` change another saved agent.

| Tool | Arguments | Returns |
|---|---|---|
| `subagent_start` | `agent?`, `context`, `task`, `output`, `wait?`, `tools?` | pid, plus the answer when `wait`; without `wait`, the answer arrives later as a message |
| `subagent_status` | `pid?`, `tree?`, `log?`, `recall?` | children or a nested tree with `parent_pid`. With a pid, inspect recent messages or search retained evidence |
| `subagent_message` | `pid`, `message` | queue a follow-up for a live descendant's next turn |
| `subagent_result` | `pid`, `wait?` | final answer, usage, stop reason; a child that stopped without answering returns the end of its transcript |
| `subagent_pause` | `pid` | PIDs newly paused in the selected subtree |
| `subagent_resume` | `pid` | PIDs released in that subtree |
| `subagent_stop` | `pid`, `reason?` | what was stopped |

The CLI defaults to `/set subagents.strategy parallel`. Each start returns a
pid immediately and the parent can resume on the first available answer.
For example, one worker can identify the affected files while another prepares
fixtures. As soon as the file list arrives the parent can assign fixes without
waiting for the fixtures. This can use more model turns.

Use `/set subagents.strategy balanced` to wait for each answer by default
and collect background answers as a batch. Starts in the same reply run
together. Explicit `wait` values take precedence and `subagent_result` still
waits by default. Both strategies respect the existing delegation permissions,
concurrency slots and depth limits.

The CLI stores the setting in `use.subagentStrategy`. Run
`/reset subagents.strategy` to restore the default.

Give each subagent one concrete task, the context it needs, and a concise output
to return. Start independent tasks in the same reply. In a text tool protocol,
set `wait: false` and start the next subagent on the following turn. A subagent
with permission and depth remaining can use the same tool to split its own
assignment. With `use.plan` on, the tool asks for a short numbered plan for
multistep work when the tool protocol permits prose before calls.

### Following up on a delegated task

CLI job events show the chain of agents, for example `/root/coder/verifier`.
Two instances can have the same path. Use the pid from `/job` or
`subagent_status` to address one of them. Use `/view jobs` to watch the tree
or `/job focus 3` to switch to job #3.

For a plan shared across turns, `todo_list({"pending":true})` keeps the
original item numbers. Give each worker a task and the relevant facts. Use
`wait:false` when you may need to steer a worker. For example, after starting
job #3, the parent can make these calls as needed.

```text
subagent_status({"tree":true})
subagent_pause({"pid":"3"})
subagent_message({"pid":"3","message":"Also check the empty input case."})
subagent_resume({"pid":"3"})
subagent_status({"pid":"3","recall":{"query":"empty input"}})
subagent_status({"pid":"3","recall":{"id":"<message id>","offset":0,"limit":500}})
```

Pause and resume apply to a live descendant and its local subtree. Each
worker finishes its current step, keeps its context, and reads queued messages
when it continues. Resume paused workers before waiting for a result or
finishing the parent task. Finished jobs and native ACP jobs reject these
controls. Enable the `agents` group or add the desired tools to an existing
explicit delegation list. Saved lists keep their previous permissions.

`recall` uses the same evidence filters and page sizes as `context_recall`
on the selected descendant. Use either `log` or `recall` per call. Check
the result before calling `todo_done`. Finishing a job never checks off a
todo automatically.

`subagent_stop` kills a subtree, not just one node, because a half-stopped tree
leaks running work nobody is waiting for.

`spawn_agent` and `agent_launch` remain as aliases for the blocking and
background forms, so existing configurations keep working.

## States and attention

```
starting → running → completed
   ↑          │  ╲
 queued       │   ╲→ failed
              │    ╲→ cancelled
              │     ╲→ interrupted (a limit paused it; the transcript is whole)
              ↓
    waitingForApproval · waitingForInput · blocked(reason) · paused
```

A background process that needs a human is invisible unless something says so.
The supervisor keeps one **attention** slot per pid:

- `.approval(tool, call)` — a tool call is waiting for a yes or no
- `.input(prompt)` — the process asked its user something
- `.error(message)` — a network failure or interruption stopped progress
- `.finished(summary)` — a background result nobody has collected yet

Approvals set the slot *before* the approval handler is consulted and clear it
after, so a process blocked on a synchronous prompt still shows as
`approve?` in `/job tree`.

Hosts observe `AgentSupervisor.events`, an `AsyncStream<AgentSupervisorEvent>`.
pmai prints a line when a background process raises attention; PocketMai can
badge it. Neither polls.

## Steering a running process

Waiting for a turn to end before saying "not that file, the other one" wastes
the turn. Every process therefore has an **inbox**: `AgentSupervisor.post(_:to:)`
queues a user message for a pid, and the run reads its inbox at the top of
every model turn — after the tool results the model is about to see — appending
each message to the transcript and emitting `AgentEvent.userMessage`. A message
that lands while the model is producing its final answer does not get lost:
the loop goes round once more so the answer reflects it, unless the turn
budget is spent, in which case the message stays queued for the host.

A chat's own process is registered before its first turn with
`AgentRuntime.allocateProcess(agentID:)`, so messages can wait for a chat that
is idle too; pmai folds them into the next turn it starts. Queued messages are
editable until they are read: `discardLastQueuedMessage`, `discardQueuedMessage(id:)`,
and `clearQueuedMessages` back `/queue pop`, `/queue del`, and `/queue clear`, and
`AgentProcessInfo.queuedMessages` shows the count in a listing.

In the interactive CLI, use the process IDs from `/job tree` to steer
several agents at once without changing focus:

```text
@2,3,4 Check the error path before continuing.
@2 @3 @4 Check the error path before continuing.
/queue push @2,3,4 Keep the patch small.
@* Check the error path before continuing.
/queue push @* Keep the patch small.
```

Each selected process receives its own copy at its next model turn. These
addresses work at any depth in the agent tree, including paused agents (which
read their queue after `/job continue PID`) and children waiting for a slot.
`@#2` and `@agent#2` are aliases for `@2`; `@main`, `@chat`, and `@0` address
the current chat. Repeated IDs or aliases receive only one copy. The CLI
checks the whole recipient list first: an unknown PID, a finished child, a
malformed comma list, or a missing message reports an error without sending.
Only leading addresses are consumed; later mentions remain part of the message.

`@*` selects every active process in this CLI session when the message is
submitted, including the running main chat, paused agents, and children waiting
for a slot. Idle chats and finished agents are skipped. If none are active,
the CLI reports that and sends nothing. You can combine `@*` with explicit
addresses; `@* @2 TEXT` still gives agent 2 only one copy. Agents started later
do not receive earlier broadcasts.

`/set ui.broadcast on` makes messages without a leading address use `@*`,
including `/queue push TEXT`. The prompt shows `@*>` and the status says
`all active`. Explicit addresses override this default. `/set ui.broadcast off`
restores delivery to the focused agent; `off` is the default for older or new
configurations. This choice is saved in the active configuration and survives
restarts. With broadcast enabled and no active agents, use `@main TEXT` to
start a chat turn, or turn broadcast off.

`/queue push` only queues: it never starts an idle chat. Direct `@main TEXT`
starts a turn if the chat is idle (asking what to do with any existing queue),
or joins its inbox while it is running. `/queue` lists pending copies. In
buffer mode, `/queue edit` and `/queue del` open a picker. Pass a `PID` to
`/queue del` to filter the picker by recipient. `/queue edit last` opens the
newest queued user message directly, and `/queue edit INDEX` uses an index
from `/queue`. `/queue squash [PID]` joins a recipient's queued user messages
in order, using the focused agent when no PID is given.

`/queue force [PID]` interrupts the focused or specified agent's current model
call or tool and continues with the queued prompts in order. Completed tool
results stay in the conversation. If the agent was waiting for a child,
the child keeps working and sends its answer to the parent's inbox when it
finishes. The agent can use tools again after reading the prompts.
Messages you chose to ignore stay queued for a later turn.
With no new prompts, the command leaves running work alone. In an idle chat
it submits the queued prompts like `/continue`.

Children report through the same event handler as their parent, background or
not, with their own pid in the context. In classic mode, pmai turns that into blocks prefixed
`agent#N` — a child's text is held until a tool call, the next turn, or the end
of its run, then printed whole, so two children never interleave mid-line —
and `ui.subagents` chooses `all`, `tools`, `stats`, or `none`. The ACP server
forwards only depth-0 events to the editor.

## Agent conversations in the shell

In `/set ui.mode buffer`, switching agents replaces the entire output area.
Each conversation retains its own output, scroll position, and unsent draft,
including pasted text and the cursor position. Other agents keep working;
their streamed replies and tools update their own buffers.

`/view SOURCE` opens a horizontal split above the conversation. It
requires `ui.mode=buffer`; use `/set ui.mode buffer` to enable that mode.
`/view shell` opens and focuses an interactive local shell on macOS, Linux and
Android. Tab returns to the prompt. Press Tab on an empty prompt or click the
split to focus it again. Shift+Tab sends a literal Tab to the shell. Ctrl+C
interrupts the foreground command and Ctrl+D sends EOF. Use `/view off` to
stop the shell and close the split. Use `/shell live` for full-screen programs.

Read-only sources include `current`, `main`, an agent's name or `agent#PID`, `agents`
(retained conversations), `pins` (all pinned messages in full), `log` (the first
line of every message as `role: text`), `thinking`, `tools [NAME]`, `iconlog`
(tool calls as emojis), and `diffs` (the working tree's unstaged Git diff, refreshed
every five seconds with themed header, added-line, and removed-line colors).
A tool name can also be used directly.
`/view prompt $tldr` applies a saved prompt to the selected agent's last completed
reply, then reruns it after each subsequent turn. `/view prompt TEXT` uses inline
instructions instead. Both use the compact model and keep their output in the
view. Opening one before the first reply waits for that reply; closing or
replacing the view cancels its request and stops these updates.
The thinking view shows full retained reasoning; the tools view follows `ui.tools`.
The iconlog view shows one emoji per call, in call order, independently of
`ui.tools`. These filtered sources follow the selected agent;
an explicit agent source keeps watching that agent while you work elsewhere.
While a thinking, tools, or iconlog view is open, its matching blocks appear
only in the view. The thinking view also replaces the live thinking preview. Closing the
view or selecting another source restores those blocks in the conversation
according to `ui.thinking` and `ui.tools`.

`/set ui.tools all` keeps every line and wraps long ones. A limited preview
(`/set ui.tools 3`, or the three relevant lines) instead clips each line to the
terminal width with `…`, so the preview stays one screen row per shown line
however narrow the terminal is, and the remaining count shows as `… 3 more lines`
(or `…+3` when the width is too small for the words).

For a quieter conversation, `/set ui.tools live` shows the current tool's
purpose or a short call preview. Between calls it shows *working...*.
`/set ui.tools working` keeps just *working...* throughout the turn. Both
enable buffer mode, hide Activity boxes, and clear the line when work ends.
Use `/view tools` for full details or switch back to `/set ui.tools all`
to restore the activity in the conversation.

`/set ui.tools icons` shows one unboxed emoji row per activity in buffer
mode. An ellipsis marks calls beyond the available width. In classic mode,
consecutive tool icons wrap at the terminal edge.
`/view iconlog` collects the selected conversation's
retained calls into one continuous emoji sequence, wrapping as needed, with the
usual independent scrolling and live updates. `/tools full`, `/tools show GROUP`, and
`/tools show TOOL` display the same icons as a legend. Built-ins have distinct
object emojis (for example 📖 read, 🩹 patch, 💻 shell); skills use 🎓, MCP tools
use 🔌, and other external tools use 🔧.

Pins and log also follow the selected agent, in transcript order, and include
the complete saved history even when the conversation pane shows a bounded window.
`/view todo` shows the current project's shared todo list using the same numbering,
counts, and checkboxes as `/todo`. It refreshes as commands and tools run.

`/view jobs` shows the same compact process tree as `/job`, refreshed every two
seconds. States use theme colors; rows show elapsed time, turns, tools, tokens,
and task/activity details. The heading counts active, waiting, and finished jobs.
Narrow panes use two lines per job. Scrolling stays anchored during updates;
Tab focuses the view and Enter expands it to fullscreen. `/view off` closes it.

While browsing history, the status bar shows the scroll position as a percentage:
`0%` is the beginning and `100%` is the latest output. The indicator disappears
when following new output. A scrolled view shows its percentage in its separator.
Drag across text in either pane to select it. Press Ctrl+C to copy the selection
or Escape to clear it. Shift-drag still uses the terminal's own selection.
Scrollbars are hidden by default to avoid gutter layout and rendering work.
`/set ui.scrollbar N` enables a scrollbar when content exceeds the pane height
and sets its width in characters: `0` hides it (the default), `1` uses one column,
`2` uses two columns, and negative values place it on the left (`-1` uses one column).
The setting is saved and applies immediately to both panes.
The width is clamped to leave at least one content column in narrow terminals;
when hidden, the content uses the full width. Background-colored spaces use the
theme's `bgline` for the track and `bgselection` for the handle. The handle is
sized to the visible fraction of the wrapped content.
Drag the handle with the left mouse button or click the track to jump there.
Each scrollbar moves only its own pane without changing focus or the draft;
reaching the bottom resumes following new output.

With an empty prompt, Tab switches focus between the prompt and the view.
Drag the separator up or down with the left mouse button to resize the panes.
Space while the view is focused toggles between top/bottom and left/right panes.
In the vertical layout the conversation is on the left and the view is on the right.
Enter toggles a fullscreen view above the prompt and restores the previous split.
Drag the vertical divider left/right to resize; `v`/`V` grow/shrink the view in either
layout. Both panes keep at least one row or column. Each layout retains its size
across source changes and clamps it to fit when the terminal or prompt changes size.
Replies, pins, logs and thinking use `ui.markdown` and reflow to the pane width.
Markdown bold and italic keep their font attributes and add theme colors.
Set them with `/set ui.fgbold COLOR` and `/set ui.fgitalic COLOR`, or
`/theme color fgbold COLOR` and `/theme color fgitalic COLOR`. Colors accept
ANSI names, `rgb:RGB`, or `#RRGGBB`; `none` disables the added color while
preserving bold or italic. Bold's color takes precedence when both apply;
links and inline code keep their own colors. Built-in themes supply matching
values, and `/theme save NAME` saves both colors with the rest of the palette.
In the view, `j`/`k` or Down/Up scroll one row; `J`/`K` page down/up like
Page Down/Up. `v` moves the divider down one row (growing the view), and `V`
moves it up (shrinking the view). `q` closes the split, like `/view off`.
The mouse wheel scrolls the focused pane. `/` opens a search prompt in the focused
view: type literal text and Enter to highlight all matches and scroll to the first
hit. Escape or Ctrl+C cancels. `/highlight WORD` at the normal prompt and
`/set ui.highlight WORD` update the same saved setting, applying black text on white
in both buffer panes. Matching is case-sensitive and includes substrings. An empty
`/highlight` or `/set ui.highlight none` clears it. Search does not submit a model
message. Other typing and pasted text cannot change the view or submit messages. Tab returns to the prompt; completion still works
when it contains text. `/view off` closes the split. Switching to classic
mode also closes it. On very short terminals the view hides until both panes
fit. `/help view` lists the selectors and controls.

`/fork MESSAGE` copies the current tab's chat into a new tab and sends the
message there. `/fork` opens the copy ready for your next message.
`/tab fork TITLE` names the copy, and `/chat fork` opens the copy in the same tab.
Use `/view forks` to see the conversation tree. See
[Workspaces](workspaces.md#fork-a-conversation) for forking into another checkout.

Use `/thread` to open a child in the same tab with the focused conversation’s
pinned messages and last message, in order and without duplicates. It keeps
system and developer instructions and matching tool calls and results.
The child saves a snapshot of earlier conversation history. When `context_recall`
is enabled, a one-line instruction tells the child how to search that history.
Later messages in the parent stay in the parent.

Use `/thread MESSAGE` to give the child its first prompt, for example
`/thread Check the migration against the constraints we discussed`.
Use `/subagents parent` to return to the original conversation.

To create an idle child, use `/subagents fork [--empty] [TITLE]`. The `--empty`
option starts it with just the settings and system instructions. Run this
command from a child to create a nested session.

In buffer mode, a **↳ Subagents** row appears below the chat tabs when the
selected chat has subagents. Click **Main** or any agent to switch the transcript
and prompt. Each conversation keeps its draft and scroll position. The number
in parentheses counts direct children, so `#2→#4 Reviewer (1)` means agent #2
started #4, and #4 has one child. Scroll the row with the mouse wheel or click
`‹` or `›` to see more agents. **Main** stays on the left.

`/sessions` opens the clickable sidebar for the current tab in buffer mode.
The tree shows process states and marks the session receiving input. Use
`/sessions off` to close it or `/sessions pick` to switch with the keyboard
picker. `/sessions list` prints the tree. `/sessions PID`, `/sessions main`,
and `/job focus PID` also select a thread.
`/subagents parent`, `next`, and `prev` navigate the tree. Finished agents remain
selected, and sending another message starts another turn with their existing
history. `/copy`, `/last`, `/continue`, and transcript actions such as
`/msg log`, `edit`, `del`, and `/chat clear` use the selected agent. Transcript edits
require that agent's turn to have finished. Chat management commands such as
`/chat use` still select a saved chat.

Alt+1 through Alt+9 select slots, and Ctrl+Left/Right cycle through them without
submitting the draft. Extended keyboard protocols also support
Ctrl+Tab/Ctrl+Shift+Tab for sessions and Ctrl+1 through Ctrl+9 for chat tabs.
Session slots follow PID order and change when `/job clear` removes jobs.

The status strip uses one cell per agent: the selected slot number, `●` for a
running agent, `.` for an idle or finished agent, `‖` for a paused agent, and
`!` for one needing attention. For example, `[1●.]` means the parent is selected,
the second conversation is running, and the third is idle.

Saved conversations include their runtime settings and tool restrictions, so
they can accept new turns after restarting pmai. A stable conversation identity
keeps follow-up turns in one saved entry. Older job records without settings
remain available for inspection. Restoring a job never automatically restarts
the task that was running when it was saved.

## Commands

`/agent` manages definitions and `/job` manages processes.
The former `/agent` runtime subcommands remain compatibility
aliases. `/help agent` and `/help job` document each command family.

In buffer mode, omit the PID from `/agent pause` or `/agent resume` to
pick an eligible subagent. The same picker works with `/job`.

The tree includes running, queued, paused, finished, and restored records.
Existing state labels (`run`, `paused`, `queued`, `done`, `failed`, `killed`,
`stopped`, `approve?`, `input?`, and `blocked`) remain unchanged. Pausing a child
holds it and its descendants after their current step; killing requests
cancellation, rather than sending SIGKILL. The main chat cannot be paused with
`/job stop`; Ctrl+C cancels the most recently started shell turn. Restored
tasks never resume automatically; conversations saved with runtime settings
can start a new turn when selected.

```
/agent                       pick a primary agent in buffer mode
/agent list                  list saved definitions
/job                         running and saved process tree
/job tree                    same as /job; `tok` adds up every model call's input and output,
                              as a provider bills them, and `~` marks counts estimated from text
                              length because the provider reported none
/agent use ID                switch this chat to a setup
/agent describe ID TEXT      set the purpose a model reads when picking
/agent enable|disable ID     park a setup without deleting it
/agent add NAME MODEL GROUPS PROMPT   save a setup in one line (see doc/prompts.md)
/agent tools|model|prompt|provider ID VALUE   change one saved setup
/agent del ID                 drop a setup; subagent lists and the default follow
/edit agent [ID]              edit a setup as JSON in $EDITOR
/job log PID                 that process's transcript, saved ones included
/job pause [PID]             pause a subtree after its current step (also /agent pause)
/job resume [PID]            resume that subtree (also /agent resume)
/job kill PID [REASON]       cancel a process and everything under it
/job clear                   forget finished processes, and drop the ones saved with
                              this chat; the tree keeps only running ones
/job focus [PID|main]        switch input and the buffer to a conversation
/sessions [list|pick|off|PID|main]  browse or switch sessions in the current tab
/subagents fork [--empty] [TITLE]   fork into an idle child and switch to it
/thread [MESSAGE]             start a child with pins and the last message
/fork [MESSAGE]               copy the current tab's chat and send a message there
@PID TEXT                     one message to one process, focus unchanged
@2,3 TEXT or @2 @3 TEXT       one copy of the same message to each process
@* TEXT                       one copy to every active process in this session
/queue                        what is waiting for each process's next turn
/queue push [@PID[,PID...]] TEXT   queue without starting a turn; also accepts @2 @3
/queue push @* TEXT           queue for every active process
/queue force [PID]            interrupt current work and continue with queued prompts
/set ui.broadcast on|off      default unaddressed messages to @*; saved, default off
/queue pop [PID]              drop the newest queued message
/queue edit [last|INDEX]       edit a queued message (alias: /edit queue)
/queue del [PID]               pick a message in buffer mode, or clear the queue in classic mode
/queue clear [PID]             drop all matching messages
/queue squash [PID]            merge the focused agent's queued user messages into one
/set ui.subagents LEVEL       all | tools | stats | none
/tools enable|disable agents  allow or deny this agent the subagent_* tool family
/set delegation off|subagent      whether this agent may hand tool work to a child
/set limits.maxSubagents N        concurrent children (0 disables the family); more are queued
/set limits.maxSubagentDepth N    how deep the tree may go
/set limits.maxSeconds 10m        wall-clock cap on a run, children included (off to lift)
/set limits.maxTotalTokens 120k   token cap on a run (off to lift)
/set retry.attempts N             repeats of a failed model call; /set retry.delay 5
/set ctx.compact 120k             summarize older exchanges once the chat holds ~N tokens (default 64k)
/set ctx.background on|off       prepare adaptive briefs in the background (default on)
/set ctx.strategy cache|size|smart|tools|adaptive|rolling|inline|tool-loop|tool-loop-summary
/set effort LEVEL [TEXT]          use auto to adapt, default for provider policy, or a fixed level with guidance
/edit effortprompt                edit the shared criteria for automatic effort
/set use.agentsmd on              use applicable AGENTS.md files (off by default)
/set use.agentsmd ask             ask once per working directory before using them
/set subagents.strategy parallel  continue when any worker delivers a result (default)
/set subagents.strategy balanced  wait for the batch
/set use.plan off                 stop asking for a numbered plan before the first delegation (on by default)
/retry                            resend the last unanswered message with its attachments, leaving queued messages waiting (also /msg retry)
/continue                         run a paused, failed, or cancelled task on from where it stopped
/edit delegation                  edit the brief template
/edit worker                      edit the derived worker's instructions
/prompt user catalog                  lists templates and prompt shortcuts
```

Turning delegation on with no subagent budget would silently do nothing, so
`/set delegation subagent` raises `limits.maxSubagents` to 1 and says it did.

## Cost model

What delegation actually buys, for a task that reads six files:

| | inline | subagent |
|---|---|---|
| Main-transcript growth | 6 calls + 6 results (~4k tok) | 1 call + 1 result (~200 tok) |
| Model round-trips | 7 | 8 (one extra for the brief) |
| Cost of the *next* turn | carries all 4k | carries 200 |

The extra round-trip is paid once; the saved context is paid back on every
subsequent turn of the conversation. Delegation therefore wins on long chats
with bulky tools and loses on short chats with terse ones — which is why it is
a per-agent setting and not a global default.

## PocketMai (iOS) — not built yet

PocketMai does not read `MaiConfiguration`; it has its own `AppSettings` with
`ProviderKind`, `OpenAIEndpoint`, `SystemPrompt`, `BuiltInToolID`, and MCP
selections. So it cannot adopt `AgentDefinition` directly, and the preset idea
has to be expressed in its own vocabulary:

```swift
struct AgentPreset: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var name: String
  var description: String        // what it is for; also what a model reads to pick it
  var isEnabled: Bool            // parked, not deleted
  var provider: ProviderKind
  var endpointID: UUID?          // when provider is .openAI
  var modelID: String?
  var systemPromptID: UUID?
  var enabledTools: Set<BuiltInToolID>
  var enabledMCPServers: Set<UUID>
  var enabledMCPTools: Set<String>
  var toolCallingMode: ToolCallingMode?
  var reasoningLevel: ReasoningLevel?
  var maxToolCallsPerTurn: Int?
  var toolDelegation: AgentToolDelegation   // shared with MaiCore
}
```

The work is: those fields plus `agentPresets` and `selectedAgentPresetID` on
`AppSettings`; an `apply(_:to:)` that writes a preset onto a `Conversation` the
way the individual pickers do today; a settings screen that lists, reorders,
describes, enables, and duplicates presets; and a picker in the chat header so
switching setups is one tap instead of four screens. The description field is
what makes automatic selection possible later, exactly as it does in MaiCore.

This is not implemented. `PocketMai/Models/ChatModels.swift`,
`PocketMai/Stores/AppStore.swift`, and `PocketMai/Stores/PersistenceStore.swift`
— the three files it needs — are being rewritten in the working tree by other
work in progress, and landing a second large change into them would collide.

## What is deliberately not here

- **Processes do not survive a restart.** Pids are session-scoped. Persisting a
  half-finished child means persisting a provider connection, and a resumed
  child would answer a question the parent has forgotten. Within a session a
  chat keeps one pid across all its turns, which is what makes a background
  child started three turns ago still collectable.
- **Delegated agents receive a brief.** User-created forks and threads can
  also inherit a snapshot of the parent conversation.
- **No inter-sibling messaging.** `#2` cannot talk to `#3`. Coordination goes
  through the parent, which is the only process with the whole picture.
