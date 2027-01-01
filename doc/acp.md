# ACP and MCP

For a standalone WebSocket gateway, the iOS remote frontend, and optional
Tailcat routing, see [Remote ACP agents](tailcat.md).
For message pins and deletion, custom context, additional MCP servers, skills,
and system prompts with Claude/Codex, see
[Context, tools, skills, and prompts through ACP](acp-context.md).

pmai speaks the [Agent Client Protocol](https://agentclientprotocol.com) — JSON-RPC
over stdio between an editor and a coding agent — in both directions, and serves
[MCP](https://modelcontextprotocol.io) as well. All three ride one transport in
`MaiCore/Sources/MaiACP`; only the method vocabulary and the peer's handlers
differ.

## Host battery

After initialization, `_pmai/battery` accepts empty parameters and returns
`{"percent":15,"pluggedIn":false}` or `{}` when unavailable. No chat is required.
Clients also treat method-not-found as unavailable. Connected views refresh
once a minute. Green indicates external power. On battery, the icon uses the
normal text color above 30%, orange at 16–30%, and red at 15% or below.
Low charge triggers an in-app warning while using the host.

## The one idea

**A remote ACP agent is a `ChatProvider`.** That is the whole design. An ACP
connection answers `complete` the way an LLM backend does, so an
`AgentDefinition` pointing at it flows through `AgentRuntime`, `/agent`,
subagents, delegation, and memory with no special case anywhere. MaiCore discovers the agent's models, selects them, and streams reasoning,
replies, and native tool activity. Local ACP agents can also call enabled pmai
tools over a session-scoped MCP bridge.

The mirror image is just as thin: **the ACP server is an adapter over
`AgentRuntime.run`**. `session/prompt` becomes one run, provider deltas become
`session/update` notifications, and a tool that needs approval becomes a
`session/request_permission` the editor answers.

```
                 MaiACP
  ┌────────────────────────────────────┐
  │ StdioJSONRPCTransport  (stdio/pipes)│
  │ JSONRPCPeer            (correlation)│
  ├───────────────┬────────────────────┤
  │ ACPProvider   │ ACPServer          │  ACP, both directions
  │  (agent →     │  (pmai → editor)   │
  │   provider)   │                    │
  │ ACPClient     │ MCPAgentServer     │  MCP: pmai as one tool
  └───────────────┴────────────────────┘
```

For persistent per-project Docker/Podman workers, see [Project boxes](boxes.md).
Remote launchers (`ssh`, `docker`, `podman`, `vagrant`, `chroot`), WebSocket peers,
and providers with `remoteCwd` no longer receive host files or tools by default.
`options.isolated: true` enforces both restrictions for custom wrappers even if
`readClientFiles` or `forwardTools` was enabled.

## pmai as a server

For phone and CLI clients, run `/remote serve` inside the REPL. It uses Forwiroh
by default, shows a pairing QR, and shares all indexed projects. Approve the
device request and then the ACP chat request with `/remote accept`;
`--path PATH ...` optionally limits the shared directories. Use
`--protocol local` for direct LAN access. `/project list` lists and switches the same
project index.
See [Remote ACP agents](tailcat.md) for pairing and host management.

With an updated host and iOS app, a remote chat reconnects automatically after
network loss or returning to the foreground. The host keeps its tool loop and
pending approvals alive while the phone is disconnected. Stop cancels the turn;
Disconnect detaches the phone. New Chat opens another session while the current
one continues. Type and send during a response to inject input at the next model
turn. In Chat Settings, enable **Review Tool Calls** to review, edit, allow or
reject tool parameters before execution, including tools the host normally
approves automatically.

`/remote serve` enables resumable workers for clients that send a stable UUID in
`initialize.params._meta.pmai.resumeId`. The gateway scopes this ID to the paired
credential, remaps request IDs across sockets and replays pending permission
requests after `session/load`. It never resends a prompt. Detached idle workers
expire after five minutes; running turns remain until completion, explicit Stop,
credential revocation or server shutdown. Standard clients keep their existing
connection lifetime. `_pmai/session_state` updates carry a `running` boolean;
`_pmai/session/inject` accepts `{sessionId, text}` when the advertised
`agentCapabilities._meta.pmai.injection` version is 1. Older hosts still connect,
but need updating to support injection and detached execution.

```
pmai --acp     # serve pmai as an ACP agent on stdio (for Zed, JetBrains, …)
pmai --mcp     # serve pmai as an MCP server: one tool that runs the agent
```

Both read stdin and write the protocol to stdout; diagnostics go to stderr, so
nothing pollutes the JSON-RPC stream. The served agent is the one the config
selects (`defaultAgent`, or `--agent ID`), with its full tool set, subagents,
and limits. In ACP mode a tool that needs approval is forwarded to the editor as
`session/request_permission`; the terminal approval handler delegates to the
client, so the same runtime serves the REPL and an IDE unchanged.

Point an editor at `pmai --acp`. Point another agent or an MCP client at
`pmai --mcp`; it sees a single tool named after the agent that takes a `prompt`.

## ACP providers in the normal prompt

### Antigravity demo

Antigravity CLI is Google's successor to Gemini CLI for individual users.
[Google's migration announcement](https://developers.googleblog.com/an-important-update-transitioning-gemini-cli-to-antigravity-cli/)

Install `agy` and sign in once with `agy acp --login`. pmai's built-in
`agv` entry launches the native `agy acp` server over stdio and reuses that
sign-in. [Antigravity CLI ACP setup](https://antigravity.google/docs/cli/acp/)

Start `pmai` and enter these lines:

```text
/agent acp add agv
/model list agv
Write a Python function that returns the first duplicate in a list. Reply with code only and do not use tools.
```

`/agent acp add agv` saves the provider and selects Antigravity for this chat.
In a run with `agy` 1.5.25, `/model list agv` listed `gemini-4-hydrogen` and
Antigravity returned:

```python
def first_duplicate(items: list):
    """Return the first duplicate element encountered in items, or None if none exist."""
    seen = set()
    for item in items:
        if item in seen:
            return item
        seen.add(item)
    return None
```

Use `/model agv::MODEL_ID` to choose a model from your own list. Once registered,
you can also select the agent from the shell with `pmai --agent agv "your prompt"`.

To use Antigravity as the provider for your current agent, run
`/provider add acp agv` and then `/provider use agv`.

### Other ACP agents

For Claude installation, model selection, reasoning effort, and disabling commit
attribution, see [Claude Code through ACP](claude.md).

For a one-command setup inside pmai, choose either:

```
/agent acp add claude
/agent acp add opencode
```

Each command saves the ACP provider and a same-named agent, then selects that
agent for the current chat. Install the corresponding executable in your shell
first:

```sh
npm install -g @agentclientprotocol/claude-agent-acp
npm install -g opencode-ai
```

Authenticate Claude with its own CLI before connecting. For OpenCode models
that require credentials, configure them in OpenCode. See the
[Claude adapter](https://github.com/agentclientprotocol/claude-agent-acp) and
[OpenCode ACP setup](https://opencode.ai/docs/acp/).

Once installed and authenticated, these shell one-liners also make the agent
the default for future pmai runs, then exit:

```sh
printf '/agent acp add claude\n/agent default claude\n/exit\n' | pmai
printf '/agent acp add opencode\n/agent default opencode\n/exit\n' | pmai
```

To add an OpenCode provider and keep the current agent's settings, run this
in your shell after installing OpenCode. It selects Big Pickle, a free model
available without an API key while OpenCode offers it. [OpenCode model list](https://opencode.ai/docs/console/models/)

```sh
printf '/provider add acp opencode\n/model opencode::opencode/big-pickle\n/exit\n' | pmai
```

In the REPL, these are the two setup commands:

```
/provider add acp opencode
/model opencode::opencode/big-pickle
```

Run `/provider add acp` to see all built-in names and `/help provider add`
for setup options.

Use the model IDs returned by `/model list`. Agents with no model catalog expose
one default entry named after the provider. Model selection supports both
`configOptions` and the older `models` / `session/set_model` API.

ACP turns have no default time limit, since one turn can include a long tool
loop. Use `/set acp.timeout 30m` to limit each turn to 30 minutes,
`/set acp.timeout off` to remove the limit, and `/set acp.timeout` to see it.
The setting is saved for the selected ACP provider and applies to new requests;
each request starts a fresh timer. It is separate from `/set limits.maxSeconds`,
which limits the whole run. `/reset acp.timeout` restores the default of off.
The provider's top-level `timeout` stores the duration in seconds; absent or
`null` means no turn limit.
Cancellation and configured runtime deadlines still stop the run. Failed ACP
prompts are not retried automatically because tools may already have executed.

`/set effort LEVEL` selects the agent's advertised `thought_level` setting
after selecting the model. Claude calls this setting `effort`; Codex calls it
`reasoning_effort`. pmai uses a supported level: `max` selects the highest
available level, and other levels fall back to the nearest lower level (or
the lowest available level). Positive levels keep reasoning enabled when the
agent offers that choice. `/set effort default` restores the session's original
setting or the adapter's explicit default choice when available. With
`/set effort auto`, pmai estimates effort locally for each request so the
managed session receives only the user's task. Agents without an
effort selector receive prompt guidance only. Other generation settings such
as temperature and token limits have no standard ACP control and remain
managed by the external agent.

The CLI status prompt shows the configured effort beside `provider::model`, for
example `codex::gpt-5 [high]`. `/set effort` changes it for the next turn.

### Native subagent jobs

Recent Claude and Codex adapters support ACP's
[Subagent Sessions proposal](https://agentclientprotocol.com/rfds/subagents).
pmai negotiates `clientCapabilities.subagents` and registers each announced child
in its existing job tree, including nested and reused child sessions:

```
/job
/job log PID
/job focus PID
/job cancel PID
```

Child text, reasoning, tool activity, and reported inter-agent messages stay in
that child's transcript. Focusing a native child opens its conversation for
inspection; the status prompt uses its reported model and effort when available.
Cancellation targets the child's ACP session, only when its adapter advertises
the `cancel` capability. The job stays active until the adapter reports that its
work ended. Cancelling one child does not cancel the parent prompt.

The proposal permits individual cancellation, but not direct child prompts,
pause/resume, or changing a child's model or effort. pmai reports those controls
as unavailable and excludes native children from message broadcasts. Their
parent still chooses their configuration and concurrency; pmai's subagent limits
apply to pmai-managed children. Update older adapters to expose native children;
pmai cannot list work an adapter does not report.

Saved native transcripts remain inspectable after restarting pmai. A disconnected
adapter leaves unfinished jobs marked interrupted with an unknown remote state;
pmai does not claim the remote work was cancelled.

Claude and Codex use adapters; install them and authenticate with their own CLI:

```
npm install -g @agentclientprotocol/claude-agent-acp @agentclientprotocol/codex-acp
```

A custom command or SSH connection works too:

```
/provider add acp worker /path/to/agent --acp
/provider add acp workstation ssh user@host codex-acp
/provider add acp remote --url wss://host/acp --cwd /work/project --token-env ACP_TOKEN
```

`/provider add` saves only the provider; your current agent keeps its instructions,
tools, and settings. `/agent acp add` additionally creates and selects an agent.
Both use the same MaiCore provider implementation. For SSH, set
`options.remoteCwd` to the remote workspace's absolute path with `/edit provider
workstation` when it differs from your local path.

An ACP provider completes its own tool loop. pmai displays its completed answer
directly, including when `/model` assigns the ACP provider to every task model.
Text tool modes inherited from another provider do not wrap ACP prompts.

`/set acp.context agent` (default) keeps the external conversation;
`/set acp.context replace` starts each turn with a fresh session seeded from
pmai's prepared conversation, so message edits, deletions, and compaction
affect the next request. `/set acp.prompt replace` installs pmai's instructions
as the native base prompt for supported adapters; `agent` preserves the native
base prompt and sends pmai instructions as user text. Both choices are saved in
the selected provider's `options.context` and `options.prompt`; `/reset` restores
`agent`. See [context and prompt replacement](acp-context.md) for native adapter
requirements, remote limits, and the text handoff format.

Local agents receive pmai tools through a loopback HTTP MCP endpoint. Tools still
use maiCore's validation, approvals, working directory, offline rules, and run
budgets. `/tools` changes their exposure as usual. The ACP adapter must advertise
HTTP MCP support. The endpoint accepts calls only during an active prompt, and
cancels outstanding tool calls when that prompt finishes or is cancelled.

ACP-native tools execute inside the external agent. Their progress appears in
chat, including parameters supplied in later tool updates; the final arguments
are retained in the transcript. Non-object inputs appear as `input=...`.
pmai never executes those notifications again. Their permissions and
limits belong to the agent. `/tools off` disables pmai tools, not native agent
tools. ACP has no standard endpoint to enumerate or disable arbitrary native
tools. Remote agents use their own host tools; configure additional MCP servers
in the provider's `options.mcpServers`. For SSH, that list is evaluated on the
remote host and pmai tool forwarding is disabled. For custom remote wrappers,
set `options.forwardTools` to `false` to avoid offering a local loopback endpoint.

A failed prompt is not retried automatically because the agent may already have
performed side effects. Authentication failures are reported with adapter stderr.

## pmai as a client — ACP agents as agents

An ACP provider stores its command line in a provider record; no new schema:

```json
{ "id": "agv", "kind": "acp", "displayName": "Antigravity",
  "options": { "command": "agy", "args": ["acp"] } }
```

Any `AgentDefinition` whose `provider` is that id is now an ordinary agent:
select it with `/agent use agv`, spawn it as a subagent, or let a delegating
agent pick it. The REPL builds these for you:

```
/agent acp list                     # the builtin catalog, marked ✅ installed / ❌ not
/agent acp add agv                  # register a known agent (command from the catalog)
/agent acp add myagent mycmd --acp  # register a custom one by command
```

`/agent acp add` writes the provider and a same-named agent, registers both
live, and selects the agent for the current chat.

### Catalog

Antigravity (`agv`), Gemini CLI (`gemini`), Qwen Code, OpenCode, and Goose
speak ACP natively. Claude Code and Codex run through adapters:

```
npm install -g @agentclientprotocol/claude-agent-acp   # claude
npm install -g @agentclientprotocol/codex-acp          # codex
```

An entry with the same id in the configuration overrides the builtin. Every
agent must be authenticated with its own CLI once before it can be driven.

### Permission and files

`options.permission` decides how pmai answers an agent's
`session/request_permission`: `allow`, `reject`, or `auto` (approve read-only
kinds — read, search, fetch, think — and reject the rest; the default). Locally launched agents can request `fs/read_text_file` from the host;
remote launchers do not receive this capability by default. Writes are declined.

### File browsing from PocketMai

Open **Files…** from a chat's title menu, or long-press a local folder or remote
project and choose **Browse Files…**. Both locations use the same browser. It
starts in the chat's working folder or the selected remote project; **Choose
Local Folder…** opens the system folder picker for another on-device location.
Navigate folders, filter names, show hidden files, and copy file or folder paths.
**New Folder** creates a directory; **Upload Files** imports one or more files
from Files. Existing names require explicit replacement. Long-press a file to
preview it or choose **Download…**, then pick a destination in Files.

Quick Look previews supported formats. Other files show UTF-8 text or hexadecimal
bytes. Files larger than 16 MiB preview their first 64 KiB; binary fallback displays
up to 4 KiB. Download always transfers the complete file. Local browsing works
offline; remote browsing needs an approved, connected host and Airplane Mode off.
Browsing uses its own connection and does not create or run a chat.

ACP's standard [filesystem methods](https://github.com/agentclientprotocol/agent-client-protocol/blob/main/docs/protocol/v1/file-system.mdx)
let the agent access files on the **client**. For a phone accessing the **worker**,
pmai uses the protocol's [custom method and capability mechanism](https://agentclientprotocol.com/protocol/v1/extensibility).
The server advertises `agentCapabilities._meta.pmai.workspaceFiles: 1` and
handles `_pmai/workspace/files` with `{cwd, request}`:

| Operation | Request fields | Response |
| --- | --- | --- |
| `list` | `path`, `offset`, `limit`, `showHidden` | `listing`: root, path, writeEnabled, entries, nextOffset |
| `read` | `path`, `offset`, `limit`, optional `version` | `chunk`: base64 data, size, version |
| `mkdir` | `path` | Empty result |
| `uploadBegin` | destination `path`, `overwrite` | `transferID` |
| `uploadChunk` | `transferID`, sequential `offset`, base64 `data` | acknowledged `bytes` |
| `uploadFinish` | `transferID`, final `offset` | committed `bytes` |
| `uploadCancel` | `transferID` | Empty result |

`WorkspaceFileRequest` and `WorkspaceFileResponse` in `MaiStandardTools` define
the complete Codable payload. Reads and upload chunks are limited to 512 KiB;
listings return at most 500 entries per page. Download versions detect changes
between chunks. Uploads use private staging files, publish only after completion,
and clean up on cancellation or disconnection.

The local and worker services reuse the CLI Files tools' path resolver, including
symlink checks. The worker validates `cwd` against its served paths, keeps file
operations inside that project, and honors saved Files access rules and
`filesWriteEnabled`. Denied paths are omitted from listings. `ask` paths remain
inaccessible to direct browsing until the host explicitly allows them; browsing
has no agent session for a tool approval. Read-only listings disable New Folder
and Upload in the phone interface. Hosts that lack the extension report that
an updated pmai is required.

## Design notes

- **Sessions are keyed by working directory and pmai session ID.** `ACPProvider`
  pools clients using both, so separate chats and working directories have
  separate clients. Each client keeps its child process and ACP session across
  turns, so the agent keeps its context.
- **The runtime hands over the whole transcript each turn, but the ACP agent
  keeps its own.** The provider normally sends only newly appended user text.
  In the default `acp.context agent` mode, local pins and assistant/tool message
  edits do not update that remote history. `replace` starts fresh each turn;
  see [context management limits](acp-context.md#pins-deletion-and-the-two-histories).
- **No model schema crosses the boundary.** An ACP agent carries its own tools,
  so MaiCore never offers it a tool definition — tool calling stays remote.
- **Host workspace data stays behind a repository.** `ACPWorkspaceRepository`
  supplies folders and durable chats without coupling `AgentRuntime` to CLI or
  iOS persistence. The CLI exposes its `AgentHome` projects and saved chats through
  this adapter. `session/list` discovers them; `session/load` restores history.
  Persistent ACP session checkpoints retain interruption state and exclusive
  leases; browsing a host does not create a session. See [Remote ACP agents](tailcat.md).
