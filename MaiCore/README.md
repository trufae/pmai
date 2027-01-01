# MaiCore

`pmai --vim install|update|uninstall` manages the bundled
[Vim integration](../doc/vim.md) without needing a checkout. Select lines and
press `m` to choose a prompt, review pmai's reply, and apply it to the buffer.

Task-specific models are configured through saved agents in both pmai and iOS. See [providers, agents, and task defaults](../doc/task-agents.md) for `/model -compact`, `/model -tool`, `/model -btw`, persistent CLI overrides, and the iOS workflow.


MaiCore is the provider-neutral agent runtime shared by the `pmai` command-line
client and PocketMai. Concrete integrations are separate products:
`MaiOpenAI`, `MaiLocalProviders`, `MaiMCP`, and `MaiVisionOCR`.
`MaiLocalProviders` owns the Apple Foundation Models and MLX engines used by
both hosts, including availability checks, streaming, and model loading.
Each registers through the same plugin API available to third-party providers. Together they support structured
message content, multimodal requests, native tool calls, approvals, MCP
Streamable HTTP servers, CLI-only stdio MCP processes, and bounded child agents.

The `MaiCLI` executable target lives in `Sources/MaiCLI`, separately from the
shared `MaiCore` library target. Its `MaiCLI.swift` is only the entry point:
`Startup/` assembles the runtime and loads configuration, `REPL/` owns session
state and the event loop, `REPL/Commands/` implements command families,
`Terminal/` owns input and rendering, and `Servers/` hosts remote protocols.
Command help and example configuration have their own files so their edits do
not share a compilation unit with the event loop. Keep command-local helpers
private; declarations shared between these files remain internal to `MaiCLI`.
The mobile apps consume library products and do not depend on this target.

Agents without configured instructions use `SystemPrompt.defaultInstructions`:
a short prompt focused on completing the task, targeted tool use, and verification.
Explicit prompts (including an empty one) take precedence. Native tools are used
automatically when the provider supports them. `/set tool.calling` selects native,
text, XML, or JSON calling, and `/set tool.proxy` controls discovery through a proxy.
Malformed calls receive corrective feedback; three consecutive empty or malformed
turns withdraw tools and ask for a final answer explaining any unfinished work.

Run the REPL from the repository root:

```sh
make repl
```

`make repl` loads an optional repository-local `env.sh` as a fallback when no
ad-hoc provider variable is already present in the calling shell. The ad-hoc
provider settings are `PMAI_PROVIDER`, `PMAI_MODEL`, `PMAI_BASE_URL`, and
`PMAI_API_KEY`; the older `MAI_*` and `OPENAI_*` names remain supported for
compatibility. `PMAI_API_KEY_FILE` names a file holding the key instead, read
at startup with its trailing newline dropped, so the secret never sits in the
environment where every child process could read it; it cannot be combined
with `PMAI_API_KEY`. Model/provider variables bootstrap the first saved agent;
`PMAI_MODEL`, `MAI_MODEL`, and `OPENAI_MODEL` also accept `PROVIDER::MODEL`.
A configured provider's URL and credential sources take precedence over ambient
URL/key variables. Those variables supply missing settings or the initial ad-hoc
connection. Explicit `--base-url` and `--api-key` flags override the selected
connection for one invocation. `/baseurl` shows the effective URL
and identifies a different persisted URL when an explicit flag overrides it.
Export `PMAI_API_KEY=` to suppress legacy key fallbacks for an ad-hoc connection;
use `--api-key ''` to suppress a configured provider's credentials for this run.
Keep `env.sh` local because it can contain credentials.

You can configure pmai entirely from the REPL without environment variables:

A fresh installation starts with no providers and shows the PocketMai ASCII
logo with setup commands. `/about` shows this welcome message again at any time.
Add a remote provider with its API URL and key, then select a model:

```text
/provider add myai https://api.example.com/v1 --api-key YOUR_API_KEY
/model list myai
/model myai::MODEL
```

Replace the example URL and key with your provider's settings and choose `MODEL`
from `/model list`. For a local OpenAI-compatible server that needs no API key:

```text
/provider add local http://127.0.0.1:11434/v1
/provider use local
/model qwen3:8b
```

Use `/scan` to discover servers on your local IPv4 subnet, or supply an address
or range such as `/scan 192.168.1`, `/scan 192.168.1.*`, or `/scan 192.168.1.0/24`.
It checks ports 11434, 8000, 8001, and 8002 for a `/v1/models` catalog that can
be read without credentials. The table lists each endpoint's IP address, base
URL, up to three models, and any server identification headers it sent. Use
the base URL with `/provider add ID URL` to register the endpoint.

If a saved local HTTP provider changes IP, run `/provider scan NAME` to find
candidates on its configured port. Supply a range after `NAME` to choose the
subnet. Select the endpoint you recognize with `/provider scan NAME --use IP`.
pmai checks the catalog again, saves the new host, and reloads the connection
with the provider's existing settings. The current chat picks up the repair
immediately. Other saved chats may still use their own connection snapshots.

These choices survive restarts and become the defaults for new chats and runs,
even if the shell still exports older model/provider values. For a remote
connection, use `--api-key KEY` or `--api-key-file /path/to/key` with
`/provider add`, or set its credentials with `/edit provider ID`.
Settings save to the active `--config`
file, `./pmai.json`, or `~/.pmai/config/config.json` by default. An existing
`~/.config/pmai/config.json` remains the fallback when the new file is absent.

Use `/reset` to recover from voice, context, or tool-calling settings problems.
Use `/reset NAME`, such as `/reset effort`, `/reset ui.scrollbar`, or
`/reset voice.speed`, to restore just one setting immediately. Theme colors also
accept their UI key, such as `/reset ui.bgcolor`. Other settings stay as they are.
Choose `reset` to restore all `/set` options to stock defaults, or `cancel` / Ctrl+C
to leave them unchanged. This resets global settings, the current agent's options,
and this project's approval/debug settings, saves the defaults, and stops active
voice. Providers, credentials, chats, custom prompts, other agents, and explicit
tool selections are preserved. Use `/voice on` to start voice with the defaults.

On macOS, add `apple` and `mlx` explicitly. `/provider list` shows the availability
of configured providers. These run natively and need no server URL or OpenAI key:

```text
/provider add apple --kind apple
/provider add mlx --kind mlx
/provider list
/model apple::on-device
/model mlx::LiquidAI/LFM2.5-1.2B-Instruct-MLX-4bit
```

Choose either `/model` command to save it as the default. `/provider use apple`
or `/provider use mlx` restores the last chat model for that provider across
sessions, falling back to the provider's default. To create a named
configuration with its own default model, use:

```text
/provider add private-apple --kind apple
/provider add small-mlx --kind mlx --model mlx-community/LFM2-350M-MLX
/provider use small-mlx
```

Apple requires macOS 26 or later with Apple Intelligence enabled in
**System Settings → Apple Intelligence & Siri** and its model download complete.
Its 4,096-token context includes instructions, tool schemas, history, and the reply.
With the tool proxy enabled, Apple loads inherited tool schemas through discovery
instead of sending the hybrid file/shell schemas on every turn. Explicit direct
tool settings and fixed exposure lists still take precedence. If an older build
overflows even on `hi`, try `/set tool.proxy all` and start a fresh chat. Large
custom instructions or current tool results may still need to be shortened;
clearing history alone cannot reduce them.
MLX requires an Apple silicon Mac. Its first inference downloads the selected
MLX-ready Hugging Face repository; later requests reuse the cache. `HF_HOME` and
`HF_HUB_CACHE` choose the cache location, and `HF_TOKEN` supplies authentication
for gated models. You can also select an absolute local model directory with
`/model mlx::/path/to/model`. `/model list mlx` lists the presets without downloading
weights. Remote URL and API-key overrides do not apply to these native providers;
MLX authentication can instead be set on its own provider with `/edit provider ID`.

On Apple silicon, `make repl-build` and `make repl-install` download Xcode's
Metal Toolchain if it is missing and compile the MLX shaders as `mlx.metallib`
beside `pmai`, so inference works from any directory. When building
with plain SwiftPM, also run `python3 sys/build-mlx-metal.py --bin-dir PATH`, using
the path from `swift build --package-path MaiCore --show-bin-path`. If you set
`--scratch-path`, pass the same directory to both SwiftPM commands and the shader
script. Xcode handles the iOS Metal resources. `PMAI_NO_MLX=1` builds the CLI
without MLX dependencies. Apple and remote providers remain available.

The Make targets and CI pass `--disable-prefetching` so SwiftPM fetches only
packages in the active dependency graph. The shared `Package.resolved` also
contains Apple-only MLX pins; without that flag SwiftPM may clone those unused
repositories on Linux before resolving the graph. Include the flag when invoking
`swift build`, `swift test`, or `swift package resolve` directly.

For Linux/Android cross-builds from a Mac, also set `PMAI_NO_MLX=1` and
`PMAI_FORWIROH_PLATFORM=native`. The latter selects Forwiroh's Linux/Android/Windows
artifact bundle without downloading its Apple XCFramework. Native Apple builds
fetch only the Apple artifact. `make repl-musl` and the Android build script set
the cross-build environment automatically.

Install a release build system-wide with `make repl-install`. Linux has a
single fully static release, published as both `pmai-linux-<arch>.zip` and
`pmai-linux-<arch>-musl.zip`: the two names carry identical bytes. It runs on
musl distributions such as Alpine and on every glibc distribution, and needs no
libcurl, libstdc++, or libxml2 from the host. `www/install.sh` and `pmai -U`
prefer the `-musl` name and fall back to the plain one, while older installs
that still ask for `pmai-linux-<arch>.zip` keep updating normally. Build it
locally with `make repl-musl` once the Swift Static Linux SDK matching the
toolchain is installed. Native `--plugin` libraries cannot be loaded by the
static build because static musl executables cannot `dlopen`.

Run `pmai -U` or `pmai --update` to download and verify a release directly in
Swift, showing the old and new versions without download progress noise. It
updates the running executable's directory, or `PMAI_INSTALL_DIR` when set,
and reports the installed version and "No updates available" without downloading
the archive when it matches the release. `PMAI_VERSION` can select a specific
release instead of the latest. `PMAI_RELEASES_URL` overrides the release server
(normally `https://github.com/trufae/pmai/releases`); `PMAI_RELEASE_BASE` overrides
the selected release's asset directory. Automatic updates support macOS, Linux,
Android, and Windows, require write access to the installation directory, and
need no external download, checksum, or unzip tools. Windows updates replace
`pmai.exe` together with the bundled runtime DLLs; old images still in use are
removed on a later update check after their processes exit.

Print a complete configuration template:

```sh
make repl ARGS=--print-config
```

Load a configuration explicitly:

```sh
make repl ARGS='--config MaiCore/pmai.example.json'
```

Run `pmai -E` to edit `~/.pmai/config/config.json` (or the existing legacy fallback)
and exit. `--home` / `PMAI_HOME` relocates the `.pmai` directory. It uses `$EDITOR`
(which may include arguments), or the first available `vim`, `nano`, or `notepad`
in `PATH`; Windows also checks its system directory for Notepad. If the config
does not exist, pmai creates it from the example configuration. This always
edits the user config, regardless of `--config`, `PMAI_CONFIG`, or `./pmai.json`,
and works even when the existing JSON is invalid.

For a one-shot prompt, `pmai -q commit` prints only the final reply.
`-q` (or `--quiet`) hides reasoning, tool activity, and intermediate messages.
Approval requests and errors remain visible.

Use `--progress` to follow a run while collecting its final answer:

```sh
pmai --progress "review this project" > review.md
pmai --progress "review this project" > review.md 2> progress.log
```

Model turns, tool starts and outcomes, retries, and streamed assistant messages go
straight to stderr; stdout receives only the final reply for each prompt. Tool starts
are visible even when `ui.tools` uses compact lines or icons. `--progress` also works
in the REPL, and `--no-stream` still disables model text streaming without hiding
turn and tool activity. Normal output behavior remains the default.
For ghadv, use `GHADV_AI='pmai --progress "$(cat)"'`.

Switching providers in the interactive REPL loads models in the background for the
`/model` picker and Tab completion. `/model list` queries the current provider's model catalog and
`/model list PROVIDER` queries another registered provider without switching the
session. Use `/model NAME` to select a model for chat and all tasks, including
side questions, or `/model -chat NAME` to change only the chat model. Both accept
`PROVIDER::MODEL` and support Tab completion. Task selectors are flags under
`/model`: `-compact`, `-tool`, `-approval`, and `-btw`; each also completes saved
agent IDs. `/model` shows the current assignments as a Markdown table and lists
the available flags; `/help model` explains selection and reset behavior.
For llama.cpp or llamafile, use an OpenAI-compatible provider with a base URL
such as `http://127.0.0.1:8080/v1`; omit the API key unless the server requires
one. Model and voice discovery have a 15-second total deadline (or the
provider's shorter configured timeout), independent of the longer inference
timeout. Ctrl+C cancels `/model list` and returns to the prompt. A server still
loading its model may return HTTP 503; retry after it is ready.

For a ChatGPT subscription, add a provider with `/provider add chatgpt --kind chatgpt`,
then `/provider login chatgpt` opens browser sign-in. `/model list chatgpt` lists the
account's available models; `/model chatgpt::MODEL` selects one for pmai's own
agent and tools. No API key, custom endpoint, or Codex installation is needed.
`/provider status chatgpt` shows the account and usage link; `/provider logout chatgpt`
revokes the session and clears its local tokens. Add another `chatgpt` provider
for another account or workspace. Credentials are separate from configuration,
under the selected home directory's `chatgpt/`, with owner-only permissions.
The provider uses subscription-authorized Responses streaming, including when
the REPL display has streaming disabled. Plan limits apply; manage them at
https://chatgpt.com/settings/usage. It supports text, images, files, and local
function tools, but does not provide audio or hosted Responses tools.
Browser sign-in is currently available on POSIX hosts; Windows keeps using
the other configured providers.

API-key endpoints use the provider kind `openai`. Legacy `openAICompatible`
records are accepted and written back as `openai` when saved.

Use `/msg list` for a compact indexed history or `/msg log` for the
conversation text and attachments. Logs are quiet by default: reasoning, tool
calls, and tool outputs are hidden. `/msg log verbose` includes all of these,
including structured MCP output; `/msg log quiet` explicitly selects the default.
All log formats show message IDs. Message indexes retain their original positions
even when messages are hidden.
Message headers are bold in the theme's `fginfo` color, and text uses Markdown
rendering when enabled. The current in-memory conversation can be changed at
any point with `/msg edit INDEX [TEXT]` (opens the editor when TEXT is omitted,
the same as `/edit chat INDEX` or `/edit INDEX`), `/msg del INDEX`,
`/msg undo [INDEX]`, `/msg trim INDEX`, `/msg rewind`, `/chat compact
[FOCUS]`, and `/chat clear`. Positive message indexes are 1-based; negative
indexes count back from the end, so `-1` selects the last message. Compaction
accepts optional guidance describing the information the summary should
prioritize. Trimming keeps
messages through the selected index and removes newer ones; linked tool-call
transactions are kept structurally valid when removing or trimming messages.
`/msg rewind` does the same through the newest pinned message, so a pin acts as
a rewind point; it reports an error when the chat has no pins.
`/chat rewind` offers status bar choices: `c` cancel, `m` lastmsg, `p`
lastpin (shown only when messages are pinned), and `f` firstmsg. Each choice needs one key,
without Enter. Lastmsg removes the last conversation message; lastpin keeps
the newest pin and removes newer messages; firstmsg keeps through the first
conversation message and its preceding instructions. Ctrl+C or a slash command cancels.
Use `/chat rewind lastmsg`, `/chat rewind lastpin`, or `/chat rewind firstmsg`
to apply a choice directly.

`/msg last` prints the latest assistant response. Slash commands support
stdout redirection: `>` overwrites a file, `>>` appends, and `|` sends the output
to a shell command. Redirected output is plain text; diagnostics stay on the
terminal. Quote filenames containing spaces. For example:

```text
/msg log > log.txt
/msg last >> "saved replies.txt"
/msg last | grep banana
/msg log | grep banana > matches.txt
```

These operators only apply to slash commands entered at the REPL prompt.
Ordinary messages and heredocs remain literal. Quoted or backslash-escaped
operators, and operators received through bracketed paste, are also literal;
you can paste a command and then type its redirection suffix.

`/msg chop` opens a modal prompt at the newest conversation message and shows
its index, role, and full Markdown text. Enter `n` for the next message, `b` for
the previous message, `p` to pin or unpin it, `e` to edit it in the configured
editor, `d` to delete it, or `x` to chop everything after it. Editing keeps the current selection and
preserves attachments. After deletion it selects the next surviving message,
or the previous one at the end. Changes are saved immediately and use the same linked-tool rules as
`/msg del` and `/msg trim`. Enter `q` or press Ctrl+C to leave; slash commands
also leave the prompt. Modal answers are kept out of input history and never
sent to the model.

`/chat recap` prints a short Markdown recap with emoji labels for goals,
completed actions and results, and pending work. It uses the compact model
selected by `/model -compact` (or the current model when unset), and leaves
history and pending attachments unchanged. It also includes context from
earlier compaction summaries. `/edit prompt recap` edits its embedded default
template; keep `{{transcript}}`, or clear the file to restore the default.

`/prompt` opens system prompt actions for the current agent. View or edit its
current instructions, browse saved prompts, or assign one to the agent.
`/prompt show` prints the current instructions and `/prompt list` shows the
library and which agents use each prompt. `/prompt use NAME` changes the
assignment. Editing a named prompt updates every agent that uses it. To
customize one agent, create a separate prompt with `/prompt edit NAME`, then
assign it with `/prompt use NAME`. With line-based input, bare `/prompt` prints
the current instructions.

`/prompt user` opens the picker for reusable user messages. A selection prepares
`/prompt user send NAME [TEXT]` in the input so you can add arguments before
sending. `/prompt user list` prints saved and built-in user prompts. Use
`/prompt user show NAME` to read one, `/prompt user edit NAME` to edit or create one
in `$EDITOR`, or `/prompt user add NAME TEXT` to save it from one line. A user prompt
with the same name as a built-in takes precedence.

`$NAME [TEXT]` runs a named shortcut. For a user prompt or skill, `TEXT`
fills `$ARGUMENTS` or follows the prompt text. A system prompt shortcut
assigns that prompt to the agent before sending any `TEXT`. Use `$` or
`/prompt user catalog` to list shortcuts. See `doc/prompts.md` for prompt and
agent configuration.

`$qa [FOCUS]` checks the conversation and reviewed code with ten short questions
covering expected behavior, failure cases, and overlooked checks. Each bullet
ends in 🟢 (yes) or 🔴 (no); red flags an unresolved issue or verification gap.

`/edit compact` opens the chat-compaction template. Prompts are saved under
`prompts` in the active configuration (normally `~/.pmai/config/config.json`).
The compact template must contain `{{transcript}}`. `{{focus}}` is replaced with
guidance passed to `/chat compact FOCUS`; if omitted, the focus is appended.
Clearing the compact template restores its built-in default.
The generated task agents' system prompts are edited with `/edit prompt compact`
and `/edit prompt tool`. Older `task-compact` and `task-tool` prompt names migrate
automatically, preserving custom text and agent IDs; a suffix avoids name conflicts.

`/set tool.approval yolo|ask|smart` controls every tool execution. `yolo` is the
default and runs tools without prompting. `ask` prompts to approve, edit the
arguments, reject, or cancel. `smart` asks a model to allow or block each call.
The old `aproval` spellings remain accepted as compatibility aliases.

On a terminal, pending approvals, argument edits, context decisions, and queue
choices take over the input with a labelled prompt and a highlighted status bar.
The prompt updates as soon as a question arrives, even while you are typing.
Your unfinished chat message and cursor are restored when the decision is done.
Tab completes the available answers; approval and context prompts still accept
slash commands. Invalid answers keep the question open, and modal answers stay
out of input history. Choose `t` (tool-specific YOLO) at a tool prompt to approve
that tool automatically for the current project, including after restarting.
Other tools and Files path approvals keep their normal policy. `/set tool.approval`
lists these tools; setting a project approval mode clears the tool-specific grants.
Tool and file-access prompts also offer `a` (project YOLO) and `s` (session YOLO),
including path approvals; `/path allow PATH` grants ongoing access to a path.

Use `/model -approval PROVIDER::MODEL` (or a saved agent ID) to select the reviewer;
`/model -approval -` restores the conversation model. A System One provider uses
its `harm` probability; a regular model returns a strict JSON allow/block
verdict. The review includes the tool, arguments/command, user task, working
directory, valid paths, and sandbox context. Reviewers receive no executable
tools. Missing/unsupported System One endpoints or models fall back to the
conversation's chat model; malformed decisions or other failures block the
call. See [task agents](../doc/task-agents.md) for setup and details.

The mode is saved in the project's `.pmai/settings.json`; `--tool-approval MODE`
overrides it for one invocation. The shared default is `approvals.mode` in the
configuration. The old `yolo` setting and `-y`/`--yolo` flags have been removed.
Existing saved booleans migrate to `yolo` or `ask`, and subsequent saves write
only the new mode.

The REPL accepts heredoc-style multiline messages. Enter `<<WORD`, type the
message verbatim, then put `WORD` alone on its own line. The delimiter can be
any non-whitespace word; heredoc content is always sent as a message rather
than interpreted as a slash command:

```text
> <<EOF
Explain this code:
if (ready) {
  run();
}
EOF
```

`. FILE` reads a UTF-8 file and sends its whole contents as one literal prompt,
preserving line breaks. For example, `. prompt.txt` or `. "my prompt.txt"`.
Relative paths use the current directory, and `~` expands to your home directory.
Tab completes file and directory paths in `.`, file arguments, and output redirects;
directories keep their trailing `/` so you can continue into them.

`/alias NAME TEXT` saves a global shortcut in `~/.pmai/aliases.json` (or the
selected `--home` / `PMAI_HOME`). It is shared by the REPL and Mac app across
projects and sessions. Shift+Enter separates actions in the definition; each
line runs as an ordinary command or prompt, waiting for the preceding action.
For example, `/alias hello your name is` makes `/hello john` send `your name is john`.
Extra text is appended to the first line only. `/alias` lists definitions,
`/alias NAME` shows one, and `/unalias NAME` removes it. Defining an existing
name replaces it. Builtin command names are reserved, and an alias cannot call
`/alias` or another alias, including through `/then` or an agent
address. Ctrl+C or Stop discards remaining actions. The Mac composer completes
alias names alongside prompts and skills; commands use the current frontend's
capabilities (including Mac voice, `/model`, and `/set` session settings).

`/then LINE` queues a prompt or CLI command until every running task (including
side questions and background agents) finishes. Lines run one at a time in FIFO
order through the normal command dispatcher, never inside the current tool loop.
Use `/then` to list pending lines and `/unthen` to clear them. An idle queue starts
immediately. For example:

```text
/then summarize the changes
/then /model myai::next-model
/then /skills prompt review check the patch
```

The queue is session state. Exiting drops pending lines; stopping a running task
allows the queue to continue once all tasks have stopped.

`/btw PROMPT` asks a one-off question in a fresh context. By default it uses the
active agent's model and settings. `/model -btw [PROVIDER::]MODEL` selects and saves
a separate model for side questions; a saved agent ID also works. `/model -btw`
with no argument, `-`, or `default` restores the current chat model. `/model`
shows the assignment. Side questions retain the active agent's system prompt,
tools, limits, and durable memory, with the assigned agent's inference settings
and additional instructions, but receive none of the current chat transcript
or queued attachments. `/model MODEL` updates this assignment along with all
other models; `/model -chat MODEL` preserves it.
In the interactive REPL it starts immediately, alongside any running turn.
Its answer appears in a labelled block as soon as the side question finishes;
it is not added to the current chat. Multiple side questions can run at once.
Ctrl+C cancels the most recently started run still in progress, then returns
control to the remaining run. `/job kill PID` stops a specific run. Piped
input remains sequential.

`/copy` puts the last assistant reply on the system clipboard as plain text,
without reasoning blocks. `/copy N` copies the last `N` conversation messages
instead; several messages are labelled `User:`, `Assistant:`, and `Tool:`, while
tool calls, tool results, and attachments are summarized on their own lines.
Instructions are never copied. A trailing path writes the same text to a file
instead of the clipboard: `/copy reply.md` saves the last reply and
`/copy 4 ~/notes/chat.txt` the last four messages, replacing an existing file.
`/help copy` lists the forms. macOS uses the native pasteboard and Windows uses
the native Unicode clipboard. Other platforms use the first of `wl-copy`,
`xclip`, `xsel`, `pbcopy`, or `clip.exe` found in `PATH`.

`/edit input` writes the next message in `$EDITOR` instead of at the prompt: an
empty file opens and what it holds when the editor closes is sent as an
ordinary message, so a long one is written with the editor's own keys. An empty
file sends nothing.

`/reply` answers the last assistant reply with it quoted above the answer. The
reply is wrapped at 40 columns, every line prefixed with `> `, and opened in
`$EDITOR` with a blank line under it; what the editor leaves is sent as if it
had been typed at the prompt. `/reply WIDTH` wraps the quote at another column
instead, and leaving the quote untouched sends nothing. It is the same quoting
the reply action in the iOS app uses.

`/cat PATH|URL` displays a local file or fetches an HTTP or HTTPS URL without
attaching it to a message. For example, `/cat https://example.org/` reads the
page as Markdown. Redirect with `> page.md` to save the converted text. Markdown
uses the terminal renderer. HTML, Word (.docx), EPUB and PDF convert to Markdown,
JSON displays as an outline, and other text and source files display as written.
Quote paths containing spaces, for example `/cat "project notes.html"`.

`/open PATH|URL` opens a file, folder or web address in your default application
using `open` on macOS, `xdg-open` on Linux or `start` on Windows. Press Tab to
complete paths relative to the current directory. For example, `/open project notes.pdf`
opens one file, and `/open .` opens the current directory.

`/attach PATH` queues a document for the next message. Word files, EPUB books
and PDFs are converted to Markdown (scanned PDF pages go through on-device OCR
on Apple platforms), JSON files become an indented outline, and other text files are
attached verbatim. HTML asks whether to keep its source, convert it to Markdown,
or copy it into the working directory; scripts can make that explicit with
`/attach source|markdown|copy PATH`. Images are attached at medium size, so use `/image` for other
sizes or OCR. `/attach clear` drops everything queued. The converters live in
the `MaiDocuments` module, which PocketMai links as well, so the app and CLI
share one implementation. `MaiDocuments` needs PDFKit for
PDFs, so PDF conversion is unavailable on Linux while Word, EPUB, JSON, and
text work everywhere. XML imports use Xylem's pure Swift SAX parser on Linux,
Android and Windows, and the native Foundation parser on Apple platforms.
Linux releases do not require system libxml2. Run the focused document suite
with `python3 test/run-tests.py documents`.
The same module holds the exporters (`ChatExport`, `TextExport`, `MarkdownExport`,
`HTMLExport`, `EPUBExport`, `DOCXExport`): they write from a small `ExportDocument` that each
host builds from its own chat model, so `/export` here and the share sheet in
PocketMai produce the same files.

`/image` always takes a mode and a path. `tiny`, `small`, `medium`, and `big`
cap the longest edge at 100, 320, 640, and 1024 pixels; `full` preserves the
source image. `ocr` runs the separately injected `OCRProvider` and queues its
recognized text as a Markdown attachment:

```text
/image medium ./diagram.png
/image ocr ./receipt.jpg
```

The CLI installs `MaiVisionOCRPlugin`, whose on-device `VisionOCRProvider` is
selected with `kind: "vision"` on Apple platforms. The same plugin registers
`kind: "tesseract"`, which spawns a locally installed `tesseract` binary, so
OCR also works on Linux when the `tesseract-ocr` package is present. The CLI
picks the configured `ocrProviders` entry, then whatever the platform offers;
when nothing is usable it still starts and reports the reason the first time
`/image ocr` runs. A `tesseract` entry accepts `command` (defaults to
`tesseract`, or `TESSERACT_COMMAND`) and `languages` (for example `eng+spa`,
or `TESSERACT_LANGUAGES`) in its `options`. Other hosts can omit that module or
provide a different OCR implementation without coupling it to their chat/model
provider; PocketMai does this to preserve its layout-aware Markdown OCR.

The CLI also loads trusted native plugins from repeated `--plugin PATH` options
or from the configuration's `plugins` array. Relative config paths are resolved
from the config file's directory. `/plugins` shows built-in, statically linked,
and dynamically loaded plugins with their capabilities and origins. A plugin's
provider, tool-source, OCR, and MCP factory kinds are selected by the matching
`kind` fields in `providers`, `toolSources`, `ocrProviders`, and `mcpServers`.
See [PLUGIN_API.md](PLUGIN_API.md) for the versioned ABI and fixture command.

Custom model providers implement `ChatProvider` and register directly with
`AgentRuntime`. Configuration-backed hosts can additionally implement
`ConfiguredProviderFactory` and expose it from a `MaiPlugin` installed in the
shared `PluginRegistry`; provider kind identifiers and the `options` object are
open-ended, so adding a backend does not require a new MaiCore enum case. UI
settings remain host-owned and are translated into `ProviderRequest`,
`GenerationOptions`, and provider-specific configuration at the boundary.

Configuration is discovered in this order: `--config`, `PMAI_CONFIG`,
`./pmai.json`, `~/.pmai/config/config.json`, then the legacy
`~/.config/pmai/config.json`. `--home` / `PMAI_HOME` relocates `.pmai`, including
its `config` directory. Existing legacy configurations continue to be read and
saved in place until you move them; pmai does not create a second copy. If both
files exist, the new location wins. Invalid configuration reports an error instead
of silently falling back.

To migrate an existing legacy directory when `~/.pmai/config` does not yet exist:

```sh
mkdir -p ~/.pmai
mv ~/.config/pmai ~/.pmai/config
ln -s ~/.pmai/config ~/.config/pmai
```

The directory symlink lets older binaries and scripts keep reading and saving
the same files, including atomic configuration saves.

Secrets should normally use
`apiKeyEnvironment`, `bearerTokenEnvironment`, or `headerEnvironment` instead
of being stored directly in JSON; a provider's `apiKeyFile` names a file
holding the key, read whenever the provider is built.

A provider's `headers` are sent with every request, for proxies that want a
tenant or routing header and for backends that need one. They are written as
an object of names to values or as `"Name: value"` strings, whichever reads
better; a saved configuration writes the object form. A value may contain
`{{session}}`, which every request replaces with the session id of the chat
it belongs to. Every chat has one: MaiCore mints it when the chat is created,
keeps it in the chat's file, and hands it to the child agents the chat
starts, so a backend that meters or routes by session sees one id per chat.
`/chat session` shows it, `/chat info` lists it, and `/chat session new`
starts a fresh session without touching the chat. OpenCode Zen's Go plan
requires exactly that in `x-opencode-session`:

```json
{
  "id": "opencode",
  "kind": "openai",
  "baseURL": "https://opencode.ai/zen/go/v1",
  "apiKeyEnvironment": "OPENCODE_API_KEY",
  "headers": ["x-opencode-session: {{session}}"]
}
```

`headerEnvironment` maps a header name to the environment variable holding
its value. `/edit provider [ID]` opens one configured provider as JSON and
rebuilds it in the running session when the editor closes, so headers can be
added without a restart; `/provider` lists the header names it sends. The editor
includes current field and credential guidance, which is omitted from saved
configuration. Invalid edits show a repair suggestion and wait for Enter before
reopening with the draft intact. Ctrl+C or Ctrl+D at that prompt cancels the
edit; closing an unchanged invalid draft also cancels it. Piped sessions report
the error and return without reopening. Ctrl+Z in an editor suspends the whole
pmai job; use the shell's `fg` to continue editing.

Chats belong to a project, the directory pmai was started in, mirroring the
chat folders PocketMai keeps with a name, a tint, and a working folder. The
project's own file and its chats live in `.pmai/` inside that directory (one
JSON file per chat under `.pmai/chats/`, so add `.pmai/` to your gitignore),
while the list of every project ever opened lives outside them in
`~/.pmai/projects.json` next to the shared `~/.pmai/history.json`. `PMAI_HOME`
or `--home` relocate that root, `PMAI_STATE` or `--state DIR` relocate one
project's chat directory, and `--projects` prints the project list without
starting the REPL. A directory that cannot be written keeps its files under
`~/.pmai/projects/<id>/` instead. `/project` shows the open project,
`/project list` shows them all, `/project name` and `/project tint` set the
name and the prompt color, and `/project del` drops an entry from the
list. When the default home is in use, chats found in the pre-project
`~/.config/pmai/chats.json` are imported into the first project opened
afterwards and the file is renamed `chats.json.imported`.

`/history` lists saved REPL inputs with numbers; `/history [list] N` shows
only the latest N. Use `/history search TEXT` to find inputs, `/history del N`
to delete one, `/history clear` to clear both saved inputs and live Up/Down
and Ctrl+R recall, and `/history path` to locate the file. This history is
numbered from one; `/history del -1` deletes its last entry, `-2` the one before it.
History counts such as `/history list 5` remain positive. Input history is
shared across projects and separate from chat transcripts. It keeps up to
500 entries, including slash commands, but excludes consecutive duplicates,
modal replies, `/remote pair`, and `/history` commands. `--history PATH` or
`PMAI_HISTORY` selects another file. `/help history` lists the commands.

The persistence rules are shared with the PocketMai app through MaiCore.
`ChatFileStore` keeps one JSON file per chat in a directory, the layout
PocketMai has used since its first release, with ISO 8601 dates, `.json.corrupt`
quarantine names, and newest-wins merging; PocketMai stores its own
`Conversation` documents through it unchanged, and `AgentChatStore` is the
same store for MaiCore's `AgentChat`. Every launch opens a fresh chat that is
named after its first message, a chat that never receives a message, name, or
archive flag is disposable, and a disposable chat is never written or listed,
whichever way the process ends. Saving never deletes an existing file, so
upgrading a store cannot lose a chat. `AgentProject`, `AgentProjectIndex`, and
`AgentHome` carry the project side, with `AgentProjectTint` stored the way
PocketMai folder colors always were.
`-l` lists saved chats for the current project, and `-r INDEX|ID|TITLE` (or
`--resume`) reopens one; `-r` without a selector reopens the most recently
updated chat. Resuming or switching to a saved chat restores its provider,
model, reasoning options, instructions, run limits, and tool settings.
Saved agent model/provider settings apply to new chats; environment defaults
bootstrap installations without saved agents. Explicit flags such
as `--model`, `--effort`, and `--max-turns` override only the chat being opened.
Chats snapshot their provider definitions (including effective launch-time
base URLs, headers and options), task-model assignments, and named subagent
definitions. Resuming restores these even when shared defaults have changed
or those definitions have been removed. `--base-url`, `--compact-agent`, and
`--tool-agent` override the saved setup for that chat and survive its next
resume; shared defaults change only when requested. API keys and authentication
headers still resolve from the current configuration/environment. Older chats
without a setup snapshot fall back to the current configuration and acquire a
snapshot when saved; endpoints never recorded by an older version cannot be
recovered. Switching between different setups waits until active agents finish.
A chat is saved with the agents its runs started and their
transcripts, so a reopened chat lists them under `/job tree`, `/job log
PID` reads one, and `/job clear` drops them (see `doc/agents.md`). This also
works for one-shot resumes. Finished agents retain their transcripts; agents
left running or paused by a previous process appear as cancelled history and
are never silently relaunched. The CLI retains the complete saved tree until
it is cleared. Interactive turns checkpoint before inference and save child
progress as it changes. `/chat list`
shows the earlier chats grouped by day (Today, Yesterday, This week, Last week,
then dates), newest first, with their agent, size, and last-update time, and
lists archived chats last; `/chat list active` and `/chat list archived` narrow
it down. `/chat use INDEX|ID|TITLE` switches by list entry; `/chat previous`
goes to an older chat and `/chat next` to a newer one, wrapping at either end.
Chat, project, message, todo, and input-history entry indexes also accept negative
numbers: `-1` is the last entry, `-2` the second-to-last. Chat indexes follow
`/chat list all`, including archived chats, so `/chat use -1` or `pmai -r -1`
selects the final chat in that list. `/project open -1` selects the final project
in `/project list`. Zero and positions beyond either end are invalid.
Use `/chat resume` to print a command you can paste into another terminal.
It includes the project directory and the full chat ID, so you can run it
from any directory. Use `/chat resume INDEX|ID|TITLE` for another saved chat.
Switching chats shows when the conversation started and how many messages it contains.
`/tab fork [TITLE]` opens a copy of the current chat in a new tab and keeps the
original tab open. `/chat fork [TITLE]` switches the current tab to the copy.
Both copy the chat's full history, attachments, agent settings, and saved subagents.
The fork gets fresh chat and provider session IDs. Its default title is the
original title followed by `(fork)`. Later messages and edits stay
in the selected chat. Use `/tab prev` or `/tab use NUMBER` to return to an open
tab, or `/chat use` to find the original among saved chats.
`/chat info` shows when a chat started and was last updated, `/chat archive`
moves a chat out of the active list (archiving the current chat starts a new
one), `/chat unarchive` brings it back, `/chat del INDEX|ID|TITLE` permanently
deletes a chat (deleting the current one switches to another), and `new` and
`rename` manage chats. `/chat` manages chats, including the `/chat rewind`
shortcut above; `/msg` acts on
messages inside the current chat: `/msg list`, `log`, `pin`, `edit`, `del`,
`undo`, `trim`, `rewind`, and `chop`. `/clear` clears the terminal screen while
keeping the conversation; `/chat clear` clears the conversation and restores
configured instructions. Tab completes commands, chat selectors,
agents, and providers: one match is typed out, and several open a rotating
menu on the status line above the prompt instead of printing into the chat.
The first match is inserted immediately; each further Tab selects the next.
The highlight always matches the input and stays visible on narrow terminals.
The menu shows only suffixes after the shared prefix (`↵` means no suffix).
Any other key closes it and restores the status line.
`/agent add NAME MODEL GROUPS PROMPT [PROVIDER [BASE_URL]]`
saves a reusable agent in one line from a model, comma-separated tool groups,
and a named system prompt; `/agent tools|model|prompt|provider ID VALUE` change
one saved agent, `/agent del ID` drops one, and `/edit agent [ID]` opens one
as JSON. `/provider use ID`, `/model`, and `/set tool.proxy` save changes back to the
current chat's agent in the shared configuration. Selecting a provider or model
also makes that agent the default for new chats and runs.

Use `/edit provider [ID]` to change a provider's `baseURL`, `defaultModel`,
credentials, headers, timeout, or options. The provider is replaced in the live
runtime and the change is saved when the editor closes. `/baseurl [ID]` shows the
effective URL without changing it. `/provider rename OLD NEW` renames a
connection and updates all configured agents, including task agents; omit OLD
to rename the current provider. The active chat follows the rename, while other
saved chats retain their independent snapshots.
`/provider del ID` removes a connection from the configuration and live
provider list (`delete` and `remove` are aliases). Switch away from the current
provider with `/provider use OTHER` first. Assigned task agents using the deleted
connection move to the current chat's provider and model, preserving their prompts,
task assignments, and other settings. If other saved agents still use it, reassign
them with `/agent provider ID OTHER` or remove them with `/agent del ID` first.
Other saved chats keep their connection snapshots; external logins are retained.
`/provider edit [ID]` and `/agent edit [ID]` also accept the noun first, as does
`/mcp edit` for `/edit mcps`. `/agent edit` also works.
See `doc/edit.md` for everything `/edit` reaches.

`/help` lists commands and the `$NAME [TEXT]` prompt/skill syntax. Use
`/help shell` for input, shell commands, redirects, and agent messages, or
`/help keys` for keyboard shortcuts.

On a terminal the prompt never goes away: the bottom two rows are reserved for
a status line and the input line, and everything else scrolls above them.
The status shows the current directory once, the agent, estimated context as
tokens/messages (`2.8k/7`), and `provider::model`, followed by activity and queue
details when needed. A message typed while a turn runs is queued and joins the
conversation at the agent's next model turn —
after the tool results it is about to read — so a running agent can be steered
without stopping it. In buffer mode, `/queue` opens the pending messages,
newest first. Press Enter or `e` to edit a user message, `d` to confirm removal,
`/` to filter, and Esc to close. The list refreshes after each change.
`/queue list` prints what is waiting, `/queue push TEXT` adds
without sending, and `/queue pop` drops the newest. In buffer mode, `/queue edit`
(also `/edit queue`) and `/queue del` open a message picker. `/queue edit last`
opens the newest message in the editor directly, `/queue clear` empties the
queue, and `/queue squash [PID]` joins the focused or specified agent's queued
user messages into one. Use `/queue force [PID]` to interrupt the current model
call or tool and continue with the queued prompts in order. It defaults to
the focused agent and keeps completed tool results.
`/export txt|markdown|html|json|debug|epub|docx [PATH]` saves the chat as a file using
the same writers PocketMai uses (`MaiDocuments`). Tool calls, tool results, and
thinking are omitted from readable documents by default.
`/export txt foo.txt` writes a UTF-8 plain-text transcript with speaker labels,
readable text, and link URLs. PocketMai offers the same format as Plain Text (.txt).
`/set export.tools on` and `/set export.thinking on` opt into each independently;
`/set export.` lists the saved preferences. JSON and debug exports keep the full chat.
`debug` adds the tools and settings the chat runs with to the JSON envelope.
`/export archive [PATH]` writes a portable `.pocketmai.json` archive containing
the configured providers, prompts, MCP servers, agents, visible skills, and the
current chat together with every nested subagent chat and transcript.
`/import PATH` merges those settings, installs skills, and adds
chats without overwriting an existing chat. The same archive is understood by
PocketMai; its existing conversation packs and older pmai JSON chat exports
also remain importable.
PocketMai's chat-title **Share Conversation...** action sends a `.pocketmai`
file via AirDrop or Mail. Use `/import ~/Downloads/My Chat.pocketmai` to continue
that conversation in the CLI; no conversion or debug export is needed. The older
`.pocketmai.json` extension remains supported.
`@PID TEXT` sends one message to a running child agent. `@2,3,4 TEXT` or
`@2 @3 @4 TEXT` sends the same message to several agents without changing
focus; `/job tree` lists their process IDs. Each receives one copy at its
next model turn, including paused agents after they resume. Repeated IDs are
deduplicated, and an unknown or finished child recipient rejects the list.
`/queue push @2,3,4 TEXT` uses the same addresses without starting a turn;
`@main` includes the chat. `@* TEXT` or `/queue push @* TEXT` reaches every
active process in this CLI session, including the running main chat, paused
agents, and children waiting for a slot. Idle chats and finished agents are
skipped; if no agents are active, the CLI reports it without sending anything.
`/set ui.broadcast on` makes unaddressed messages and `/queue push TEXT`
broadcast by default; explicit `@` addresses override it. The prompt shows
`@*>` while enabled. The setting survives restarts; `/set ui.broadcast off`
(the default) restores delivery to the focused agent. When no agents are
active, `@main TEXT` still starts a chat turn.
`/job focus PID` chooses one agent until `/job focus main`. When a tool asks for
approval the question is printed above the prompt and answered with `y`, `a`,
`n`, `e`, or `c` at the same prompt; any other line stays an ordinary message
and the question keeps waiting. Piped input keeps the one-line-at-a-time REPL,
where a turn finishes before the next line is read. A line starting with `!`
runs in the system shell with the terminal handed over — `!ls`, `!git diff`,
`!vim notes.md` — so interactive programs work; nothing is captured or sent to
the model, and a non-zero exit status is noted.

Child agents print as they work, in blocks rather than character by character,
every line prefixed with the child's pid (`agent#3 │ …`, `agent#3 → tool …`,
`agent#3 ↲ done …`) so two children working at once stay apart. `ui.subagents`
picks how much: `all` (replies and tool calls), `tools` (tool calls only),
`stats` (one line per model turn), or `none`. `/job` shows a compact tree with
colored states, aligned elapsed time, turns, tools, tokens, and task/activity
details. Narrow terminals use two lines per job. `/view jobs` opens the same
table in a buffer-mode pane and refreshes every two seconds, including elapsed
time while agents wait for a model. Use Tab to focus it and Enter for fullscreen.
The heading counts active, waiting, and finished jobs, and
`/job tree` ends with a `Total:` row summing the turns, tools, and tokens
of the whole tree. When a turn ends the REPL prints
`✓ took 5s and 1.2k tok · avg 42.1 tok/s` in cyan, or `✗ took 5s` in red
when it failed or was cancelled. Average speed divides received answer tokens
by generation time across that turn's model calls, excluding tool execution
and child runs. Stream timing excludes the initial wait and trailing usage
events; buffered or non-streaming replies use the full request time.
A `~` marks estimated token rates, and speed is omitted when no answer tokens
or generation duration are available.

`/stats` ranks every provider:model pair by a combined ranking, then by its
three measured categories: average output speed, time in use, and efficiency,
with the request and token counts beside each bar. The runtime records every
provider call it makes — REPL turns, one-shot runs, tool-loop rounds, child
agents — into `ModelUsageStore`, kept in
`~/.pmai/stats.json` (`$PMAI_HOME` relocates it) so the totals span every
project. Tokens come from the provider's usage payload, or are estimated from
text length and marked `~` when it reports none; speed is all output tokens
(including reasoning and tool calls) over the first→last token window of the
stream, time in use adds the wait for the first token, and efficiency is total tokens divided by seconds in
use and by requests (`tokens / (seconds × requests)`, printed as `tok/s/req`).
`/stats` also shows input cache usage for the most recently used model.
`/stats cache [PROVIDER[:MODEL]]` shows cached input percentages and uncached
tokens for requests with reported cache counts. Legacy totals are approximate
until a new report arrives. Prefix changes compare consecutive prepared prompts
within a run (tools, instructions, history or model). They do not measure server
cache misses. No message bodies are saved in statistics.

`/stats ranking`, `/stats speed`, `/stats time`, and `/stats efficiency` print one ranking.
`Ranking` sums each model's position in the three measured categories, so the
lowest score wins.
`/stats show PROVIDER[:MODEL]` prints every fact recorded about a model or a
provider, `/stats del PROVIDER[:MODEL]` drops one row or a whole provider,
`/stats reset` forgets everything, and `/stats path` prints the file.
PocketMai's Statistics screen is built on the same `ModelUsageLedger` and
`ModelUsageReport`, so both hosts rank, color, and describe models alike.

On piped input each prompt is preceded by a colored separator so prompts remain
easy to find in terminal scrollback. Long input scrolls horizontally and is
printed in full when submitted. `/set debug true` enables a project-specific
append-only `.pmai/debug.jsonl` log; `/set debug false` stops it. `/set
debugfile PATH` chooses another file, and `/set debugfile default` restores the
project log path. Relative paths resolve from the current working directory
when the setting is saved. `/set debug` and `/set debugfile` show the current
state and path. Each JSON line has a timestamp and records full
model requests and responses (including retries and compaction), model errors,
tool calls and results, and run events. Configuration snapshots at startup,
after `/set`, and before turns include the platform, backend URLs, timeouts,
generation options, task-model assignments, and the current `/set` values.
`/export debug PATH` includes the same configuration. Configuration diagnostics
omit API keys, header values, URL credentials and query strings; command settings
and credential fields are redacted. The setting survives restarts in
`.pmai/settings.json`. The log is readable only by the current user and can
contain prompts, tool output, and other private data.

OpenAI-compatible providers use native WinHTTP on Windows to avoid a
FoundationNetworking upload stall when the request outgrows a socket send buffer
([Swift issue #5532](https://github.com/swiftlang/swift-corelibs-foundation/issues/5532)).
On Linux, OpenAI-compatible providers and ChatGPT subscription requests use
`/usr/bin/curl` when it is executable to avoid a FoundationNetworking CPU spin
while waiting for HTTP responses. They fall back to URLSession if curl is absent.
OpenAI-compatible providers' `options.httpTransport` can be
`auto` (the default), `winhttp`, `curl`, or `urlsession`. WinHTTP is Windows-only
and uses the OS HTTP/TLS library directly, with no subprocess or temporary body
files. Both WinHTTP and curl preserve live SSE replies, cancellation, and gzip
responses, enforce a total request deadline, and cap the connection timeout at
30 seconds. Certificate verification remains enabled and redirects stay within
the original origin. Windows login credentials are not sent automatically.

Curl remains selectable on Windows, macOS and Linux. On Windows it requires
`%SystemRoot%\System32\curl.exe`, included since Windows 10 1803; older or
customized installations may need curl installed at that location. Authentication
headers travel over curl's standard input, not its command line. Curl request
bodies use private temporary files which are removed after the request.

Debug logs include `model.transport.request` (wire body size, selected transport,
streaming flag and timeout), `model.transport.headers`, `model.transport.first_line`
and `model.transport.first_output`. The latter three show which response milestones
were reached. A request entry alone does not establish that an upload completed.
The status line distinguishes waiting for HTTP, waiting for stream data, and
receiving model output. For a credential-free upstream reproduction, see
[the upload diagnostic](../sys/diagnostics/README.md).

`/set ui.color dark` (the default) or `/set ui.color light` selects which themes
are available in `/theme`, `/theme list`, `/theme show`, and Tab completion.
The light themes are `summer`, `sand`, `colit`, and `tango`. All other built-ins are dark.
Changing `ui.color` keeps your current colors until you apply a theme with `/theme use NAME`.
Named previews and theme selection require a theme from the selected color mode.
Use `/theme` to open the picker in buffer mode or `/theme list` to list matching themes.

These four editor-inspired themes use distinct colors for tool names, parameter
names, and results. Parameter values use the main text color. Try `/theme show vscode`
to preview the first theme or `/theme use vscode` to apply it.

| Theme | Inspiration | Tool names | Parameter names | Results |
| --- | --- | --- | --- | --- |
| `vscode` | VS Code Dark+ | Pale yellow | Sky blue | Peach |
| `neovim` | Tokyo Night | Blue | Lavender | Mint |
| `gruvbox` | Gruvbox Dark | Gold | Pink | Aqua |
| `tango` | GNOME Tango (light) | Navy | Brown | Teal |

`default` preserves the original styling, `slime` is green, `summer` uses a sunny
cream background, `ember` uses warm colors, and `pink` and `night`
provide pink and blue palettes. `codark` combines a dark grey background with
Tango-inspired colors. `colit` uses VS Code Light+ colors. `ansi` uses only the
eight basic ANSI colors with no explicit background colors, and `mono` uses
black, white, and bold input. `blood` uses red and white on a dark red background.
`plum` is dark violet, and `sand` uses parchment with dark text.
Markdown and subagent labels also follow the selected palette.
The four themes above and `summer`, `codark`, `plum`, `pink`, and `blood` use bold tool calls
and subtle backgrounds for tool calls and results. `light` remains an alias for `summer`.

Use `/theme show` to compare built-in and saved themes in the selected color mode.
Wide terminals show two sample sessions per row and narrow terminals stack them.
Previews leave your configuration unchanged. Redirected output, `NO_COLOR`, and
`TERM=dumb` stay plain. `/theme use slime` applies and saves the colors and bold settings.
Set `PMAI_THEME=summer` in your environment to apply a theme at startup over
the configured styling without saving it.

`/theme color` lists every theme setting, and `/theme color fgerror` shows one.
Use `/theme color fgerror bright-red` or `/theme color fgerror=bright-red` to change
and save it. `/theme color bold on` enables bold input;
`/theme color boldtoolcall on` enables bold tool calls. These colors and bold settings
are managed entirely by `/theme`; `/set` contains behavior settings.

Tool previews use `fgtoolcall` for tool names, `fginfo` for parameter names, and
`fgcolor` for parameter values, including bare paths and commands. Failed calls
keep their status marker and tool name in `fgerror`.

After tweaking colors with `/theme color`, `/theme save mine` writes the current
color mode, colors, and bold setting to `~/.pmai/themes/mine`, replacing that file if it
exists. `PMAI_HOME` or `--home` relocates the themes directory. Files are plain
scripts with a mode declaration and one `/theme color` per line; for example:

```text
# ~/.pmai/themes/mine
/set ui.color light
/theme color bgline rgb:eee
/theme color fgcolor rgb:222
/theme color fgprompt rgb:046
/theme color bold off
```

Use `/theme use mine` or `PMAI_THEME=mine` to load it. User files take
precedence over built-ins of the same name. Custom themes without a mode declaration
default to dark, except overrides of built-in light themes and the `light` alias.
Themes accept all the color settings
listed below, `bold`, and `boldtoolcall`; omitted settings keep their current values. Blank
lines and `#` comment lines are ignored, and invalid scripts leave the UI unchanged.
Old configuration files and saved themes using `/set ui.COLOR VALUE` remain valid.

| Settings | REPL output |
| --- | --- |
| `bgline` | Input/status-line background |
| `fgcolor` | Text foreground |
| `bgcolor` | `/view` split background; the conversation keeps the terminal's own background |
| `fgprompt`, `bgprompt` | Prompt marker foreground; entire input area background |
| `fgtoolcall`, `fgtoolresult` | Tool names and successful results |
| `bgtoolcall`, `bgtoolresult` | Tool-call and result backgrounds (full rows in buffer mode) |
| `fgerror` | Errors and failed tool results |
| `fgwarning` | Warnings, retries, interruptions, and approval requests |
| `fgsuccess` | Successful run status |
| `fginfo` | Tool parameter names, context notices, tool-help headings, and chat-log headers |
| `fgthinking` | Thinking previews and full reasoning text |
| `fgdiffadd`, `bgdiffadd` | Added lines in tool-output diffs |
| `fgdiffdel`, `bgdiffdel` | Removed lines in tool-output diffs |
| `fgdiffheader` | Diff file and hunk headers |
| `fgselection`, `bgselection` | Selected TAB completion |

Colors apply immediately to main and child agent output. For example,
`/theme color fgerror bright-red` changes error text, and `/theme color bgdiffadd none`
removes the background from added diff lines. `/theme save mine` saves these
choices along with the prompt and input colors. TAB selection falls back to
reverse video when both selection colors are `none` or colors are disabled.
Colored output respects `NO_COLOR`, `TERM=dumb`, and redirected output.
Use `/theme color bgtoolcall none` or `/theme color bgtoolresult none` to remove
the tool tint and inherit the surrounding background: the terminal's own in the
conversation, `bgcolor` in the `/view` split. Diff additions and removals
keep their own colors.

All theme colors accept named ANSI colors, `rgb:RGB`, `#RRGGBB`, or `none`.
`/remote battery` reports local charge and external power. Add a paired host
name to query it over ACP, for example `/remote battery laptop`. The Swift
APIs are `await BatteryStatus.current()` and `try await client.batteryStatus()`.
Both return nil when a reading is unavailable.

`/set awake` shows whether the local machine's sleep inhibitor is active.
`/set awake on` prevents automatic system sleep; `/set awake off` releases it.
The option defaults off, is saved in the shared configuration, and is restored
when the REPL starts. `/reset awake` and `/reset` turn it off. Exiting releases
the inhibitor. Linux requires `systemd-inhibit` and logind permission; macOS
uses an IOKit assertion and Windows uses a power request. This affects the
machine running the REPL, including when chatting with a remote host.

On iOS and the Kotlin Android app, choose **Keep Awake** in the chat title menu.
A gently breathing indicator beside the title shows when it is enabled. The
saved device preference prevents automatic screen lock while the app is visible;
it does not grant background execution or override the lock button.

`/set ui.` lists persisted terminal behavior settings. `ui.markdown` and
`ui.broadcast` accept `on` or `off`. `ui.toolResultLines` accepts `all`, `relevant`, or a line count (the default is
`all`; `0` prints each completed tool call on one line, with a green `✔` for
success or a red `✘` for failure, using the theme's tool-call and error colors). Use
`/set ui.toolResultLines relevant` to show complete file-edit results and errors,
while keeping routine results such as reads and searches to three leading lines.
This applies to both main and child agents. The setting persists as
`"toolResultLines": "relevant"` in the configuration's `ui` object; existing numeric
values still work, including `-1` for `all`. Tools opt into complete output in this
mode through `ToolAnnotations.resultImportance = .important`; unmarked tools use
the normal preview. This only changes terminal display, not what the model receives.
`/chat title TEXT` adds `[TEXT]` to the current chat's prompt and sets the
terminal/tab title; `/chat title` shows it and `/chat title none` clears it.
Labels stay with their chat when switching within the running REPL, and disappear
when it exits. They are never saved to configuration or chat files.
`/tab title TEXT` overrides the current tab's title for as long as it is open.
`/tab title none` restores its usual title.
Use `/chat rename TITLE` to change the saved chat name.
`ui.mode` defaults to `buffer`, a full-screen output buffer. Page Up/Page Down
(Re Pág/Av Pág) and the mouse wheel scroll the session transcript while the
status bar and editable prompt stay fixed at the bottom. The wheel scrolls one
line per event by default; `/set ui.scroll=3` changes this to three lines.
`ui.scroll` accepts a positive integer, applies immediately, and persists in the
configuration. Output is retained in memory, including tool output and submitted
commands, and reflows when the terminal resizes. By default, the transcript
wraps at word boundaries. Words wider than the pane still split across rows.
Use `/set ui.wrap char` for character wrapping or `/set ui.wrap word` to restore
the default.
The wrap setting applies immediately and persists across sessions.
Incoming output keeps your place while you scroll; Page Down
to the end resumes following it. Submitting input or pressing Ctrl+L also returns
to the latest output. Shell commands such as `!uname` retain stdout and stderr
in the buffer after returning to the prompt; interactive commands still receive
the terminal. The setting persists; `/set ui.mode classic` restores the
terminal scrollback behavior. Buffer mode restores the shell's screen
and mouse handling on exit and during terminal handoffs. Hold Shift to select
text using your terminal's normal mouse selection. Press Esc or left-click to
dismiss the selection while keeping your scroll position and draft. Saved
conversations remain available separately through `/msg log` and the project's
`.pmai/chats` files.

In buffer mode, `/provider use`, `/model`, `/agent`, `/chat`, `/tab`, and `/subagents`
open selection dialogs. Move one row at a time with the mouse wheel, arrow keys,
or `j` and `k`. Press `/` and type words to filter the list. Every word must match,
ignoring case and word order. While typing, move with the arrows or wheel and
press Ctrl+U to clear the filter. Press Enter to select or Esc to cancel.
`/model` lists the current provider's models and applies the selection to the chat
and its tasks.
`/model -chat` shows the current assignments. Switching primary agents follows
the same behavior as `/agent use ID` and can clear the current conversation.

`/fork MESSAGE` copies the current tab's chat into a new tab and sends the
message there. The new tab is named from the message. `/tab fork TITLE` creates
a titled copy without sending a message. `/sessions` opens a clickable sidebar
with the current chat, its subagent tree, and live process states. Use
`/sessions pick` to switch with the keyboard picker, or `/sessions off` to close
the sidebar. `/agent list` shows saved agent definitions.

`/msg log short` lists the first paragraph of every message with its original
number and message ID; 📌 marks pinned messages. `/msg pin NUMBER` pins any message, including
instructions and tool messages; negative numbers count from the end. A full
message ID also works. `/msg pins` shows pinned messages in full;
`/msg pins short` lists their first paragraphs with the original message numbers.
`/msg pinlist` lists each pinned message on one line with its ID and first paragraph.
Inside `/msg chop`, `p` toggles the selected message's pin, and
`/msg unpin NUMBER` removes a pin; press Tab after `/msg unpin ` to complete
the available pinned message IDs. Pins are saved with the conversation, survive compaction
and portable exports, and appear in PocketMai's pinned-message bar below the
chat title. In PocketMai, use a message's **Pin Message** menu action; tap the bar
to jump to it or use the bar's menu to choose another pin or unpin it. Global
bookmarked messages remain a separate library across conversations.

`/set ui.editor COMMAND` picks the editor `/edit`, `/reply`, and the other
editor commands hand the terminal to; it is saved in the configuration and used
before `$EDITOR`, `$VISUAL`, and vim, which are what an unset (or
`/set ui.editor none`) value falls back to. The command may carry arguments,
as in `/set ui.editor code -w`, and the file path is appended to it.
In the default theme, successful tool results are yellow, tool starts are green, and
failed results are red. Unified diff removals and additions, including output
from `files_patch`, use dark red and dark green backgrounds. `/set limits.`
shows the per-prompt limits of the current
chat's agent; `/set limits.maxToolCalls N` and `/set limits.maxModelTurns N`
change them and persist the change into that agent's configuration. The
`--max-tool-calls N` and `--max-turns N` flags override both for one launch.
`limits.maxToolCalls` defaults to 0 (unlimited). A positive value caps each
prompt separately. Use `--no-tools` for a launch without tool calling.
`limits.maxModelTurns` defaults to 110; 0 means unlimited.
`limits.maxTotalTokens` defaults to `off` (no token cap per run).
`/set limits.runTimeoutSeconds 5m` sets the default timeout for each captured
`run_shell` call (1–600 seconds). Use `default` to inherit the tool-source
`runTimeoutSeconds` setting (60 seconds by default). An explicit tool-call
`timeout_seconds` overrides it; interactive calls still have no default timeout.
Reaching a limit no longer ends a task with an error. A run that spends
`limits.maxModelTurns`, `limits.maxTotalTokens` (`/set limits.maxTotalTokens
120k`), or `limits.maxSeconds` (`/set limits.maxSeconds 10m`; a long model call
is cut short at the deadline) pauses at a turn boundary: everything it did is
kept in the chat, the REPL prints `⏸ took 4m2s · model turn limit (50) reached`,
and asks what to do next. `extend` doubles the reached limit, saves it to the
chat and its configured agent, and resumes with a fresh run budget.
`extend N` saves N as that limit (seconds for a time limit). `yolo` disables
the reached limit, saves it as 0 (or `off` for token and time caps), and resumes.
Later prompts and resumed chats use the saved limit. Other limits stay as configured.
`stop` keeps the work so far; `answer`
continues with no more tool calls. The tool-call limit offers the same choice before asking the
model for a final answer. ACP clients, including PocketMai over Forwiroh,
also receive the choice. Extending in a remote client doubles the allowance
for the current prompt; `yolo` disables the reached limit for that prompt.
Ctrl+C or `/stop` dismisses the local choice, and
`/continue` can resume the saved work later. Slash commands remain available
at the decision prompt. A cancelled or failed turn is kept the same way, with
any tool call it never answered marked as not executed, so Ctrl+C is no longer
the end of the work. `/stop` is the command equivalent of Ctrl+C: it interrupts
the current turn and preserves undelivered messages. A new message with a
nonempty queue asks whether to submit it first, ignore it for that turn, or
clear it. If the last message is an unanswered user message, use `/retry`
or `/msg retry` to resend it with its attachments. Use `/continue` to resume
interrupted tool work.
Run-limit decisions are also shown with `tool.approval = yolo`.
A model call that fails — a dropped
connection, a 5xx — is repeated after `retry.delay` seconds up to
`retry.attempts` times (`↻ retry 1/2 in 5s: …`) before the turn fails.
Context-limit errors bypass these transport retries. The runtime learns a
reported window for that provider/model and offers context reduction before
another chat request. If no smaller transcript can be produced, it stops
without resending the same oversized request.
An OpenAI `cyber_policy` error stops immediately, including when it arrives during
streaming. Its message, code, and available HTTP status/request ID are retained.
Completed tool work and the conversation remain available after the rejection;
no automatic retry is sent. `/export debug PATH` saves the chat for local review.

`/set ctx.` lists the current settings whose keys start with `ctx.`, using the
same format as `/set`. Other setting prefixes, such as `/set retry.`, work too.
A context action prompt appears before a model turn once the conversation
reaches the agent's `ctx.compact` threshold, 64k tokens by default (using the
provider's count when available). Choose **prune old tool output**, **summarize older
context**, **keep context for this response**, or **stop**. The `yolo` approval mode does
not bypass this choice; choose `a` at the prompt to summarize without being
asked again for the rest of the session. The prompt also permits changing the
model or clearing the chat. Noninteractive CLI runs summarize automatically.
Pruning shows its expected savings, needs no model call, and keeps the first
800 and last 200 characters of large successful tool outputs, including search
and shell results. The middle is discarded. Errors, call arguments, conversation
text, and the newest exchange stay intact. The prune option is offered only
when it can save space. If pruning still leaves the context over the threshold,
the prompt offers summarization or keeping the remaining context.
Summarization replaces older exchanges with a model-written summary focused on
finishing the current task. The latest user request stays verbatim, together
with recent complete tool exchanges. By default this tail has a budget of
one quarter of the effective compaction threshold, capped at 8,000 tokens. Set the agent's
`autocompact.preserveRecentTokens` (or `/set ctx.recent 4k`) to override it;
`/set ctx.recent auto` restores the default. Zero keeps only the newest
exchange and the user request. Tool calls and results stay together, even when
the newest exchange exceeds this budget. Provider usage is supplemented with
an estimate for tool output and queued messages added since that call.
`✂ context: compacted 14 messages into a summary` reports that replacement.
`/set ctx.compact off` (`autocompact.tokens: 0` in the agent configuration)
disables the context action prompt entirely, and `/set ctx.compact 20k` sets
another threshold. `/set ctx.compact` shows the current setting.

For a small model, set `/set ctx.window 32768` to declare its total context
window. This persists as `options.contextWindowTokens` on the agent and is
inherited by derived workers. The runtime reserves reply space and a safety
margin, lowers the compaction threshold and recent tail to fit, accounts for
tool schemas and instructions before sending a request, and gives tools
smaller output budgets. `/set ctx.window auto` clears the explicit setting;
limits learned from provider errors remain available for the current process.
Named agents, including a separate `/model -compact` agent, can declare their
own window in their `options` configuration.

Manual `/chat compact`, `/chat recap`, automatic compaction, and smart/tool
summaries split oversized input into bounded pieces and consolidate the
partial summaries. This also handles a single message larger than the model
window. Each piece retains its summary template and focus; an unknown summary
model starts with a conservative 32,768-token window and adapts to context
rejections. All successful calls count toward usage and token/time budgets.
History is replaced only after the complete summary succeeds; empty,
truncated, or failed summaries leave it intact. The newest user request and
protected instructions still stay verbatim, so those alone must fit the chat
model's window.
`/set tool.calling text|xml|json` forces message-based tool calling for
models without native tools; `automatic` prefers native calls and otherwise
uses JSON, while `native` requires native support. The selected mode is saved
on the agent.
When a run spends its tool call budget, the remaining calls of that reply are
answered with an error and the model is asked to answer without tools instead
of the run failing. Replies are rendered as styled markdown while they stream:
headings, lists, task lists, quotes, rules, fenced code, footnotes, and pipe
tables whose cells keep their bold, code, and link styling and wrap to the
terminal width. `--no-markdown` or `ui.markdown off` prints replies verbatim,
output that is not a terminal stays verbatim unless `--markdown` is given, and
`NO_COLOR` keeps the structure without colors.
Up/Down and `Ctrl+P`/`Ctrl+N` move between input lines and through history.
`Ctrl+T` opens a new chat tab. `Ctrl+X` closes the focused chat or subagent
tab, just like clicking `[^x]` in buffer mode. Closing the last chat this way
opens a fresh conversation. `Ctrl+D` closes the current chat tab or exits
pmai when only one tab is open. `Ctrl+R` starts an
incremental reverse search; type to narrow it, press `Ctrl+R` again for an older
match, Return to submit it, or `Ctrl+G` to restore the original input. `Ctrl+A`
and `Ctrl+E` move to the beginning and end of the line. `Ctrl+B` and `Ctrl+F`
move one character back and forward in the prompt. Page Up and Page Down scroll
the focused frame. `Ctrl+B` and `Ctrl+F` also page when `/view` has focus.
`Ctrl+<` and `Ctrl+Shift+>` jump to the beginning and end of the focused frame
on terminals supporting extended keyboard protocols. `Ctrl+W` deletes the
previous word, and `Ctrl+C` cancels the active model or tool run without leaving
the REPL.
`Ctrl+L` clears the screen and redraws the prompt, keeping the current input,
cursor position and history search. It does not clear the conversation.
`Ctrl+Z` suspends pmai with the terminal restored; run `fg` in the shell to
resume the same input or active run.

[Context strategies and their tradeoffs](../doc/context.md) describes all modes.
The default is `adaptive`; explicit saved choices take precedence.

`/set ctx.strategy=smart` (config key `context: "smart"`) keeps small working
conversations intact. It reduces at 75% of the prepared input budget, after
reserving reply space and a safety margin. The trigger and recent-evidence tail
scale with `ctx.window`; without a known window the trigger is 16k estimated
tokens and the recent tail is 4k. Every user message, pinned evidence and the
newest complete tool exchange stay verbatim. Newly read code and tool results
reach the acting model directly. The brief is reused until enough new evidence
accumulates; queued corrections and changed evidence invalidate stale briefs.
Earlier evidence includes tool arguments, complete text and structured results,
files, and child-agent findings.
System/developer instructions, active skill bodies, and loaded proxy tool catalogs
are excluded from the brief-generation input. The conversation model receives
the brief alongside recent exchanges and the exact current user task.
Skills invoked for the current user turn, including `$NAME` and `/skills prompt`,
stay in the original user message. Skills loaded by tools stay in their tool
results. Repeated loads with identical arguments and instructions in the same
turn use a receipt. Skill instructions apply only to the task that loaded them. Each `list-tools`
result stays at its original call in the conversation so discovering more tools
keeps earlier messages unchanged. Active discovery exchanges survive a lossy
brief. Summary requests receive short receipts for these catalogs. Older
catalogs can leave the working context during normal history reduction.
System/developer instructions keep their original roles and text. Runtime
instructions and tool protocols count toward the prepared budget.
Binary attachments remain available unchanged. Automatic/manual compaction,
context-edit tools, and explicit output pruning protect active instruction
exchanges, including sibling tool results. Manual `/chat compact` retains all
system/developer instructions and stores summaries as conversation evidence;
older chats with system-role summaries remain readable as evidence.
Messages queued while a task is running steer that same task: its exact starting
request, corrections, loaded skills, and catalogs remain active. Continuing a
limit-interrupted process retains that task boundary; a new user turn starts
with a fresh active instruction scope.
The brief is disposable: saved history continues growing with the actual replies
and tool results, and `ctx.compact` still reduces that history when needed.
Exact instruction delivery does not guarantee that a particular model follows
the skill's workflow or output format.
Smart mode uses its own `prompts.smart` template, editable with `/edit smart`
or `/edit prompt smart`; it must contain `{{transcript}}`.
Only needed reductions add compact-model calls; their usage counts toward
statistics and token/time limits. If no compact model is assigned, the current
model is used. A failed or empty brief keeps the evidence available and lets the
run continue; that same reduction is not retried at every tool step.
`ctx.strategy` accepts `cache`, `size`, `smart`, `tools`, `adaptive`, `rolling`,
`inline`, `tool-loop`, and `tool-loop-summary`.

`adaptive` is the default. Under pressure it uses bounded excerpts from older
history, or a model brief if a compact model or custom smart prompt is configured.
In tool-capable runs it also prepares briefs ahead of pressure on supported
providers using a separate connection. Use `/set ctx.background off` to opt
out. See [Background compaction](../doc/context.md#background-compaction).
`/set ctx.strategy rolling` always uses excerpts and is useful for small or
local models. Both keep the current task, pins and active instructions exact.
The `context_recall` tool in the `context` group can search retained messages and
retrieve exact pages on demand. `/set ctx.window` supplies a context cap,
including room for the reply. Provider context errors can teach the runtime a
smaller window even with `ctx.compact=0`. The full history stays in the chat.
See [Context strategies](../doc/context.md).

`/set ctx.strategy inline` asks the acting model to put a short
`<SUMMARY>…</SUMMARY>` block before its final answer. The next request receives
that summary alongside new input, instructions, and pinned evidence. The
visible reply and full chat history stay available.

`/set ctx.strategy tool-loop` starts reducing tool-capable requests earlier
and carries the final answer into later turns without replaying the completed
task's raw tool traffic. `/set ctx.strategy tool-loop-summary` uses a model
brief inside the loop and carries forward a private summary alongside the
answer. The raw exchanges remain available through `context_recall` and chat
history. See [Focused tool loops](../doc/context.md#focused-tool-loops) for the
budget, fallback behavior, and how to compare the modes.

While a run is active, the status line reports cumulative `spent` tokens and
`think` tokens when the provider reports them. Thinking is a subset of output,
not extra tokens to add to the total. Counts become available after completed
calls; hidden reasoning cannot be reconstructed from streamed summaries.
Context size follows the prepared model request plus subsequent messages,
including schemas and runtime instructions, rather than the unreduced saved
history. It remains an estimate, separate from cumulative spending. Missing
usage estimates include reasoning text, tool arguments, and tool results;
provider-reported totals take precedence.

`/set ctx.strategy size` (config key `context`, default `adaptive`) turns on the cheap
half of that: before every model call the runtime replaces the body of any file
read while answering an *earlier* prompt with one line saying what it was and
how to read it again. This includes full files, `files_read_range`, and
`files_get_function` results. Everything read for the prompt in progress
stays (pruning inside a run made models re-read what they still needed). File
bodies can be a large part of a coding conversation and are often no longer
needed for a later prompt, so `size` can cut tokens; the price is that
a server's prompt cache is invalidated from the rewritten message on. `cache` preserves retained messages and can discard dispensable trailing
messages without changing the retained prefix. Provider caching can reuse that
prefix; actual savings depend on the endpoint. The
REPL prints `✂ context: pruned 1 old read result (12.3k → 2.1k chars)` when it
prunes. Those sizes are totals for the conversation; pruning only removes old
read bodies. Large search results, shell output, generated code in tool
arguments, and assistant prose remain, so the reduction can be small.
This automatic read pruning is independent of `ctx.compact` and does not ask
for a decision. It never enables summarization implicitly. Use the context
action prompt above for broader tool-output pruning or summary replacement.

`/set effort LEVEL [TEXT]` sets how hard the model thinks, with one scale for every
provider: `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, or `max` (the REPL completes them).
The level is stored as the agent's `options.reasoningEffort` and
`ReasoningEffort` (in `MaiCore`) turns it into whatever the endpoint's API
family takes — `reasoning_effort` for OpenAI (only on models that reason, with
`xhigh` where it exists) and generic endpoints, `think` for Ollama (`low`,
`medium`, `high` on gpt-oss, `true` elsewhere), `enable_thinking` for Qwen, `thinking: enabled` for DeepSeek, and the
`reasoning` object for OpenRouter; a field set in `options.additional` is never
overridden, and a value that is not one of the levels (`custom`, say) is sent
as `reasoning_effort` unchanged. The runtime also adds a system prompt section
that says how much care the task deserves, followed by `TEXT` when given, so a
model without a reasoning control hears it too. `/set effort` shows the current
setting. New CLI setups start with `low`; saved agent settings take precedence.
`/set effort default` restores the provider policy, which disables thinking
for DeepSeek Flash because that provider otherwise defaults to high effort.
`/set effort off` (or
`/nothink`) disables thinking where supported. For GPT-OSS, Ollama maps off
to low and native CFLLM starts in the final channel. These settings persist
on the agent. iOS uses the same MaiCore enum and request mapping, including
`xhigh` and `max`.

#### Thinking budget

Use `--thinking-budget 3000` for one invocation or `/set thinking_budget 3000`
to save a limit for the active agent. Run `/set thinking_budget` to inspect it. Use
`default` (or `-1`) to clear it. Zero requests thinking off without changing
the saved effort. An explicit off setting wins over a positive budget.

The optional `options.thinkingBudget` count is independent of effort and the
total output limit. OpenRouter gives a budget priority over named effort.
DashScope uses `thinking_budget`. For vLLM, include `vllm` in the provider ID,
name or URL and configure a compatible reasoning parser. It receives
`thinking_token_budget` alongside effort. For native GPT-OSS on CFLLM,
include `cfllm` in the provider ID, name or URL. pmai then sends
`max_reasoning_tokens`. A localhost port alone does not identify a server.
Other endpoints omit positive budgets. Switching endpoints keeps the saved count.

```sh
pmai --no-tools --provider cfllm --base-url http://127.0.0.1:9999/v1 \
  --model gpt-oss:20b --effort auto --thinking-budget 128 'Why can two threads lose counter updates?'
```

The budget limits the answer request's reasoning. A tight cap may reduce
answer quality. Use `--effort low` to skip the separate effort decision.

#### Automatic reasoning effort

Use `/set effort auto` to save automatic effort for an agent or `--effort auto`
for one invocation. A fixed effort, a zero thinking budget or `/hurry` takes
precedence. Choose the selector with `/set effort_model` or `--effort-model`.

| Selector | How pmai picks effort |
| --- | --- |
| `local` | Estimate from the request, goal and tool failures with no selector inference. |
| `default` | Reuse an existing routing decision when possible. Ask the chat model when needed. |
| `PROVIDER::MODEL` | Ask a configured chat or System One model when a fresh decision is needed. |

```sh
pmai --effort auto --effort-model local 'Debug this intermittent test failure'
pmai --effort auto --effort-model systemone::tev1:latest 'Review the proposed changes'
```

The second example assumes a configured System One provider named
`systemone`. A separate helper receives at most the first 512 and last 256
bytes of the latest request for long inputs, plus the selection criteria
and progress flags. Its request omits previous messages and tool output.
Choose a local provider if the excerpt must stay on the machine. A chat
selector has tools disabled and up to 32 output tokens. Any selector calls
count toward time and token limits. Missing providers, invalid labels and
managed chat agents such as ACP use a local estimate.

When automatic model routing already classified the request, pmai maps
mechanical work to low, coding to medium and hard work to high. A System
One tool decision can also ask for effort in the same request using its
existing state. A custom effort prompt uses a separate selection when
needed so its criteria take effect.

pmai saves the chosen level on the completed reply. Resuming the same
agent, provider, model and selector can reuse it when the local estimate
agrees or the user asks to continue. Routine tool calls keep the choice.
New input, a failed tool or malformed reply, recovery and goal reviews
can trigger reassessment. Short but difficult questions can fool the
local estimate. Use a fixed level when the required effort is known.

Use `/edit effortprompt` (also `/edit prompt effort`) to edit the shared
criteria in `prompts.effort`. For example, you can ask for low effort on
formatting tasks and high effort when debugging intermittent failures.
Clear the file and save to restore the built-in criteria.

A fixed level or `/set effort default` skips the decision call. `/reset effort`
returns the agent to the CLI's stock `low` level and preserves the custom prompt.

`/set ui.thinking status|line|three|five|full|activity` controls how reasoning
appears. The default, `activity`, shows only “Thinking…” in the status bar and
keeps each complete passage between tool calls. Selecting `activity` enables
buffer mode. `status` hides those passages. In buffer mode, `line`, `three`,
`five`, and `full` show a live preview in the status bar and keep the last
one, three, five, or all rows between calls. Long Activity blocks keep their
fold button in view and have a draggable scrollbar.

In classic mode, `line`, `three`, and `five` use transient scrolling rows above
the prompt. These clear at text or tool boundaries, cancellation and errors.
`full` prints all reasoning in grey italics. Pipes and captured output use
a plain status except for `full`, which retains plain reasoning.
`NO_COLOR` disables styling. The complete reasoning stays in the transcript in
every mode. iOS offers all modes except `activity` in Settings, keeps completed
reasoning in separate disclosure blocks, and preserves their order between
responses and tool calls. Its default is a five-line tail with an estimated token
and character count; the complete block is rendered only when expanded.

Provider mapping references: [OpenAI](https://developers.openai.com/api/docs/guides/latest-model),
[Ollama](https://docs.ollama.com/capabilities/thinking),
[DeepSeek](https://api-docs.deepseek.com/guides/thinking_mode/),
[Kimi](https://platform.kimi.ai/docs/api/models-overview),
[MiniMax](https://platform.minimax.io/docs/api-reference/text-openai-api),
[Gemma](https://huggingface.co/google/gemma-4-31B-it),
[Gemini](https://ai.google.dev/gemini-api/docs/openai).

| Backend/model | Shared effort mapping |
| --- | --- |
| DeepSeek Flash | Auto/off sends `thinking.type=disabled`; minimal/low maps to low, medium/high/xhigh to high, and max to max |
| Kimi K2.5/K2.6 API | `thinking.type` enabled/disabled |
| Kimi K2.5/K2.6 local | `chat_template_kwargs.thinking`; MLX template context |
| Kimi K3 | low/high/max; off requests low |
| Kimi K2 Thinking/K2.7 | Always thinking; no unsupported toggle sent |
| MiniMax M2.x | Always thinking; effort is prompt guidance |
| MiniMax M3 | `thinking.type` adaptive/disabled |
| Gemma 4 | `chat_template_kwargs.enable_thinking`; MLX template context |
| Older Gemma | Prompt guidance; no unsupported reasoning parameter |
| Gemini 2.5/3 OpenAI API | `reasoning_effort`; off is available only on 2.5 non-Pro |
| Ollama/OpenRouter | The host's API takes precedence over model-specific fields |

MiniMax reasoning is returned in tagged assistant content when continuing tool
calls. DeepSeek retains `reasoning_content` only for requests carrying native
tools, as its API requires; tool-free requests omit it so old thinking does not
inflate the context. Kimi retains it for continuation regardless of the display
choice. Gemma's `<|channel>thought` / `<channel|>` delimiters are
normalized alongside `<think>` by the same stream parser. Unknown providers can
still use explicit `options.additional` fields without frontend changes.

In buffer mode, `/tools` opens the current agent’s tool groups. Space toggles
the group default. Enter or a click opens the group, where Space, Enter or a
click toggles one tool. Changes save immediately. Individual overrides take
priority over group defaults. Esc returns to the groups, then closes the dialog.

Tools can be **direct** (schema listed), **proxy** (available through discovery),
**hidden** (callable by name), or **disabled** (unavailable). `/tools list` lists
plugin-defined groups with state totals and call counters; `/tools full` also
lists each group's tools with emoji icons. `/tools show GROUP|TOOL` says
what the group is for and prints every tool with its description, how it is
approved, and its parameters, then the group's settings — the same schema the
model receives, readable. `/tools set GROUP OPTION VALUE` persists
typed group settings and reloads the source; for example, Mastodon's instance,
API-key environment variable, and write permission are configured this way.
Group selections live on each `AgentDefinition`, while source credentials and options
live on `ConfiguredToolSource`, so every host uses the same configuration and
plugin API. Older native plugins without group metadata are grouped by their
tool-name prefix and described by the first sentence of each tool. MaiCore's
runtime-native families come with a description of their own that says what
they are for and how the tools work together: `subagent_start`, `subagent_status`,
`subagent_message`, `subagent_result`, `subagent_pause`, `subagent_resume`,
and `subagent_stop` form the `agents` group, the `chats_*` tools
`chats`, the `todo_*` tools `todo`, the `context_*` tools `context`, and the
`skills_*` tools `skills` (`AgentRuntime.builtInToolGroups`); enable or
disable each group independently on each agent.

GitHub reads work with optional authentication; posting requires a token. Export
`GITHUB_TOKEN` before starting pmai, or save a token with
`/tools set github githubAPIKey YOUR_TOKEN`; `/tools set github githubAPIKeyEnvironment GH_TOKEN`
selects another environment variable. The selected environment variable takes
precedence over the saved key. Enable the group with `/tools enable github`.
On iOS, set **GitHub personal access token** in Settings → Tools → Native → GitHub.
With no token, public access works as before. The token is a setting, never a
model tool argument. Private release links still require GitHub login in the browser.
[Authentication](https://docs.github.com/en/rest/authentication/authenticating-to-the-rest-api)
uses the same endpoints with a bearer token. For a fine-grained token, select
repositories and grant read permissions for Contents (files, commits, releases),
Pull requests, Issues, Checks (CI results), and Actions (job logs), as needed.
For posting, grant **Pull requests: write** for reviews and PR creation, and
**Issues: write** or **Pull requests: write** for conversation comments.
[Personal-token limits](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api)
are normally 5,000 requests/hour, compared with 60/hour for anonymous access.

The review workflow uses four tools shared by CLI and iOS:

| Tool | Arguments | Purpose |
| --- | --- | --- |
| `github_pr_comments` | `repo`, `number`, optional `page`, `limit` | Read conversation comments, reviews, and inline comments with IDs, locations, and reply relationships. Each category is paginated independently (10 entries by default, up to 30); increase `page` to continue. |
| `github_comment` | `repo`, `number`, `body` | Post a Markdown conversation comment on an issue or PR. |
| `github_review` | `repo`, `number`, `commit_id`, `body`, optional `event`, `comments` | Publish a review; `event` defaults to `COMMENT`, with `APPROVE` and `REQUEST_CHANGES` also supported. The summary `body` is required except for approvals. |
| `github_create_pr` | `repo`, `head`, `base`, `title`, optional `body`, `draft` | Open a PR from an existing pushed branch; `head` accepts `owner:branch` for forks. |

Before reviewing, read `github_pr`, `github_pr_diff`, and `github_pr_comments`.
Pass the full head SHA as `commit_id`. Each inline comment has `path`, `line`,
and `body`; `side` defaults to `RIGHT` (`LEFT` targets deleted lines). For a
multiline range, add `start_line`; `start_side` defaults to `side`.
Code suggestions use a fenced `suggestion` block in the inline body, for example:

````json
{
  "repo": "owner/repo",
  "number": 123,
  "commit_id": "0123456789abcdef0123456789abcdef01234567",
  "body": "Please handle the error before continuing.",
  "comments": [{
    "path": "src/main.c", "start_line": 20, "line": 21,
    "body": "```suggestion\nif (!result) {\n  return false;\n}\n```"
  }]
}
````

All comments in `github_review` are published in one request. Writes follow
the existing tool approval settings and return the created ID and URL. They
are not retried automatically. Use `gh`/git for branches, commits, pushing,
merging, and other GitHub operations.

MCP tool names are namespaced as `<toolNamePrefix>::<remoteName>`, or
`<server-id>::<remoteName>` when no prefix is configured. Connecting an enabled
MCP exposes all of that server's discovered tools to every agent; the server is
the enable/disable unit. Obsolete names left in an agent after an MCP rename are
ignored instead of preventing the REPL from starting. Agents still explicitly
list non-MCP tools and child agents they are allowed to use.
`MaiStandardToolsPlugin` provides date/time, the `calc` calculator,
network, and workspace-scoped Files tools.

### Remote pmai hosts

In the REPL, `/remote serve` shares the host's indexed projects and saved chats
over Forwiroh by default. Its ACP gateway listens only on loopback, and paired
devices connect through the encrypted transport. Each new device needs separate
approval for the device and for ACP chat access. In buffer mode, each request
opens a picker with **Accept** and **Reject**. Press Esc to leave a request
pending. Use `/remote accept` or `/remote reject` to revisit it or to decide
from classic mode.

Use `/remote serve --protocol local` for a direct LAN WebSocket gateway. Add
`--path PATH ...` to restrict the shared directories or `--port PORT` to change
the listener port. With `--protocol local`, `--loopback` listens only on
`127.0.0.1`.

For encrypted access across firewalls, install the
[OpenTunnel CLI](https://github.com/anomalyco/opentunnel) on the serving machine,
then run:

```text
/remote serve --protocol opentunnel
```

pmai starts its gateway on loopback, publishes it using a dedicated OpenTunnel
profile, and prints a pairing QR and `pmai-acp://` connection URI containing the
public `wss://` address. pmai saves its dedicated profile name in
`~/.pmai/remote-server/opentunnel-profile.json`; OpenTunnel keeps the identity
and certificates in its own storage so the URL can be reused. Initial
certificate provisioning can take a few minutes. `/remote stop`, REPL exit, and
Airplane Mode stop both the gateway and the managed publisher. The tunnel
identity remains available for the next run. No OpenTunnel library is linked
into pmai or PocketMai; only the publishing host needs the external CLI.

On another CLI, use `/remote pair URI_OR_PROFILE_FILE [NAME]`, accept the request
in the serving REPL, then use `/remote connect NAME`.
In PocketMai on iOS, open Hosts → Add Remote Host and scan the QR or paste its
connection URI, save it, and select the host. Accept its pairing request in the
serving REPL. Both clients use individual credentials after approval.

Use the same `/remote` command for files and shell access, without connecting a
chat or calling a model:

```text
/remote ls workstation
/remote ls workstation "src/my folder"
/remote get workstation "output/report.pdf" ./
/remote put workstation "./my document.pdf" uploads/
/remote run workstation git status
/remote run workstation printf '%s\n' "$PWD" | sort > paths.txt
```

`ls` includes hidden files and all directory pages. `get` and `put` transfer one
binary file, up to 32 MB, and replace an existing destination. Omit the destination
to use the source basename. Local paths use the REPL directory and expand `~`;
remote paths use the directory saved when pairing. A trailing `/` on an upload
destination appends the source basename; a download can target a local directory.
Quote paths and host names containing spaces. Remote Files permissions and the
host's enabled `run_shell` tool still apply.

Everything after `run HOST` goes verbatim to the remote shell, including quotes,
variables, pipes, and redirects. Each command starts in the paired directory;
use `cd subdir && command` to run elsewhere. Ctrl+C cancels the operation and
closes its workspace connection; a command on an ACP host may continue running.

For several commands on one host, enter shell mode:

```text
/remote shell workstation
uname -a
git status
exit
```

In an interactive terminal, this opens the same live host PTY used by mobile,
including Forwiroh connections. Directory changes, environment variables, shell
history, and interactive programs such as `vim` work across commands. Ctrl+C
interrupts the host program; `exit` or Ctrl+] closes the shell and returns to
pmai. Terminal resizing is forwarded to the host. A disconnect ends the CLI
relay and restores the local terminal; run the command again to open a new shell.

Windows hosts provide live terminals through ConPTY on Windows 10 version 1809
or later. They prefer PowerShell, falling back to Command Prompt; `PMAI_SHELL`
can select a different installed shell executable. Native Windows workspace
paths, including drive-letter paths and UNC shares, can be saved when pairing.

Use `/remote shell workstation live` to require a live PTY, or
`/remote shell workstation cmd` to force command/result mode. The default `auto`
uses command/result mode for hosts without PTY support (including OpenCode),
and for piped REPL input. In this mode the prompt becomes `workstation>` and
every line starts in the paired directory with a fresh environment. `exit`,
`/exit`, or `/remote shell off` returns to pmai; `/remote` commands remain
available for transfers or switching hosts, and `/quit` exits pmai.

`/shell` follows the active chat: a chat opened with `/remote connect HOST`
uses that host's shell. Use `/shell local` to stay on this machine.
In buffer mode on macOS, Linux and Android, a local shell opens in its own
tab. Enter commands at the `$` prompt. Switch tabs while a command runs
and return to its output, directory and environment. Use Ctrl+C to interrupt
a command or `exit` or Ctrl+D to close the tab. For full-screen programs,
`/shell live` gives the shell the terminal until you exit.
On a remote host, `/shell live` requires a live PTY and `/shell cmd` forces
command/result mode. `!COMMAND` always runs locally.

OpenCode hosts use the same file and shell commands. Run `opencode pair --remote`
on the host, then pair its printed link (or saved QR image) with an explicit name
and absolute project directory:

```text
/remote pair 'https://HOST/auth/connect/CODE' dev /home/me/project
/remote ls dev
/remote put dev ./input.bin input.bin
/remote run dev uname -a
/remote connect dev
Hello from the CLI
/shell
uname -a
exit
/remote disconnect
```

The optional third pairing argument also selects a different served directory
for pmai hosts. OpenCode uploads require its experimental binary write endpoint;
older servers without it report an HTTP error. `/remote connect` opens native
pmai/ACP or OpenCode conversations. Messages, reasoning, tool activity and
permission requests use the host's agent. Each saved CLI chat retains its own
host session; reopening it with `--resume` continues that session. OpenCode
keeps its model and agent settings on the host. File and shell access also
works without connecting a chat.

To use a tunnel or TLS proxy you manage separately:

```text
/remote serve --protocol opentunnel --url wss://YOUR-TUNNEL/acp
```

This also binds to loopback but leaves the external publisher's lifecycle to
you. For other proxies, use `--protocol local --loopback --url wss://HOST/acp`.
`--url` selects the address exported in the QR/profile; `--address IP` selects
only the advertised host and cannot be combined with `--url`. Plain `ws://`
connections should be used on trusted private networks. OpenTunnel encrypts
the public connection; pmai still requires operator-approved pairing.

### OpenAI HTTP server

In the pmai REPL, run `/remote serve --protocol openai` to expose configured
agents and providers at `http://127.0.0.1:11435/v1`. Add `--tools` to enable agent
tools. `/remote list` shows the endpoint and `/remote stop` stops it. The server
also exposes OpenAI-compatible transcription, speech and voice discovery routes.
See [audio server usage](../doc/audio-server.md) for model selectors, Groq and
native speech, streaming formats, authentication and examples.

### ACP and MCP

pmai speaks the Agent Client Protocol both ways and serves MCP too. `pmai --acp`
exposes the selected agent to any ACP editor (Zed, JetBrains, …) over stdio;
`pmai --mcp` exposes it as a single MCP tool. Diagnostics go to stderr so the
JSON-RPC stream stays clean.

The other direction treats a remote ACP agent as an ordinary MaiCore provider:
an `AgentDefinition` whose provider is `kind: "acp"` is selectable, spawnable,
and delegable like any other agent. `/agent acp list` shows the builtin catalog
and which agents are installed. `/agent acp add NAME [COMMAND ARG ...]`
registers one. For example, `/agent acp add agv` selects Antigravity and
launches its native ACP server, `agy acp`, when you send a prompt.
See the [Antigravity demo and ACP guide](../doc/acp.md#antigravity-demo).

### Memory

Durable notes about the person an agent works with — stable facts, standing
preferences, habits worth carrying between chats. pmai keeps one per project in
`.pmai/memory.md`; PocketMai keeps one in its settings. The text, the envelope
it is injected in, the prompt that extends it, and the tools that read other
chats all live in `AgentMemory.swift`, so both hosts behave the same.

The notes are added to the system prompt of top-level runs only, wrapped in an
envelope that says they are inferred, may be stale, and always lose to what the
person is saying now. A subagent grepping a file never sees them, and nothing is
written into the stored transcript: memory is run-scoped context.

```
/memory                      show the notes and how they are configured
/memory edit                 edit them in $EDITOR (same as /edit memory)
/memory learn [FOCUS]        fold this chat into the notes
/memory learn --all [FOCUS]  fold every chat in this project into them
/memory add|set TEXT         append one note, or replace them all
/memory clear                forget everything
/memory reload               re-read the file after editing it elsewhere
/memory on|off               whether the notes reach the model
/memory scope none|project|all   chats the chats_* tools may read
/edit memory-prompt          edit the template /memory learn uses
```

Learning is a merge, not a rewrite: the existing notes travel with the request
and the model returns the complete set, so `/memory learn` never silently
forgets. `prompts.memory` overrides the template (`{{transcript}}` is required;
`{{memory}}` and `{{focus}}` are optional).

`chats_list`, `chats_search`, `chats_read`, and `chats_read_document` let an
agent use other chats as a source of information. `memory.scope` bounds them:
`none` keeps other chats private, `project` allows this project's, and `all`
crosses working directories. Enable them for an agent with `/tools enable
chats`; each call asks for approval.

### Context tools

An agent can tidy its own conversation instead of carrying every detour to the
end. `context_list` numbers the messages with their sizes and a preview;
`context_remove` drops messages by number, range, `last N` (the most recent
ones), or `all` (a tool call and its result always go together);
`context_rewrite` replaces one message's text, for example a wrong instruction
or a long tool result reduced to what matters; and `context_compact` replaces a
stretch (`all` by default) with a summary — one the agent writes, or, when it
leaves `summary` out, one the runtime asks the model for with the compaction
prompt, guided by an optional `focus`, exactly as autocompact does. Edits are
queued while the turn runs and applied before the next model call, so the
following turn already sees the smaller context; the REPL prints
`✂ context: removed 3 messages (12.3k → 2.1k chars)`. The system prompt, the
latest user prompt, and the turn in progress cannot be touched, and a task
that should start with no history at all belongs in a child agent
(`subagent_start`). The tools live in
`MaiCore` (`MaiContextTools`), are part of the default agent's set, and
`/tools enable context` adds them to another. The three editing tools follow
`tool.approval`, like other tools. The edited conversation is what gets saved, so what an agent
removes is gone from the chat.

### Todo list

A task list the agent plans with and ticks off as it works, and that the
person can read and edit. pmai keeps one per project in `.pmai/todo.md` as a
Markdown task list (`- [ ] pending`, `- [x] done`); PocketMai keeps one in its
Todo tool settings. The item, the Markdown form, and the tools live in
`AgentTodo.swift`, so both hosts behave the same.

`todo_list` shows the numbered list. Pass `pending: true` to omit completed
items and keep the original numbers. `todo_add` appends pending items (one per
line adds several at once), and `todo_done` ticks off one or several by number
or title fragment, separated by commas or newlines. Both answer in one line,
not with the whole list, and their descriptions tell the model to plan only
work of five or more steps: ticking off seven steps one call at a time cost a
benchmark run more tokens than the edits themselves. The list persists across
chats, and every call reads the file afresh, so editing it by hand is fine. The tools run without asking for
approval; they are part of the default agent's tool set, and `/tools enable
todo` adds them to another. Naming `todo` (or `chats`) in an agent's
`toolGroupNames` is enough: the group is expanded into tool names at startup
like a plugin group, and a saved chat adopts its agent's configured tool set
when it is opened, so a chat started before a group was enabled sees the new
tools too.

```
/todo                      show the list, numbered
/todo add TEXT             append one pending item
/todo done NUMBER|TEXT     mark an item done
/todo del NUMBER|TEXT      drop an item; the ones after it move up
/todo edit                 edit the list in $EDITOR
/todo clear                remove every item
/todo path                 print where the file lives
```

### Local documentation and source retrieval

`vdb` indexes files in the Files workspace and returns relevant passages for
RAG with their source path, 1-based line range, and ranking score. Both pmai and
PocketMai use MaiCore's Swift engine and the same `MaiStandardTools` tool.

```
/vdb index docs
/vdb index Sources
/vdb query how are refresh tokens renewed?
/vdb status
/tools enable vdb
/vdb del docs/old-guide.md
/vdb clear
```

The model calls `vdb` with `{"action":"index","path":"docs"}`, then
`{"query":"refresh token","limit":5}`. An optional query `path` restricts
retrieval to a file or folder; `max_bytes` bounds the total passage text. In
PocketMai, enable **Local documentation** and workspace access in its tool
settings. It uses the chat's selected working folder, or FilesData by default,
including security-scoped folders from Files and iCloud Drive. It is available
in Airplane Mode. Selecting Files tools separately is optional.

Snapshots persist in `.pmai/vdb.json`. Reindexing a file replaces its passages;
reindexing a folder refreshes changed files and removes sources no longer in
that folder. Failed imports are reported and their previous snapshots retained.
Remove and clear only change the index. A read-only Files workspace permits
queries and status but disallows index changes. Traversal skips hidden and
generated directories and honors Git/Mercurial ignores where those programs are
available. Index one folder at a time when it exceeds 2,000 files. The complete
index is bounded to 20,000 passages and 64 MB.

Source files, extensionless text, Markdown, and supported document attachments
(DOCX, PDF, EPUB, JSON) use the shared document importer. Passages contain up to
2,400 characters with a small line overlap; long lines are split too. For
converted documents, line ranges address the converted text. UTF-8 result
budgets preserve complete characters and mark truncated passages explicitly.

The default retrieval is local **sparse TF-IDF cosine plus BM25**, with an
inverted index of actual terms. There is no hashing into a small fixed vector,
no KD-tree, and no model download. Queries never change corpus statistics;
source updates rebuild weights together, so insertion order cannot leave old
vectors with incompatible weights. Smoothed frequencies keep common terms
useful even in a single-document collection. Tokenization preserves code
identifiers and also splits camel case, acronyms, and underscores. Unrelated
queries return no passages. This is lexical retrieval: synonyms without shared
terms require a trained embedding model.

Hosts that have such a model can inject a `MaiVectorEmbeddingProvider` into
`MaiVectorDatabaseTool` to add exact dense cosine retrieval. Embeddings are
batched and persisted with the provider's identifier. Every passage and query
must use the same model and dimension; errors never silently fall back to
another vector space. Clear the index before changing providers. The built-in
CLI and iOS configuration use the local sparse mode by default.

### Skills

A skill is a folder holding a `SKILL.md`: front matter giving a `name` and a
`description`, then the instructions to follow as the body, with any scripts
or reference files beside it. It is the layout other coding agents use
(`<skills dir>/<name>/SKILL.md`), so a skill written for one of them works
here unchanged. pmai reads the project's `.pmai/skills` and `~/.pmai/skills`
(`$PMAI_HOME/skills` when the home is relocated); a project skill shadows a
home one of the same name. The catalog, the front-matter reader, and the
tools live in `AgentSkills.swift`.

Each skill is also a `skills_<name>` tool, described by the skill's own
description, that answers with the instructions when the model calls it, so a
model that sees `skills_aicommit` can pick it up the way it picks up any
tool. The runtime tells the model to load a named or matching skill before doing
its task, then perform the steps and honor its final-answer format. The `skills`
group holds them all: `/tools enable skills` (or naming
`skills` in an agent's `toolGroupNames`) offers every skill, present and
future, while `/skills enable NAME` and `/skills disable NAME` change one
skill at a time. Disabling a member preserves group membership, so new skills
still inherit the group's policy. `/skills direct|proxy|inherit NAME|all` sets
its exposure; exact skill settings override the group, like any tool. The
tools run without approval, and every call reads the file afresh, so editing
a skill takes effect at once. A skill whose front matter says
`disable-model-invocation: true` is never offered as a tool.

`/skills prompt NAME [TEXT]` — or `$NAME [TEXT]`, which also reaches the
user and builtin prompts — sends the skill's instructions, then `TEXT`, as
the next message when the skill's tool is enabled for the agent.
Where the body says `$ARGUMENTS` the
text goes there instead. The message carries the instructions inside a
`<skill name="…" directory="…">` envelope identifying its resource folder.
Project paths such as `AGENTS.md`, source files, and output files remain
relative to the workspace.

```
/skills                    Toggle skills in buffer mode (Space, Enter or click, Esc closes)
/skills list               List skills with status and call counts
/skills show NAME          print a skill's file, tool state, and instructions
/skills add NAME           create a skill in your editor, including its folder and SKILL.md
/skills add NAME "DESCRIPTION" "PROMPT"  create a skill directly
/skills edit NAME          edit SKILL.md (same as /edit skill NAME; creates new names)
/skills import ZIP_OR_FOLDER  import a skill and its supporting files
/skills del NAME           delete the skill folder and its supporting files
/skills enable NAME|all    offer a skill, or every skill, to the current agent
/skills disable NAME|all   disable a skill (or every skill) for this agent
/skills prompt NAME [TEXT] send an enabled skill's instructions, then TEXT
/skills path               print the directories scanned
/skills reload             rescan the directories (every /skills command does)
```

New skills are created in the project and enabled for the current agent.
Add `--user` before the name or path to use your home skills folder instead.
Editing and deleting target the visible copy; `--user` or `--project` selects
a specific copy. Quote names, descriptions, prompts, and paths containing spaces.
Imports accept a folder or a ZIP containing one skill, either at the archive root
or inside a containing folder. Existing skills are never overwritten by import.
Edits preserve supporting files, and the runtime picks up changes immediately.

In PocketMai, open Settings → Tools → Skills to create a skill with a name,
description, and prompt, or import a ZIP/folder from Files. Tap a skill to edit,
use its switch to enable it for the selected agent, and use its actions menu to
delete it. Created and imported skills are enabled automatically.

### Agents and subagents

`/goal TASK` runs a bounded plan, execute and review loop in the current chat.
The coordinator can delegate focused work, verifies results and records each
decision with evidence. `/goal --iterations N TASK` changes the default eight
review allowance; `/goal` shows state, `/goal resume` continues saved work and
`/goal clear` removes it. `/stop` and normal run limits remain available.
Coordinator and worker guidance follows each agent's reasoning effort. See
[`doc/agents.md`](../doc/agents.md#goal-execution) for the workflow and limits.

An agent definition is a saved setup — provider, model, system prompt, tool set,
and limits — that people switch between with `/agent use ID`. Each one carries a
`description` saying what it is for, which a delegating model also reads when it
picks an agent for a task, and an `enabled` flag that parks a setup without
deleting it. `/agent list` groups definitions into ACP agents, local pmai agents
(including those using remote model providers), and task agents, sorting IDs
alphabetically within each group. Assigned task agents appear once in the task
group, with their task names. Colors distinguish the groups and the current and
disabled agents; redirected output stays plain text. Each entry shows its purpose
and provider/model; `/agent show ID` shows full settings, including the URL.
`/agent describe ID TEXT` sets the purpose separately from its instructions;
omit TEXT to read it. `/agent enable|disable ID` parks or enables a definition.

A running instance of a definition is a process with a **pid**. `/job` (or
`/job tree`) draws them, `/job log PID` prints one agent's own transcript,
`/job pause PID` pauses the subtree after its current step, and
`/job resume PID` lets it continue with any queued messages. In buffer mode,
`/agent pause` and `/agent resume` open a picker when you omit the PID.
`/job kill PID` cancels it and everything under it.
`/agent list` shows saved definitions. The former `/agent tree|log|stop|continue|kill|focus|clear`
commands still work as compatibility aliases; `/help job` describes process control.
Pausing waits at runtime boundaries; killing requests cancellation rather than
sending an operating-system signal.
Any agent that is allowed
subagents can start more, so the result is a tree, bounded by
`limits.maxSubagentDepth` and `limits.maxSubagents` across the whole tree. A
child started when every slot is busy is not refused: it is registered as
`queued`, shows as such in `/job tree`, and starts by itself, in order, when
a sibling ends; `subagent_start` with `wait` false says `Queued researcher as #5`,
and a blocking start simply waits its turn. A child that hits a run limit
comes back to its parent as an error carrying whatever it said last, and the
whole tree shares the run's turn, token, and time budgets.
A chat is one process for its whole life, so a child started in the background
three turns ago is still addressable by the run that started it. Every process
has an inbox: `AgentSupervisor.post(_:to:)` queues a user message, and the run
appends it to its transcript at its next model turn — emitting
`AgentEvent.userMessage` — or goes round once more when it arrives while the
model is answering. Hosts pre-register a chat's process with
`AgentRuntime.allocateProcess(agentID:)` so messages can be queued before the
first turn, and read a child's events (tagged with the child's pid, background
or not) to show its work.

Subagents are disabled by default: enable the `agents` tool group and set the
agent's `limits.maxSubagents` above zero. `subagent_start` takes a three-part brief
— `context`, `task`, and `output` — plus an optional `agent`, and waits for the
answer unless `wait` is false. An optional `title` explains why the child is
running in `/job` and `subagent_status`; it defaults to a summary of `task` and
is saved with the job. The title stays visible alongside the current activity.
`subagent_status` lists children, shows a nested tree with `tree: true`, or searches
one child's context with `pid` and `recall`. `subagent_message` queues a follow-up
for a live descendant. `subagent_pause` and `subagent_resume` control that
descendant and its local subtree by PID. [Examples](../doc/agents.md#following-up-on-a-delegated-task)
show how to steer a job and retrieve evidence. `subagent_result`
collects a background answer, and `subagent_stop` cancels a subtree. A caller
may address pids inside its subtree. The former `agent_*` names, `spawn_agent`,
and `agent_launch` remain callable as aliases.

What an agent may call is always its definition's tool list, wherever it sits
in the tree. `toolDelegation` decides whether it may also hand work to a child.
`inline` is the default: the agent runs every call itself. `subagent` keeps the
agent's own tools and lets the enabled `agents` group send bulky work one level
down to a child whose transcript is discarded — the chat grows by one answer
instead of by a call and a result for every step, while small calls still run
in place. `/set delegation off|subagent` toggles it and persists it on the
agent. With no child definition named, MaiCore derives a `<agent>.worker` that
inherits the parent's provider, model, and tools.

`prompts.delegation` is the template a brief is rendered through (`{{task}}` is
required; `{{context}}`, `{{output}}`, `{{agent}}`, and `{{cwd}}` are optional),
and `prompts.worker` holds the derived worker's instructions. Both fall back to
MaiCore's built-in text and are editable with `/edit delegation` and
`/edit worker`. See `doc/agents.md` for the design behind all of this.

The tool family itself lives in `AgentProcessTools`, apart from the runtime,
so a host with a tool loop of its own offers the same tools over the
same `AgentSupervisor`: `definitions(offering:delegating:)` builds the
schemas, `StartArguments` parses a call, `register` and `run` (or `launch`,
which does both in a task of its own) put a child in the table and record how
it ended, and `status`, `message`, `result`, and `stop` handle the other calls.
`AgentSupervisor.complete` marks a host-driven process idle between turns.
PocketMai runs its children this way — each one an isolated run of its own
tool loop in a Swift task — and `AgentRuntime` uses the same code for the
children it starts, so an agent behaves the same wherever it is started.

In buffer mode, `/mcp` opens the server list. Space connects or disconnects
a configured server for all agents and saves its startup state. Enter or a
click opens a connected server’s tools. Space, Enter or a click toggles one
tool for the current agent. Esc returns to the server list.

`/mcp list` shows configured servers and their live state.
`/mcp info [ID]` shows connection settings, protocol and resource details, and
the same tool help, exposure modes, and call counts as `/tools show mcp/ID`.
Omit ID to inspect every server. Disabled servers include saved settings and
recorded tool call counts. Environment and header values and bearer tokens
are not printed.
Add and connect a stdio server without editing JSON using
`/mcp add COMMAND [ARG ...]`; the command basename becomes its ID. Use
`/mcp add --name ID [options] -- COMMAND [ARG ...]` when a different ID or
options are needed. `/mcp enable ID` and `/mcp disable ID` reconnect or
disconnect the complete server tool set and persist the state. `/mcp del ID`
disconnects the server and deletes its saved configuration and per-agent tool
references. Run `/help mcp` for the full option list.

MCP requests default to 180 seconds for both stdio and Streamable HTTP. Set
`timeout` on an entry in `mcpServers`, or pass `--timeout SECONDS` when adding
it, to override that server's deadline. For slow Mail automation, for example,
set `"timeout": 300` on the `apple-mail-mcp` entry. Explicit timeouts remain
unchanged when the default changes. PocketMai's Tool Call Timeout also defaults
to 180 seconds and offers Continue, Skip, or Interrupt when it expires.

Stdio requests send `notifications/cancelled` on timeout or client cancellation,
except during initialization. Servers may ignore cancellation. If a request
times out or its connection fails after sending progress messages or logs,
the tool result retains that text, marked incomplete and with `isError: true`,
for the next model turn. Partial output is bounded to 64 KiB per request;
unfinished JSON frames are not treated as results. Stdio stderr is retained
as diagnostics. A shortened terminal preview does not shorten the tool result
sent to the model; `/set ui.toolResultLines all` shows the full result.

`web_fetch` preserves plain text and source code. HTML defaults to compact
plain text. Set `"html2md": true` on the initial URL fetch to keep Markdown
headings, lists, and external links. If parsing fails, the tool falls back to
plain text. Cached pages keep the original output format. To save tokens,
combine `query` with a small `max_bytes`.
The default page is at most 16,000 UTF-8 bytes. Use `max_bytes` for up to 256,000 bytes or
`0` for metadata only. Downloads are capped at 16 MB while receiving data,
including chunked responses. Each successful fetch returns a `source_id`,
`totalBytes`, `offset`, `nextOffset`, and `truncated`. Continue with
`{"source_id":"…","offset":16000}` or search the whole remaining source with
`{"source_id":"…","query":"symbol to find","max_bytes":4000}`. A search returns
a page around the first literal, case-insensitive match at or after `offset`.
Offsets always address the UTF-8 text (after HTML extraction when applicable).

Sources are immutable in-memory snapshots shared by tools and child agents;
the least recently used snapshots are evicted at 16 sources or 32 MB. A missing
ID returns an explicit error; fetch its original URL again to obtain a new
snapshot. URL calls deliberately fetch fresh content, while source ID calls
never download. For large extraction tasks, fetch metadata only and pass the
ID or a file path plus a focused question to `subagent_start`. Ask for concise
findings with locations so the raw source stays in the worker's transcript.
Use file indexes/searches and targeted ranges for local data. Delegation still
requires the enabled agents tool group and respects the existing child limits.

`AgentRuntime` shares half of the remaining configured autocompaction budget
across a reply's tool calls as a default page-size hint (1–32 KB). Web and file
reads honor it when `max_bytes` is omitted; explicit sizes take precedence.
This estimate does not discover a local model's context window: set
`autocompact.tokens` to suit the model. In `size` context mode, web bodies from
completed prompts can be pruned like file reads, retaining the source ID,
URL and offset needed to recover them. The active prompt's data is retained.

The `files` group can list files, find approximate names, grep bounded UTF-8
content, convert documents to readable text, write or append text, create folders,
rename entries, and delete them. Existing files are edited in place with
`files_patch` (unique literal or regex replacement), which returns a unified diff.
For related edits, use one call with an `edits` array instead of a call per
replacement. Each edit takes `path`, `find`, `replace`, and optional `regex` and
`expected_matches`. A top-level `path` supplies the default for edits that omit it:

```json
{"path":"src/api.c","edits":[{"find":"old_name(","replace":"new_name("},{"path":"src/api.h","find":"old_name(","replace":"new_name("}]}
```

Up to 100 edits run in order against the staged results of earlier edits,
including repeated paths. All paths and matches are checked before any writes;
a mismatch rejects the batch without changing any files. Each file is written
atomically and produces one combined diff. A disk error during writing reports
any files already changed, so the model can continue without replaying edits.
Strict match counts remain in effect. Indentation and stale-context failures
include bounded candidate source text as JSON strings to help correct the call
without another read; candidates are never applied automatically.

`files_read` accepts `reads:[{path,start_line,end_line},…]` to read up to 20
independent files or ranges. Each item supports the ordinary read fields,
path permissions, conversion, and paging. Errors and continuation offsets are
reported per item; successful reads remain available if another item fails.
Default byte-page budgets are shared across the batch.
`files_grep` accepts `queries:["nameA","nameB"]` for up to 20 literal alternatives
in one scan, preserving punctuation without regex escaping. A single `query`
remains literal unless `regex:true` is explicit.

Prefer literal replacements for small edits, copying enough surrounding text
from a fresh read to match exactly once. `files_replace_range` is excluded from
the default catalog; custom hosts can opt in with
`MaiFileWorkspaceTool.makeTools(..., includeLineRangeEdits: true)`.
For complete function bodies in large source files,
`files_get_function` finds a function by name and reports its complete line and
UTF-8 byte bounds plus a body revision. `files_set_function` uses that revision
to atomically replace only the body, preserving concurrent edits to other
functions and rejecting stale edits to the same function. Its lightweight
locator supports common brace-, indentation-, and `end`-delimited languages,
including HolyC `.hc` files. `files_write` refuses to replace an existing file unless
`mode: 'overwrite'` is passed, so a model cannot clobber a file it meant to
patch. `filesRoot` confines every relative
path to one directory (including symlink checks), while `filesWriteEnabled`
removes the mutation tools when disabled. Mutations still go through normal
confirmation, and deletion is marked dangerous.

`files_mkdir` creates a directory and any missing parents using only `path`,
for example `{"path":"notes/reports"}`. It succeeds if the directory already
exists and refuses to replace a file. The legacy
`files_write` call with `create_directory: true` remains supported. Creating an
empty file uses `files_write` with `content: ""`.
`files_delete` removes files of any type or empty folders; pass `recursive: true`
to remove a folder and its contents. Deleting a symbolic link removes the link,
including a broken link, while preserving its target. These basic operations
are available in both iOS and the CLI without enabling advanced file tools.

`files_read` accepts an optional `format` in both the iOS app and the CLI REPL:

- `auto` (default) converts PDF, DOCX and EPUB to Markdown and extracts image
  text with OCR. HTML, JSON and source files retain their original text.
- `markdown` detects supported documents by content and filename and also
  converts HTML to Markdown. Other text, including JSON, stays unchanged.
- `text` reads the original UTF-8 source without conversion; binary input is
  rejected.

For example, `{"path":"report.pdf","format":"markdown"}` returns readable
Markdown in the tool result, and `{"path":"page.html","format":"text"}`
returns HTML source. Conversion is in memory and never rewrites the file.
`offset`, `nextOffset`, `totalBytes` and `max_bytes` refer to the returned UTF-8
text after conversion. Continue with the same path and format. Image OCR uses
Apple Vision on iOS/macOS and a locally installed Tesseract on other supported
platforms; PDF conversion requires PDFKit on iOS/macOS. Images yield recognized
text, not a description of their visual contents.

With the default Files workspace (no explicit `filesRoot`, or `filesRoot: "."`),
`/cwd` prints the process working directory and `/cd PATH` changes it; the model
has no tool for that, since every path argument already takes a relative or an
absolute path. The default workspace resolves its root on each tool call,
keeping an installed `pmai` binary aligned with the directory from which it was
launched. An explicit `filesRoot` remains fixed. Paths are relative to that
directory, and an absolute path is accepted as long as it lies inside it, so a
model can reuse a path a shell command printed; a path error names the directory
so the model can correct itself.

`/path` lists the current directory, effective Files workspace, session grants,
and access rules, grouped into Workspace, Defaults,
Additional paths, and Saved rules. Access labels use the theme's success (`allow`),
warning (`ask`), and error (`deny`) colors; pipes, redirects, and `NO_COLOR` stay
plain. `/help path` contains the commands and policy explanations.
On first startup, the CLI saves `ask`
rules for `/etc`, `~/.ssh`, and `~/.config`, plus an `ask` default for hidden
paths (dotfiles and dot directories, including newly created ones). Existing
configurations without `fileAccess` settings receive these defaults once.
The workspace is otherwise allowed by default.
Use `/path allow PATH` (or `add`) for an additional file or directory,
`/path deny PATH` to block a path even inside the workspace, and
`/path ask PATH` to require confirmation each time it is accessed.
`/path del PATH` removes an explicit rule or grant; inherited workspace and
parent permissions still apply. Denials override prompts and grants, and prompts
override grants. Directories include descendants; file grants cover just that
file. Relative paths resolve from the Files workspace, and quoted paths support
spaces. A trailing `/` marks a directory that does not yet exist.

Use `pmai --cd PROJECT --add-dir ../shared --add-dir ~/notes` to start in a
project and grant Files and `vdb` access to additional existing directories.
Relative `--add-dir` paths resolve from the launch directory selected by `--cd`
(`-C`). Grants appear under Additional paths. You can remove them with
`/path del PATH`, using an absolute path if the Files workspace or current
directory has changed. Existing path rules and hidden and sensitive checks apply.

Use `pmai --cd PROJECT --worktree [NAME]` (`-w`) to start in a separate Git
checkout of the current `HEAD`, on a new `pmai/NAME` branch. Omit `NAME` to
generate one. pmai reports the checkout path on stderr. The worktree and branch
remain after exit, and you can reopen the checkout with `--cd`. Use `--` before
an initial prompt, as in `pmai --worktree -- "Review this project"`.

`/path hidden ask|deny|allow` changes the hidden-path default; explicit path
rules override it, so `/path allow .env` can permit one hidden file. An explicit
parent grant also covers its hidden descendants. Searches still skip hidden
entries. Moving or deleting a directory checks its protected hidden descendants.
The `.tmp` scratch directory name is exempt from the hidden-path default;
sensitive filenames, other hidden ancestors, and explicit path rules still apply.

`/path outside ask|deny` controls paths outside the allowed scope (default: deny).
`/path symlinks ask|allow|deny` controls links inside the workspace or an approved
directory that resolve outside allowed paths (default: ask). `ask` shows the link
path and resolved target for each operation; `allow` treats access through those
links as workspace access; `deny` rejects it. Explicit target rules and hidden or
sensitive path checks still apply. Following a link does not grant session access
to its target through a direct outside path. Searches still do not descend through
directory symlinks; an explicitly requested linked directory can be listed or searched.
Path prompts require a person even in `yolo` mode; unattended calls are rejected.
Paths explicitly named in prompts retain normal tool approval: `yolo` adds them
automatically, while `ask` and `smart` ask the person. Each addition prints a
`/path` hint so the grant can be reviewed, denied, or changed to ask. Setting
`outside deny` blocks these automatic additions; `outside ask` requires a person.
Rules and the hidden, sensitive, symlink, and outside policies are saved under
`fileAccess` in the active configuration and survive restarts. Automatic prompt
grants and `--add-dir` grants remain session-only. The policy applies to Files and `vdb` tools including
child agents, and checks resolved symlink targets. Searches omit denied subtrees, and
directory moves or deletions cannot bypass a protected descendant. Models can
inspect `/path` through `pmai_run`, but cannot change its policies or the Files
workspace. These are tool-level checks: `run_shell` and other tools retain their
own permissions. `/help path` lists the commands.

`/ps` lists the current chat's live main-agent shell commands with their OS
PID, agent name, `/job` ID, elapsed time, start time, working directory, and
command. Add `-a` to include all subagents, `-p` to show past commands with
duration and exit status, or `-ap` for past commands from every agent.
`/ps -k PID` kills a live command and its process group. It only accepts
processes owned by this chat; a saved PID is never used to signal a process.
Command records persist with the conversation and in exports, independently
of transcript compaction and `/job clear`. Restored unfinished commands are
marked interrupted with unknown duration. `/help ps` describes the flags.
Chats saved before command records existed recover their command history and
durations from the available run-tool calls and results; missing PIDs and
start times are shown as unknown.

The `run` group is one tool, `run_shell`, which executes code on this computer
with the privileges of the `pmai` process: the command line or script is saved
to a temporary file and run with the configured shell (`runShell`; a name looked
up in `PATH` or a full path, leading arguments such as `bash -e` honoured).
Other languages go through the shell (`python3 - <<'EOF' … EOF`), so there is
one schema to pay for on every call rather than four. The text is taken from
`command` or `script` interchangeably, since models mix the two up. Every call
may pass `args`, `stdin`, `cwd`, `timeout_seconds`, and `output`. Commands run
with color disabled and ANSI sequences are stripped from returned text.
On Windows, the default shell is the built-in `powershell.exe`; use PowerShell
syntax such as `Get-ChildItem` and `$args[0]`. Set `runShell` to `pwsh.exe`,
`cmd.exe`, or an installed Bash executable to use another shell. Calls with
only `args` launch a native executable directly, preserving literal argument
boundaries. Timeouts and cancellation terminate its Windows process tree.
For programs the person will operate, such as `vim`, `nano`, `less`, or a
language REPL, pass `interactive: true`, for example
`{"command":"vim notes.md","interactive":true}`. The CLI pauses its input
reader and hands over the terminal until the program exits, preserving any
unfinished prompt. The model receives the exit status; terminal input and
output stay out of the conversation. Interactive runs preserve the terminal
environment and have no default timeout; an explicit `timeout_seconds` still
applies. Omit `stdin` and `output` in this mode. It requires a foreground CLI
terminal and is unavailable in piped/server sessions.
`output: "auto"` (the default) returns small output but saves any stream larger
than 24 KB to a temporary file and reports its path; use `inline` to drop the
excess, `file` to save both streams immediately, or `none` to suppress them.
Captured runs are killed after the timeout (`/set limits.runTimeoutSeconds 5m`
overrides the tool-source `runTimeoutSeconds`, default 60), and `Ctrl+C`
terminates it. The tool is
marked dangerous, so it follows the `dangerous` approval setting, and the group
is absent on iOS. Use `/tools disable run` to remove it from an agent.
Streamable HTTP support is supplied by `MaiMCPPlugin`, so the transport is not a
dependency of the core runtime.

On non-iOS hosts, `MaiMCPPlugin` also supports the standard stdio MCP
configuration fields. `kind` may be omitted when `command` is present:

```json
{
  "id": "local-tools",
  "command": "npx",
  "args": ["-y", "your-mcp-package"],
  "env": {"EXAMPLE_API_KEY": "value"},
  "cwd": ".",
  "toolNamePrefix": "local"
}
```

The command inherits the `pmai` environment, with `env` values taking
precedence. A bare command is resolved through `PATH`; `cwd` is optional. Stdio
commands on Windows resolve native `.exe` and `.com` programs through the
semicolon-separated `PATH`. For a `.cmd` or `.bat` wrapper such as `npx.cmd`,
configure `cmd.exe` explicitly with `args` containing `/d`, `/s`, `/c`, and the
complete shell command, or use `node.exe` with the package's server script.
Arguments passed to native programs remain literal; shell syntax is enabled
only when you explicitly configure a shell. Stdio
MCP support, including its subprocess factory and public transport types, is
compiled out on iOS. The iOS app continues to support Streamable HTTP only.

Swift hosts should use `LocalExecutable.resolve(_:environment:workingDirectory:searchPath:)`
from MaiCore for program discovery, and `LocalProcess.configure` when launching
a subprocess. The resolver returns an absolute native filesystem path, handles
the host's PATH syntax and Windows executable suffixes, and rejects directories
and batch wrappers. An explicit `searchPath` replaces PATH and disables the
implicit Windows working-directory search; `LocalExecutable.searchPath(in:)`
provides the platform's PATH entries when a host needs to add fallback folders.

The example MCP entry is disabled so the example remains safe to inspect. Set
an HTTP URL or stdio command and enable it to connect its discovered tools.
The hybrid proxy is the default for agent profiles, including old profiles
that omitted `useToolProxy`; an explicit `false` remains respected. By
default, `files_read`, `files_grep` and `run_shell` are direct. Other enabled
tools, including `files_list`, `files_patch` and `files_write`, start behind `list-tools`
and `call-tool`. Raw `AgentRequest` SDK callers retain their native default;
hosts pass the profile's policy. `proxyExposedTools` remains supported as an
explicit fixed native set (an empty set means pure proxy).

Set **each tool or group** with `/tools direct|proxy|hide|disable|inherit TARGET`.
Individual overrides win over groups; group changes preserve those overrides.
`inherit` removes an override and returns to the allowlist/group/default.
`enable` adds a tool or group using the current default exposure. Tool policies
change availability and presentation; approvals still use the concrete tool.
Connected MCP servers default to available, but the same per-agent policy can
disable a server or a single tool. Qualified server groups use `mcp/SERVER`;
individual tools use their exact `PREFIX::NAME` or `mcp/SERVER/NAME`.

`hide` keeps a tool available by name while omitting its schema and name from
model discovery, including `list-tools` searches. Calls by known name, directly
or through `call-tool`, still use the same validation and approvals. Choose
**Hidden** in the GUI tool list, or save `"hidden"` in a tool/group policy.
Hidden tools remain visible in settings so you can change their mode.

```text
/tools proxy github
/tools direct github/pr
/tools direct github/issue
/tools disable github/ci_log
/tools hide github/issue
/tools proxy mcp
/tools direct mcp/myserver/search
/tools disable myserver::delete
/skills proxy all
/skills direct review
```

Automatic exposure is enabled by default (`/set tool.auto on|off`, or
`toolPolicy.automatic`). It promotes up to two inherited proxy tools after
at least three calls in the most recent 128 executed calls. Ranking uses
frequency, then recency. Calls count immediately, but the ranking window is
fixed at task start, including queued corrections and same-process resumes.
A new task uses the latest window. Infrequently used tools return
to the proxy. The three common tools remain direct. Explicit tool/group modes
and `proxyExposedTools` always win; automatic exposure never enables a disabled
tool or reveals a hidden tool. `/set tool.proxy on|hybrid|all|off` changes the
inherited default without clearing per-tool policies.

Counters accumulate under the concrete name, including MCP and skill tools,
regardless of whether the call was direct or proxied. Invalid, disabled,
denied, and discovery calls do not count. Lifetime counts and the recent name
window persist in `$PMAI_HOME/tool-usage.json` (normally `~/.pmai`), shared
across projects; group counts sum their current members. Arguments and results
are not stored there. Both `/tools show` and the visual Tools tab show counts.

The per-agent configuration for two direct GitHub tools is:

```json
{
  "useToolProxy": true,
  "toolPolicy": {
    "automatic": true,
    "groups": {"github": "proxy", "mcp": "proxy", "skills": "proxy"},
    "tools": {"github_pr": "direct", "github_issue": "direct", "github_ci_log": "disabled"}
  }
}
```

`doc/proxy.md` has the measurements behind the hybrid default.

Agents can force MaiCore's emulated tool loop with `toolCallingStrategy` set to
`text`, `xml`, or `json`. These modes send tool instructions as messages, parse
the model's response, execute the calls, return results, and continue until the
model answers. The default, `automatic`, uses native calls when the provider
advertises support and JSON emulation otherwise; it does not select XML.
`native` requires provider-native tool calling.

### Browse model capabilities

`/model list [PROVIDER] [SEARCH]` refreshes the provider catalog and lists models alphabetically,
with colored labels for declared Tools, Vision, Reasoning, Decision, Voice, and context size.
Combine filters such as `/model list ollama llama --tools --vision`, `/model list --voice`, or
`/model list --context 128K`. Labels remain readable in redirected output and with `NO_COLOR`.
Use `/help model` for the complete syntax.

MaiCore's `ModelDescriptor` and `ModelCatalogFilter` share these semantics with PocketMai's
full-screen model browser. The browser has feature pills, a context-size filter, bottom search,
and refresh; chat, provider, agent, folder, and speech settings expose one selection row.
Speech selection starts with audio-output models; System One starts with decision models.
Filters can be reset, and a model ID can be entered when discovery is unavailable.
Selecting a model that declares tools defaults its tool format to Native.

Discovery uses `/v1/models` (including pagination and compatible metadata extensions).
Recognized Ollama endpoints additionally enrich entries with `/api/show` capabilities,
context limits, and voices, using bounded concurrent requests and deadlines. Optional metadata
failures leave the original model visible; unknown features do not match feature filters.
Ollama speech uses `/v1/audio/speech` with WAV audio and model-specific `/api/show` voices,
including the model's `default` voice when no voice catalog is supplied.

### Automatic model selection

Choose **Auto** in the model picker, use `/model auto` in the REPL, or launch
with `pmai --model auto`. The chat keeps its configured provider and model as
its fallback. Choose a specific model again to return to fixed selection.

Use `/edit auto` to configure the policy, model profiles, and routing prompt
as JSON before or after selecting Auto. With `"mode": "first"`, the chat reuses
its initial choice. With `"mode": "turn"` (the default), pmai reevaluates each
new prompt. Leave the decision model blank to use the fast profile or the chat
model. Custom profile names use lowercase letters, digits, hyphens, or
underscores.

Saved agents can set `autoModelMode` to `automatic` to use the configured
policy, or choose `first` or `turn` directly.

```json
{
  "mode": "turn",
  "decisionModel": "local::qwen3:4b",
  "profiles": {
    "fast": "local::qwen3:4b",
    "review": "myai::review-model",
    "hard": "myai::reasoning-model"
  },
  "prompt": "For code reviews choose profile:review."
}
```

The decision model receives the latest text request, eligible profiles, and
any custom routing rules. A reply such as `profile:review` selects the exact
provider and model from the map. A task category uses the defaults below.
pmai reports the model and reason.

| Task | Profile order |
| --- | --- |
| Mechanical or routine | `cheap`, then `fast` |
| Ordinary programming | `coding`, then `hard` |
| Difficult reasoning or debugging | `hard` |
| Continuation of earlier work | The preceding reply's model, if still available in the profiles |

pmai uses the fallback model when the choice is uncertain, no suitable profile
fits, or the history contains media. Automatic picks check known context
limits. For routine work, refreshed catalog prices can prefer `fast` when its
published rates are unambiguously cheaper.

The OpenAI proxy lists `auto` in `GET /v1/models`. Send `"model": "auto"` to
`POST /v1/chat/completions` to use the profiles and decision model loaded when
the server started. Proxy requests route independently, including streaming
requests. Responses keep the `auto` model ID. Use a qualified ID
such as `myai::auto` to select a provider's own model named `auto`.

### REPL voice conversations

`/voice` toggles a separate voice agent while the text prompt stays available.
`/voice realtime` sends each utterance after `voice.silenceSeconds` of silence;
`/voice walkie-talkie` records until Ctrl+Space or `/voice send` finishes
transcription and sends the utterance. Ctrl+G or `/voice discard` drops the current
recording and partial transcript without sending, then pauses voice. Ctrl+Space
and Ctrl+G preserve your typed draft. Ctrl+Space also starts another recording
or interrupts the voice reply to let you speak. `/voice mute` (or `/voice pause`)
stops capture and playback. `/voice unmute` (or `/voice resume`) starts recording
again. `/voice off` stops the voice agent. A dedicated status
row shows what Ctrl+Space does now and follows the newest words as you talk.
Ctrl+] also interrupts a reply and never sends an existing recording. Recording
can start while the previous voice turn is still cancelling.

For hands-free interruption in the REPL, use headphones, set
`/set voice.bargeIn true`, then start `/voice realtime`. This opens the mic during
speech with system or command input. When a partial transcript differs from the
spoken reply, playback stops and the same recording continues, keeping your first
words. This is a text comparison, without acoustic echo cancellation. Speaker
leakage or nearby conversation can trigger a turn. Command input runs previews
automatically in this mode. OpenAI input and walkie-talkie use the keyboard.

Native macOS recognition revises partial text on device using vocabulary from
recent conversation turns. A local command can opt into the same vocabulary
with a `{context}` argument (for example, a Whisper prompt). For command and
OpenAI input, `/set voice.liveTranscription true` retranscribes the growing
recording roughly every second of speech. Slow previews skip intermediate
snapshots. This can add local load or repeated uploads and provider charges.
Only the final transcription is submitted. The OpenAI audio backend receives
no chat vocabulary. Restart voice after changing settings.

The voice process appears in `/subagents` and `/job`; `/subagents PID` opens its
text conversation. Voice inherits the starting chat's instructions and tools,
but keeps its own exchanges separate from text history and active text goals.
`/chat context reset` in the starting chat also resets the active voice agent’s
working context without stopping capture. Its `voice_agents` tool can inspect complete transcripts of the
text agent and sibling workers in the same conversation; `voice_message` queues
user-requested tasks/corrections for them. Messages to idle agents stay queued
until their next turn. Voice exchanges are saved with the conversation's subagents.
Opening or switching tabs keeps recording and playback running. Closing the tab
where voice started stops voice. Normal tool approval and global tool settings
apply to voice too.

`/model -voice AGENT|PROVIDER::MODEL` selects conversational inference using
`taskAgents.voice`; it inherits the current agent's tools and policy. The separate
speech prompt is the named system prompt `voice`, listed by `/prompt list` and edited
with `/edit prompt voice`. Use `/prompt show voice` to display it. Existing custom
`voice.instructions` values migrate to `prompts.system.voice`. The task agent may
also have its own named system prompt. `voiceover` remains a separate prompt for
summarizing finished replies, editable with `/edit prompt voiceover`. The voice
defaults request brief plain speech, with no Markdown, URLs,
or large exact numbers. The playback boundary additionally strips technical
formatting, URLs and long numeric strings. Input transcripts remain verbatim.

`/set`, `/set voice`, and `/set voice.` list the same voice settings as `voice.KEY = VALUE`
lines. Tab after `/set voice.voice ` completes the selected speech provider's
voice IDs; Tab after `/set voice.language ` completes languages reported by the
recognizer and speech voices. A native language known to lack on-device recognition
is excluded from language completion; background discovery checks only the selected
language to avoid macOS logging missing assets for unrelated languages. Use
`/voice languages TAG` to check another language before selecting it. When both catalogs publish languages and
`voice.voice` is `default`, completion offers languages shared by input and speech.
Catalog discovery runs in the background. Tab also completes capture modes,
input/output backends and configured audio provider IDs.
`/set | grep voice` works too. Tab completion includes every voice key.
`/voice voices [FILTER]` lists the selected speech provider's voices, and
`/voice languages [FILTER]` lists recognition/speech languages when the providers
publish catalogs, marking unavailable on-device input separately from speech.
Apple's supported-language list does not guarantee on-device recognition: for
example, `ca-ES` can have installed Catalan speech voices while native input is
unavailable. macOS may log `No Assistant asset for language ca-ES` during that
availability check. A speaking voice does not install a recognition model.
Native macOS lists installed voices with their quality and marks
the current selection. The default prefers installed premium or enhanced voices
for the selected language, then falls back to the system's language default.
Use `/set voice.voice ID` with an ID from that list and `/set voice.language ca-ES`
to change the selection. `/set voice.speed 1.25` increases speech rate; `1` is normal
and the accepted range is `0.25` to `4`. Native speech clamps rates to its supported
range. Remote speech receives the speed parameter; program backends can use the
`{speed}` multiplier in their command arguments.

Any `/set voice.KEY VALUE` saves a change. Restart voice after changing its
audio settings with `/voice off` then `/voice on`; `/voice` alone toggles voice,
and `/voice on` keeps an already active session. `/voice status` shows active
settings and the last error, and indicates when saved settings differ. Explicit
`/voice realtime` and `/voice walkie-talkie` restart in that mode for the session;
`/set voice.mode MODE` sets the saved default. `/set voice.KEY` shows that setting's
value and help. Invalid values are rejected before saving.

Silence and empty recognition keep voice listening without submitting a turn.
Native recognition timeouts restart capture automatically; pause, discard, or
turn voice off to stop listening. The built-in voice prompt uses project and
conversation context to interpret likely transcription errors, such as “comic”
for “commit” or “rate me” for “README”, and asks when the intended action is unclear.

| Setting | Value and use |
| --- | --- |
| `input`, `output` | `system`, `command`, `openai`, or a registered voice backend |
| `mode` | `realtime` or `walkie-talkie` |
| `language` | Language tag such as `ca-ES`; underscores also work |
| `voice` | Speech voice ID from `/voice voices`, or `default` to follow `language`. An explicit ID overrides speech language selection. |
| `speed` | 0.25–4; 1 is normal |
| `silenceSeconds` | 0.2–10 seconds before sending in realtime mode |
| `speechThreshold` | 0.0001–1 microphone level that counts as speech |
| `maximumRecordingSeconds` | 1–300 seconds; recording limit in either mode |
| `provider` | Configured provider ID for `openai` audio; `null` clears it. Separate from `/model -voice`, which selects the conversation model. |
| `transcriptionModel` | Audio model for `input=openai` |
| `speechModel` | Audio model for `output=openai` |
| `captureCommand` | PCM recorder for `command`/`openai` input; ignored by native input. `null` restores the platform default. |
| `transcriptionCommand` | Required for `input=command`; WAV `{audio}` and normalized `{language}` in, transcript on stdout |
| `speechCommand` | Required for `output=command`; also overrides Linux system speech. Text on stdin or `{text}` in arguments. |
| `playbackCommand` | WAV `{audio}` playback for `output=openai`; `null` restores the platform default |

Program settings accept a JSON object with `executable` and optional `arguments`
(an array of strings); `null` clears the command. They execute directly,
without shell expansion. For example:

```
/set voice.input system
/set voice.output system
/set voice.language en-US
/set voice.silenceSeconds 1.2
/voice voices en
/voice languages en
/set voice.speed 1.25
/set voice.output command
/set voice.speechCommand {"executable":"say","arguments":["-v","Samantha","{text}"]}
```

On macOS, `system` input uses Apple's on-device Speech recognizer with live
partial transcripts, microphone energy detection and final recognition at the
end of the utterance. Install the recognition language in macOS and grant
Microphone access to your terminal. `system` output uses native speech
synthesis with `voice.language` and an optional voice identifier in `voice.voice`.
SwiftPM embeds the required privacy descriptions in the CLI; custom executable
packaging must preserve these. Native audio is registered by the `org.mai.voice`
plugin, using MaiCore's `voice-provider` extension point. Other Swift plugins can
register `ConfiguredVoiceProviderFactory` implementations for input and output.
The native C plugin ABI does not yet expose voice factories.

On Linux, use `command` input with a transcription program, or `openai` input.
The default recorder is `arecord` (ALSA); it must emit signed 16-bit little-endian
mono PCM at 16 kHz on stdout. `voice.captureCommand` can select another recorder
with that output format, such as `sox` or `parec`. The same program capture backend
is available on macOS, defaulting to `sox`. It detects silence from PCM, then sends
the utterance as a WAV to the transcriber. These file-based backends display input
levels during capture and return transcription after the utterance ends.

A transcription command receives `{audio}` (a temporary WAV path) and `{language}`
in arguments and must print only recognized text on stdout. For example, a
whisper.cpp CLI build supporting text on stdout can be configured as:

```json
{
  "voice": {
    "language": "en",
    "input": "command",
    "output": "command",
    "transcriptionCommand": {
      "executable": "whisper-cli",
      "arguments": ["-m", "/path/to/ggml-base.bin", "-f", "{audio}", "-l", "{language}", "-nt", "-np"]
    },
    "speechCommand": {"executable": "festival", "arguments": ["--tts"]}
  }
}
```

For Python Whisper or another CLI that writes transcript files, use a wrapper
that prints that file's text to stdout. Speech programs receive sentence text on
stdin unless an argument contains `{text}`; `{language}` and `{voice}` are also
available. Configure language-specific Festival voices in the program or a wrapper.
Programs must exit when finished; pause/off cancels owned processes. There is a
configurable recording limit (60 seconds by default) and no microphone recording
is retained on disk after transcription.

For an OpenAI-compatible audio service, set `voice.input` and/or `voice.output`
to `openai`, `voice.provider` to an existing configured provider ID, and
`voice.transcriptionModel`, `voice.speechModel`, and `voice.voice` as appropriate.
The service uses the provider's base URL, credentials, custom headers, and timeout;
airplane mode disables remote voice. Remote input uses the program recorder above.
Remote output requests WAV audio separately for each completed sentence and plays
it immediately, while the conversation model continues generating. Playback uses
`afplay` on macOS or `aplay` on Linux; override `voice.playbackCommand` with an
`{audio}` argument for another player. Speech is queued in order, and never waits
for the entire conversational response before beginning the first sentence.
