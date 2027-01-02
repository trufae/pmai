[Documentation](README.md) · [Project home](../README.md)

# Install and configure pmai

## Install

Install the **pmai CLI** on macOS, Linux, or Android:

```sh
curl -fsSL https://raw.githubusercontent.com/trufae/pmai/main/www/install.sh | sh
```

No root needed. The installer selects the release for your platform, verifies its
SHA-256 checksum, and chooses a writable install directory. Update with `pmai -U`.
Linux releases are fully static builds that run on both glibc and musl
distributions. See the [installer](../www/install.sh) for custom install paths and
version selection.

On **Windows** (PowerShell 5.1 or 7):

```powershell
irm https://raw.githubusercontent.com/trufae/pmai/main/www/install.ps1 | iex
```

The [Windows installer](../www/install.ps1) selects x64 or ARM64, verifies the
SHA-256 checksum, and installs the executable and runtime DLLs in
`%LOCALAPPDATA%\Programs\pmai` without administrator privileges. It adds that
directory to your user PATH and the current PowerShell session. Update with
`pmai -U`. Set `PMAI_INSTALL_DIR` for a custom directory or
`PMAI_VERSION` for a specific release tag.

## Choose a provider and run prompts

Run `pmai`, add your provider, and choose a model. For a local Ollama server
already running with a downloaded model:

```text
/provider add local http://127.0.0.1:11434/v1
/model list local
/model local::MODEL_FROM_THE_LIST
```

The selection is saved for future runs. You can also use
[ChatGPT sign-in](#use-your-chatgpt-subscription), a remote API, or native
[Apple Intelligence and MLX providers](../MaiCore/README.md).

To use an installed, authenticated coding agent over ACP, enter
`/agent acp add agv`, `/agent acp add claude`, or `/agent acp add opencode`
inside pmai. Each command saves and selects the agent.
See the [Antigravity demo](acp.md#antigravity-demo) and
[ACP setup for other agents](acp.md#other-acp-agents).
The [Claude guide](claude.md) covers installation, model selection, reasoning
effort, and disabling commit attribution.
Use `/provider list` to list connections and `/provider del ID` to remove an unused
one. `/help provider` opens the provider reference and `/help -t provider` prints
setup options, credentials, and examples.

```sh
pmai "explain this project"
pmai -q commit
pmai --progress "review this project" > review.md
git diff | pmai --stdin "review this change"
cat file.c | pmai -i -q "find bugs in this code"
pmai --vim install
```

For a one-shot prompt like `pmai commit`, pmai prints the selected
`agent@provider::model` to stderr before any tool calls. Use `-q` or `--quiet`
to see only the final reply. Tools still run and can ask for approval.

With a prompt argument, pmai reads piped or redirected input through EOF and
attaches it to that prompt as `stdin.txt`. Empty input is ignored. Use `-s`
or `--stdin` to require an attachment. Without a prompt argument, `pmai -s`
reads the attachment first and then opens the REPL on your terminal.

Use `--progress` for live model-turn, tool, and message feedback on stderr while
stdout contains only the final reply. It also works in the REPL and with redirected output.

In Vim, select lines and press `m` to choose a prompt, review the reply, and apply
it. Use `pmai --vim update` to refresh the integration or `pmai --vim uninstall`
to remove it.

## Exploring commands

In buffer mode, `/help` or `/?` opens the help browser. Use `/??` for an
alphabetical list. Try `/chat?`, `/chat new?`, `/set ui.?`, or `/set ui.tools?`
to jump to a topic. A second question mark opens the full reference directly.
Only known command paths use this shortcut. Questions in ordinary messages
and free-form arguments stay literal.

Press F1 while typing a command to look it up without submitting your draft.
On a setting, press v for available choices, e to prepare an edit, or r to
prepare a reset. Review the command in the prompt before pressing Enter.

Press `/` to search across commands, settings and shortcuts, or start with
`/help scroll`. Move with arrows or j/k, press Enter to open a topic and Esc
to go back. Tab inserts the selected command for editing without running it.
Press q outside the search field to close. Wide terminals show a live preview.
Page Up and Page Down scroll long documentation.

Classic mode, pipes and redirects use text. Use `/help -t chat` to print the
full reference in any mode, or `/help -t chat > chat.txt` to save it.
Existing scripts can still use `/longhelp`.

## Incognito chats

Run `pmai -i` to open an incognito chat, or use `pmai --incognito "your question"`
for a single reply. Enter prompts after starting `pmai -i` to keep the prompt
text out of your shell's command history.

- **Mac** — Choose **Workspace Tools → Conversation Details → New Incognito Chat**
  or press ⌥⌘N.
- **iOS** — Tap the chat title and choose **Chat Settings → New Incognito Chat**.
  If the title is hidden in landscape, touch and hold **New Chat** to find
  **Chat Settings**.
- **GNOME** — Click the lock in the sidebar.
- **Android** — Choose **New Incognito Chat** from the chat list menu.

An incognito chat uses a model provider directly and keeps its transcript and
draft in memory until you close it. It has no project or folder, and starts
with previous chats, saved memory, project instructions, and tools disabled.
Follow-up messages can refer to earlier turns in that same incognito chat.
With a hosted model, the provider still receives your messages. Use an on-device
model to keep inference on the device.

## Project storage

Project data uses an existing `.pmai` directory when present. Otherwise chats,
settings, memory, todos, skills, and the vector index live under
`~/.pmai/projects/<project-id>/`, outside the checkout so `git clean -xdf` cannot
remove them. `--home DIR` or `PMAI_HOME` relocates the central store; for example,
`PMAI_HOME=~/.config/pmai` uses `~/.config/pmai/projects/`. Create `.pmai` before
first opening a project to choose local storage. Existing local data stays in
place and is still vulnerable to repository cleanup; it is not migrated automatically.

## Terminal meters

The CLI adds bars to ordinary Markdown when there's room. For example,
`Progress: 75%`, `- Memory: 4 GB / 16 GB`, and `12 of 20 completed` keep their
numbers. A checklist of two or more tasks gets a completion summary. Tables
can use percentage columns, fractions under headings such as `Done`, or
`Used` and `Total` columns with matching units. No special syntax is needed.
The bars stay out of saved messages, exports, and piped output.

Use `/usage` to see context used, provider quota left when available, and
the local input/output token split. During a run, `/set limits.` also shows
counts against configured tool, turn, and token limits. In buffer mode,
click the context bar for token counts. A partial context estimate has
no bar. During `/vdb index`, the status line tracks files inspected.

The default `/set ui.meters auto` requires eight free cells for a bar.
Use `on` to allow four cells or `off` to hide meters. Try
`/set ui.meterstyle thin` or choose from `solid`, `thin`, `segmented`,
`compact`, `braille`, and `ascii` in the `/set` picker. For bounded settings
such as `ui.usagewarn`, use the arrow keys or +/- to adjust the value,
Enter to save, and Esc to go back.

## Tool display

Consecutive tool calls in iOS start collapsed into one tappable row with the call
count and elapsed wall time. Expand the row to access the usual individual calls.
Old chats without recorded timings show “time unavailable”.

In the CLI, `/set ui.toolgroups on` switches to buffer mode and shows consecutive
tool calls in one clickable row with the latest tool's icon, name, and purpose
when supplied. The row shows the call count and elapsed time. When space permits,
it also shows the run's average generation speed in `tok/s` through the latest tool request.
Tool execution time is excluded. A `~` marks an estimated rate.
Click the row to expand the calls and read each supplied reason above its
arguments. Click again to collapse the group.
Click an individual call to see all its arguments and its full output, wrapped
to the pane width. Click the call or its output again to restore the preview.
This also works in `/view tools`.
`/set ui.toolgroups off` restores individual rows. Use `/set ui.tools 3` for up
to three result lines per expanded call, or `/set ui.tools 0` for call details
only. The status bar shows the current prompt's elapsed time at the right,
including time spent awaiting approval.

For less clutter, try `/set ui.tools live` for the current action or
`/set ui.tools working` for a single italic *working...* line. Both enable
buffer mode and remove the line when the turn ends. You can still inspect
the calls with `/view tools`. To keep one row of icons per activity without
a box, use `/set ui.tools icons` in buffer mode.

By default, the status bar shows only “Thinking…” while reasoning arrives.
Activity keeps each complete passage between tool calls. Use
`/set ui.thinking activity` to select this mode and enable buffer mode.
When Activity fills the pane, its ▾ stays at the top. Scroll with the wheel
or Page Up/Down, or drag the scrollbar. If the pane has no scrollbar, one
appears on the right border of Activity. Click the header to fold the block.
In `activity` and `full` modes, the folded block shows the last five rows of
the latest completed thought, or the whole thought when it fits.
Click the scroll percentage in the status bar or a view footer to jump to the
bottom of that pane and follow new output.

In buffer mode, 🤖 agent updates and each `/btw` answer have their own clickable
headers. Fold them independently and use `/job log PID` for the full agent log.

For a live preview in the status bar, choose `line`, `three`, `five`, or `full`.
These keep the last one, three, five, or all rows between calls, including
reasoning from an assigned tool agent when the provider supplies it.
With `/set ui.thinking status`, reasoning stays hidden between calls and
adjacent calls remain grouped. Use `/view thinking` to read the full reasoning
in a separate pane and `/view off` to return.

Use `/set ui.toolcalls first` to read the complete
first line of tool arguments, wrapped to the terminal width, or
`/set ui.toolcalls 5` to show the first five
source lines of each argument (including heredoc scripts). Hidden lines are
counted after the preview. `/set ui.toolcalls truncate` restores the default
single-row previews clipped to the available terminal columns. Result previews
follow the same rule: `/set ui.tools N` shows N screen rows, each clipped to the
width, while `/set ui.tools all` wraps long lines instead. Resizing the
terminal updates existing previews in buffer mode. This setting is saved;
`ui.tools` controls result visibility separately, and `ui.tools icons` keeps calls
as icons.

In buffer mode, slash commands stay out of the conversation. Up to three
recent confirmations appear in the upper-right corner of the chat for four
seconds each. Click the box to dismiss them. Queries such as `/set ui.scroll`
and errors remain in the transcript. Classic mode and redirects keep the
regular text output.

In buffer mode, click the summary of a GitHub-style `<details>` block in
a completed reply to show or hide its contents. Blocks with `open` start expanded.

`/tools` lists groups in an aligned table with shared mode and call-count columns;
`/tools full` adds each group's individual tools. Terminal Markdown tables are
frameless by default to save space. Use `/set ui.tableborders on` to draw frames
and separators, or `off` to remove them. This applies to command output and
replies, including existing tables in buffer mode.

## Use your ChatGPT subscription

In iOS Settings → Providers, add a provider, choose **ChatGPT subscription** in
the API picker, then tap **Continue with ChatGPT**. Select an available model
after signing in. Add separate providers for different accounts or workspaces.

In the pmai CLI REPL:

```text
/provider add chatgpt --kind chatgpt
/provider login chatgpt
/model list chatgpt
/model chatgpt::MODEL_FROM_THE_LIST
```

The provider kind is `chatgpt`. API-key connections use `openai`; existing JSON
using `openAICompatible` still loads and is saved with the new name.
Eligible requests use your ChatGPT plan through
the Responses API; no API key or Codex CLI is needed. Plan limits and account
eligibility apply. [Manage usage](https://chatgpt.com/settings/usage).
Use `/provider status chatgpt` to inspect the account and `/provider logout chatgpt`
to sign out. Credentials stay in the iOS device's Keychain or owner-only files
under `$PMAI_HOME/chatgpt` (`~/.pmai/chatgpt` by default); provider exports do not
include them. Sign in independently on each device. This provider supports text,
images, files, and pmai tools; audio and hosted Responses tools are unavailable.
