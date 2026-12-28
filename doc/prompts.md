# Prompts and agent definitions

How system prompts are stored, how agents refer to them, and the one-line
commands that register a prompt, register an agent around it, give it tools,
and change any of that afterwards. Then the prompts that are messages rather
than instructions — user prompts, the builtin ones, and skills — and `$NAME`,
which sends any of them.

## Library tools in the iOS app

Enable **Prompts** under **Settings → Tools → Native** to offer `prompt_list`
and `prompt_read`. Turn off its **Read-only** option to also offer
`prompt_write`, which creates or replaces a system or user prompt. Select an
existing prompt by name or by the ID from `prompt_list`; edits preserve its
ID and existing selections.

Under **Settings → Tools → Skills**, enable **Library tools** to offer
`skill_list` and `skill_read`. Turn off **Read-only** to also offer
`skill_write`. New skills go into the app's library; edits update the existing
skill in its original folder and preserve metadata and supporting files.
Reading a skill through `skill_read` does not invoke it, and creating one does
not enable its `skills_*` invocation tool.

Both read-only options default to on and apply to all agents. Write tools
are omitted from model schemas and proxy listings while read-only is on,
and pending write calls are rejected. Library tools follow the usual group,
per-tool and approval settings. These options control the library tools;
manual editing in Settings is still available.

## Named system prompts

Every agent takes its instructions from one **named system prompt**. The
catalog lives under `prompts.system` in the configuration
(`~/.pmai/config/config.json`, with `~/.config/pmai/config.json` as a legacy fallback), and each
agent names the prompt it uses:

```json
"prompts": {
  "system": {
    "main": "You are a helpful, concise assistant.",
    "reviewer": "You review diffs and list only real defects."
  }
},
"agents": [
  { "id": "main",     "systemPrompt": "main",     "instructions": "You are a helpful, concise assistant.", "...": "..." },
  { "id": "reviewer", "systemPrompt": "reviewer", "instructions": "You review diffs and list only real defects.", "...": "..." }
]
```

`systemPrompt` is the reference; `instructions` is a copy of that prompt's
text, kept in step whenever the prompt changes, so a run needs no lookup and
readers that only know `instructions` keep working. Several agents may share
one prompt, and editing it changes all of them at once.

Two rules keep the catalog and the agents from disagreeing:

- **Loading**: an agent written without `systemPrompt` — an older file, or a
  hand edit — is given a same-named prompt holding its inline text. Where a
  prompt's text and an agent's copy differ, the prompt wins and the copy is
  refreshed.
- **Saving an agent**: its `instructions` become the text of its named
  prompt, and every other agent sharing that prompt is refreshed. So "edit
  this agent's prompt" and "edit the prompt" are the same operation, whether
  it happens through `/prompt edit`, `/edit agent`, or the iOS app; the
  helpers (`setSystemPrompt`, `assignSystemPrompt`, `upsertAgent`,
  `removeAgent` on `MaiConfiguration`) live in MaiCore so every host applies
  the same rules.

A prompt that no agent uses is fine — it waits in the catalog until an agent
is pointed at it. A prompt that is in use cannot be dropped until its agents
are moved.

## Commands

In the terminal buffer, `/prompt` opens a menu to view or edit the current
instructions, view or edit a saved system prompt, or assign one to the current
agent. The library shows which agents use each prompt. To give one agent
different instructions, create a separate prompt and assign it to that agent.
With line-based input, bare `/prompt` prints the current instructions.

```
/prompt list                 list system prompts and their assignments
/prompt show [NAME]          print current instructions or one named prompt
/prompt add NAME TEXT        create a prompt from one line (/prompt set NAME TEXT replaces)
/prompt edit [NAME]          edit or create one in $EDITOR (current agent's when omitted)
/prompt del NAME             drop an unused prompt
/prompt use NAME             point the current agent at a prompt (/prompt NAME does the same)
/agent prompt ID NAME        point another saved agent at a prompt
```

`/edit system [NAME]` and `/edit NAME` are the same as `/prompt edit`, and
`/edit prompt NAME` opens NAME whichever kind of prompt it is (a system
prompt or a user prompt); without a name it opens the current agent's system
prompt. The name is what the commands take everywhere; matching is
case-insensitive when that leaves exactly one candidate.

`/edit prompt recap` opens the built-in recap template. `/edit prompt compact`
and `/edit prompt tool` edit the generated task agents' system prompts, named
`compact` and `tool`. Older `task-compact` and `task-tool` prompt names migrate
automatically, keeping custom text and agent IDs. Existing unrelated prompt
names are preserved; a numeric suffix resolves collisions. `/edit compact`
edits the separate compaction template.

`/set effort auto` adapts reasoning effort as a task progresses. Use
`/edit effortprompt` (also `/edit prompt effort`) to view or change the shared
selection criteria in your editor. pmai stores the criteria in `prompts.effort`
and supplies the task excerpts and allowed labels separately. Clear the file
and save to restore the built-in criteria.
See [automatic reasoning effort](../MaiCore/README.md#automatic-reasoning-effort)
for the decision schedule, token costs and local fallback.

Tool-selection agents inherit the current chat's reasoning effort and guidance
when their effort is unset. `/agent effort ID LEVEL` gives one an independent
level; `auto` explicitly selects the automatic policy. `/set effort` reports the
effective tool effort, and `/model` marks inherited effort. Compaction defaults
to off unless its dedicated agent explicitly selects an effort.

## User prompts, builtin prompts, and `$NAME`

A **user prompt** is a message sent by name: text you send often, kept under
`prompts.user` in the configuration, next to the system prompts. Typing
`$NAME TEXT` at the chat prompt sends it with `TEXT` where its `$ARGUMENTS`
placeholder stands, or after the text, separated by a blank line, when it has
none — the way a skill takes its arguments. `$` by itself lists available
shortcuts.

```
> /prompt user add commit Write a commit message for the staged changes: $ARGUMENTS
Created user prompt 'commit': $commit [TEXT] sends it.
> $commit one line, imperative mood
```

```json
"prompts": {
  "system": { "main": "You are a helpful, concise assistant." },
  "user": { "commit": "Write a commit message for the staged changes: $ARGUMENTS" }
}
```

pmai offers six **builtin prompts** without configuration. The iOS app uses
the same list when it seeds user prompts. The prompts are `goal`, `newapp`,
`tldr`, `followup`, `qa`, and `verdict`. In pmai, a user prompt with the same
name replaces the builtin one. `/edit user tldr` starts from the builtin text,
and `/prompt user del tldr` brings the builtin back.

`$qa [FOCUS]` uses the conversation and reviewed code to ask and answer exactly
ten short questions about expected behavior, failure cases, assumptions, and
overlooked checks. Its output is only a bullet list, with one 🟢 (yes) or 🔴 (no)
per question. Questions are phrased so red identifies an unresolved issue or
verification gap; missing evidence is not treated as proof of a bug. `$followup`
offers lighter suggestions for what to ask next.

`$verdict` reviews unstaged changes, the last commit, or the branch's commits
and asks for a table with emojis and short bullet points.

`$NAME` looks the name up in this order: system prompts, user prompts,
builtin prompts, then **skills** (`doc`: `/skills`), which are sent whether
or not the current agent may call them as tools — the same as
`/skills prompt NAME [TEXT]`. A **system prompt** is not a message, so
`$reviewer` switches the current agent to that prompt (as `/prompt use`
does) and any text after the name is sent as it is.

In the terminal buffer, `/prompt user` opens a searchable picker for saved and
built-in user prompts. Enter prepares a send command in the input so you
can add arguments before sending. With line-based input, `/prompt user` prints
the same library. Use `/prompt user send NAME [TEXT]` when you want to send a
user prompt directly. It also works when a system prompt has the same name.
Quote names containing spaces in the send command.

```
/prompt user list                print saved and built-in user prompts
/prompt user send NAME [TEXT]    send a user prompt with optional arguments
/prompt user show NAME           print one user prompt
/prompt user add NAME TEXT       create a user prompt from one line (set replaces it)
/prompt user edit NAME           edit or create one in $EDITOR (/edit user NAME is the same)
/prompt user del NAME            drop a user prompt
/prompt user catalog             list shortcuts and templates ($ does the same)
```

`/prompt user NAME [TEXT]` also accepts shortcuts for compatibility. A message
that must start with `$` can be sent inside a `<<EOF` heredoc.

The iOS app keeps the same prompts under Settings: its system prompts and
user prompts are the same MaiCore types. Type `$` in the composer to autocomplete
system and user prompts, including the editable builtin prompts. `$name rest`
resolves through the same catalog; existing `/name rest` shortcuts still work.
`/` autocompletes app commands: `/btw QUESTION` asks a side question, and
`/version` shows the installed app's version and build without contacting a model.

## Registering an agent around a prompt

Two lines make a new agent: one for what it should be, one for what it may
use.

```
> /prompt add reviewer You review diffs and list only real defects.
Created system prompt 'reviewer' (no agent uses it yet; /agent prompt ID reviewer or /agent add picks it).
> /agent add reviewer - files,run reviewer
Added agent 'reviewer': openai, tool groups files, run, system prompt 'reviewer'. /agent use reviewer switches this chat to it.
```

`/agent add NAME MODEL GROUPS PROMPT [PROVIDER [BASE_URL]]` takes:

| argument | meaning |
|---|---|
| `NAME` | the agent's id; an existing id is updated in place |
| `MODEL` | a model name, or `-` for the provider's default |
| `GROUPS` | tool groups as `a,b,c` (`/tools` lists them), or `-` for none |
| `PROMPT` | a named system prompt that already exists (`/prompt list`) |
| `PROVIDER` | optional; defaults to the current chat's provider |
| `BASE_URL` | optional; with a new `PROVIDER`, registers an OpenAI-compatible endpoint |

The prompt must exist first — that is what makes it *named*: the same text is
never typed into two agents. An unknown tool group or prompt is refused with
the list of known ones, and nothing is saved. Saving does not switch the
chat; `/agent use NAME` does that (and starts the conversation over).

Tool groups are the unit of access. A group maps to the tool names it
contains, and the agent's `toolNames` is the union of its groups, so an agent
sees exactly what its groups give it — whatever its depth in the process
tree, and whether or not it delegates. MCP servers are the exception: their
tools reach every agent while the server is enabled.

## Changing a saved agent

Each of these changes one field, saves the file, updates the live runtime,
and — when the agent is the current chat's — updates the chat in place
without clearing the conversation.

```
/agent tools ID a,b,c        replace its tool groups
/agent tools ID +a,-b        add and remove groups
/agent tools ID -            clear them
/agent model ID MODEL        change its model (- for the provider default)
/agent prompt ID NAME        point it at another named prompt
/agent provider ID PROVIDER  move it to a configured provider
/agent describe ID TEXT     set the purpose a delegating model reads to pick it
/agent enable|disable ID    park it without deleting it
/agent del ID                drop it; subagent lists and the default agent follow
/edit agent [ID]             everything else, as JSON in $EDITOR
```

`/edit agent` shows the whole definition. Two fields need care: `id` must stay
as it is (`/agent add` creates another agent), and `instructions` is the text
of the prompt named in `systemPrompt`. Changing the text changes that prompt
for every agent using it; naming another existing prompt without touching
the text switches to that prompt; naming a prompt that does not exist creates
it from the text. Limits, `subagentNames`, delegation, streaming, and
generation options are edited there too.

`/agent del` refuses the current chat's agent — switch first — and says
when the removed agent's prompt is now unused, so `/prompt del` can follow.
The live runtime forgets the definition immediately; a run already using it
finishes with the copy it was given.

## The other templates

`/prompt user catalog` lists six templates. Each has a
built-in default; a custom text is saved under `prompts` in the
configuration, and clearing it in the editor restores the default.

| template | used by | must contain | edit with |
|---|---|---|---|
| `compact` | `/chat compact`, and autocompact (`/set ctx.compact N`) with a built-in focus on the task in hand | `{{transcript}}` (`{{focus}}` optional) | `/edit compact` |
| `smart` | `/set ctx.strategy smart`: summarize older evidence when the working context grows, using the compact model while keeping recent exchanges verbatim and saved history intact | `{{transcript}}` | `/edit smart` or `/edit prompt smart` |
| `recap` | `/chat recap`: short goals, actions/results, and pending tasks with emoji labels; uses the compact model and keeps history unchanged | `{{transcript}}` | `/edit prompt recap` |
| `delegation` | the brief a child agent receives | `{{task}}` (`{{context}}`, `{{output}}`, `{{agent}}`, `{{cwd}}` optional) | `/edit delegation` |
| `worker` | the derived `<agent>.worker` instructions | — | `/edit worker` |
| `memory` | `/memory learn` merges notes using the compact model and saves them after summarization succeeds | `{{transcript}}` (`{{memory}}`, `{{focus}}` optional) | `/edit memory-prompt` |

See `doc/agents.md` for what the delegation and worker templates do.

## Skills on iOS

Open **Settings → Tools → Skills** to import a folder containing `SKILL.md`,
inspect its instructions, and enable or disable it for the selected agent.
Supporting files are copied with the folder. Imported skills live in
`FilesData/.pmai/skills`; skills in the chat's working folder take precedence
when Files workspace access is enabled. Use **Reload Skills** after editing
files externally. A skill with `disable-model-invocation: true` is shown but
cannot be enabled as a tool.

Each enabled skill is a `skills_NAME` tool, available to ordinary model
selection, the tool proxy, and System One's smart tool selector. Calling it
loads its instructions; the other enabled tools perform the work. Enable
Files tools to read supporting files, and keep those files in the selected
workspace when using a custom working folder. Loading a skill does not grant
access to disabled tools or allow shell execution on iOS.

**Skill approval** follows tool approval by default. Choose **Ask** to confirm
skills even while other tools use yolo, **Yolo** to load them without a prompt,
or **Smart** to use the configured approval agent. The confirmation sheet lets
you accept the proposal, cancel it, or pick another enabled skill. Cancel
rejects the call; Stop interrupts the run. Native call IDs and task arguments
are preserved when choosing a different skill.

The Tools section of backup/import includes imported skill folders, their
supporting files, and the selected agent's enable/approval settings. A pmai
archive containing only skills can also be imported through Tools; enable the
imported skills from the Skills menu afterward.
