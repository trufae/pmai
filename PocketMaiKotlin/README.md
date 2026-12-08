# PocketMai Kotlin

Native Android UI in Kotlin and Jetpack Compose, backed by the same Swift
MaiCore libraries as pmai and iOS. This app has its own application ID
(`org.mai.pocketmai.kotlin`) and can coexist with the deprecated pure Swift
Android preview.

This is the Android app distributed on the [website](https://trufae.github.io/pmai/)
and in [GitHub releases](https://github.com/trufae/pmai/releases) as
`PocketMai-Android.apk`, for arm64 devices. The website tracks the
latest successful main-branch release build; GitHub releases build from the tag.
CI builds use a generated debug signing key, so updating between builds may
require reinstalling until release signing is configured. The older pure Swift
app is excluded from both downloads.

The iOS app is the feature/navigation reference. Android uses Material 3,
wallpaper-derived colors, system/light/dark themes, edge-to-edge layout,
adaptive bottom navigation/navigation rail, a chat list/detail layout on large
windows, multiline input above the keyboard, selection/copy, and the system
share sheet. See Android's [Material 3](https://developer.android.com/develop/ui/compose/designsystems/material3)
and [adaptive navigation](https://developer.android.com/develop/adaptive-apps/guides/build-adaptive-navigation) guidance.

## Build

Install the **swift.org Swift 6.4.0 toolchain** and matching Android Swift SDK,
Android SDK platform 36 and build tools 36.0.0, NDK 30, and JDK 17 or 21.
Run the Swift SDK's `setup-android-sdk.sh` against NDK 30 once. Xcode's bundled
compiler is not a substitute for the matching swift.org toolchain.

```sh
cd PocketMaiKotlin
make                  # debug APK
make debug
make release          # optimized Swift, non-debuggable Android app
make install          # build and install debug on the selected adb device
```

Named outputs use the PocketMai release version reported by `../version.sh`.

* `PocketMaiKotlin-<version>-debug.apk`
* `PocketMaiKotlin-<version>.apk` (release)

The APK also uses the shared PocketMai build number. Running the repository's
version bump advances the Android version code alongside the Apple build.

Gradle also leaves the APKs under `app/build/outputs/apk/{debug,release}/`.
`make -C PocketMaiKotlin release` works from the repository root, as do
`make android-kotlin` and `make android-kotlin-release`.

Both variants are installable. By default, release uses the local Android
debug signing key, matching SonDeNit's convenient local release workflow.
For distribution, set all four existing pmai Android signing variables:

```sh
export PMAI_ANDROID_KEYSTORE=/absolute/path/pocketmai.jks
export PMAI_ANDROID_KEY_ALIAS=pocketmai
# Supply these through your shell/session's secret handling:
export PMAI_ANDROID_STORE_PASSWORD
export PMAI_ANDROID_KEY_PASSWORD
make release
```

Keep the same signing key for subsequent updates. A custom-signed build
cannot replace a debug-signed installation without uninstalling first.
Before changing signing keys, use **Settings → Conversation files → Save
conversation backup** if the installed app can export one. Older builds offer
per-conversation Markdown sharing, which keeps a readable copy of each chat.

The website's main-branch build and tagged GitHub releases can use the same
signing identity. Set the repository secrets `PMAI_ANDROID_KEYSTORE_BASE64`,
`PMAI_ANDROID_KEY_ALIAS`, `PMAI_ANDROID_STORE_PASSWORD` and
`PMAI_ANDROID_KEY_PASSWORD`. Set the repository variable
`PMAI_ANDROID_CERT_SHA256` to the signing certificate's SHA-256 fingerprint.
The workflow checks the APK against that fingerprint before publishing its
artifact. Pull request builds continue to use debug signing.

The scripts discover standard SDK/JDK/toolchain locations and ignored
`.deps/` installations. `SWIFT`, `JAVA_HOME`, `ANDROID_HOME`,
`ANDROID_NDK_HOME`, `SWIFT_SDKS_PATH`, and `SWIFT_ANDROID_SDK_ROOT` can override
discovery. `ANDROID_ABIS='arm64-v8a x86_64' make` packages both supported ABIs;
the default is arm64. Android Studio's debug/release builds invoke the same
native build automatically. Each variant has separate staged native libraries.

## App flows

* **Chats:** searchable saved local chats, date groups, conversation folders,
  move/rename/delete folder controls, long-press copy/edit/delete/share actions,
  retry or restart from a user message, streaming replies,
  cancellation with saved partial replies, Markdown, model selection and
  multiple saved providers, named system prompts, photo attachments and document import.
  Use **Enter model ID** in **Providers & models** to choose a model directly from
  the current provider, even while model discovery is running.
  Long-press a chat or tap its actions button to delete it from this device or
  from a paired pmai or OpenCode host that supports session deletion.
  Code blocks have a copy button, wide tables scroll horizontally, and chat search
  includes code and table cells.
  When you scroll back in a chat, Android remembers your place as you switch
  chats or open settings. Use **Jump to latest** to follow the reply again.
  Use **Add to message → Saved prompts** to create or reuse message templates in
  local and paired chat drafts. Templates can ask for details each time you use them.
  In a pmai chat, the picker also lists the paired host’s saved message templates.
  PDF text is extracted on Android. Pages without selectable text are sent as
  images when the chat accepts images, or read with on-device text recognition
  for a text-only host. Use **Add to message → Text from photos** in a text-only
  host chat to attach the text recognized in a photo or screenshot.
  Activity recreation retains Swift state and active work;
  the composer draft is saved by the Android ViewModel.
* **Voice:** tap the microphone to dictate at the cursor or replace selected
  draft text. Edit or review the text before sending. In **Chat actions → Dictation options**, choose
  on-device recognition or the Android speech service, which may send audio
  online. **Speech language** follows the device by default and can be changed
  here or in **Settings → General**. It applies to dictation and reply playback
  and sets the starting language for on-device audio transcription. On Android
  13 and later, PocketMai can request a missing offline dictation model. Long-press an
  assistant reply and choose **Read aloud** to play it
  with an installed offline voice. The playback bar lets you pause, resume, or stop.
  With an empty composer, tap the waveform
  button to enter **Voice mode**. Speak, review the draft, and send when ready.
  PocketMai reads completed replies in that chat aloud. **Done** returns to the
  regular composer, and leaving the app ends voice mode.
* **Chat notifications:** in **Settings → General**, turn on **Reply notifications**
  or **Tool approval notifications**. PocketMai can alert you while its process
  is running in the background. Tap an alert to open the corresponding chat.
* **Conversation files:** open **Chat actions → Export conversation** to share
  or save a local or paired chat as Markdown, Word (`.docx`), or EPUB. Choose **PocketMai
  file** in a saved local chat to continue it on another device with its
  attachments. **Settings → Conversation files** can save a backup of all
  local chats or import a file using Android Files. Import skips conversations
  already on the device and keeps the device’s provider settings and credentials.
* **Shared files:** open Markdown from Android Files, or share it to PocketMai
  and choose **Open Markdown**. Share photos, screenshots or PDFs and choose
  **Extract text** to read Latin-script text offline. PDF pages that already have
  selectable text use that text. For a shared audio file, choose **Transcribe audio**.
  **On device** uses an Android speech model on supported Android 12+ devices. The
  chosen language may need a one-time download. **Use provider** asks you to
  confirm an OpenAI-compatible transcription endpoint before sending audio. You can copy
  extracted text or add it to a local or paired chat draft with any other shared
  attachments. When a share includes other files, **Skip audio** keeps them without
  sending the recordings to a provider.
* **Hosts:** tap the **Chats** title to switch between this device and paired hosts.
  From the same picker you can pair, pin, rename or remove a host. **New chat**
  offers a conversation on the selected host or an incognito chat on this device.
  Open **Workspace → Subagents** from a chat on a supported pmai or OpenCode
  host to see its agents' status and transcripts.
  Use `/remote serve --protocol forwiroh` in pmai, scan its QR or paste its connection link,
  and approve pairing/chat access on the host. Connection links can also open
  the app directly. Forwiroh's stable identity seed is encrypted with Android
  Keystore; certificate verification uses the Android application context.
  The camera scanner uses CameraX and bundled ML Kit QR decoding; it requests
  camera permission only when opened and needs no model download. Scanning fills
  the pairing sheet for review before connecting.
* **Agents:** save a provider, model, system prompt, tools, skills and MCP servers
  under **Settings → Agents**, then choose the agent under **New chat** on this
  device. Use **Find models** to search the agent's provider or enter a model ID
  directly. Existing conversations keep the agent settings they started with.
  When browsing a paired pmai or OpenCode host, **New chat** shows the agents
  advertised by that host and applies the selection before enabling Send.
* **Tools:** enable the local agent runtime, expand tool groups and choose individual tools.
  Group switches preserve individual tool selections.
  Every local tool call asks for approval. File tools are confined to the app's
  private workspace. Tool calls/results are retained in the saved transcript.
  Desktop shell and pmai command tools are excluded.
* **MCP:** add, edit, enable or remove Streamable HTTP MCP endpoints, with an
  optional bearer token. Enabled servers are discovered when an agent turn starts;
  their tools share the native approval path. Android does not bundle desktop
  stdio MCP processes.
* **Skills:** create/edit/remove portable `SKILL.md` workflows and enable them
  individually as tools. This uses MaiCore's existing skill catalog and manager.
* **Remote settings:** models, tools and other options advertised by the host,
  using ACP's configuration protocol. Remote tool permission requests are shown
  on Android and answered on the same connection.
* **Apps:** tap **Create** to open a local chat with WebXDC tools and a Hello
  World draft. Review and send it, then approve tool calls to save the app in
  **Apps**. You can also import `.xdc` files using Android Files, or browse the selected
  remote workspace and download an archive through MaiACP. You can also send a
  WebXDC file to PocketMai from Android's share sheet. Tap an app to review
  its permissions or choose a saved revision before running it. **Share .xdc**
  exports the active revision's files. Apps run in WebView
  with distinct HTTPS origins and storage, persisted/replayed status updates,
  explicit chat-composer handoff and per-app inference/internet permissions.
  Reimporting a removed app starts with fresh permissions and WebView storage.
  The public PocketMai JavaScript API is generated from MaiCore's shared implementation.
  Inference uses the Swift provider without exposing API keys to JavaScript.

The Android client still lacks full-duplex live voice, on-device chat models,
stdio MCP, WebXDC speech/realtime channels and WebXDC chat-scope tool loops.
WebXDC inference is isolated from
chat history. WebXDC file import returns an empty list; status updates are local
to this device. Imported archives have file-count/size limits and cannot escape
their app directory. Camera, microphone and location access are disabled.

Provider credentials, MCP settings, host credentials, skills and chat files
remain in private app storage; Android backup is disabled. Provider/MCP secrets
are private files, while the Forwiroh identity additionally uses Keystore.

## Library boundary

```text
Kotlin Compose → ViewModel/StateFlow → generated Java/JNI API
    → MaiMobile facade → MaiChat / AgentRuntime / MaiMCP / MaiACP / providers
```

`Sources/MaiKotlinBridge` exports the Swift bridge functions. `swift-java`'s
`JExtractSwiftPlugin` generates Java methods, callback interfaces and JNI
entry points. No native signatures are manually duplicated in Kotlin/Java.
`MaiCore/Sources/MaiMobile` owns the shared application facade; JSON carries data snapshots
and commands, never UI descriptions. Kotlin owns Android lifecycle and UI.

Bindings and libraries are regenerated during Gradle's variant preparation.
The `bridge` Android library packages the native code and generated Java API;
its runtime JAR comes from Swift Java's own callback build. Do not edit anything
under `.build/` or `bridge/build/generated/`. The generator and transitive
dependencies are pinned in `Package.swift` and `Package.resolved`.

## Checks and CI

```sh
make test
```

The focused Swift tests (`python3 test/run-tests.py mobile`) use deterministic
providers to check settings, multiple providers, folders, attachment-preserving
message edits, streaming cancellation, tool groups and approved tool execution.
JVM tests cover WebXDC extraction and malicious/oversized archives.
No live model, credentials or emulator is needed for these suites.

The Android GitHub Actions workflow builds both Android clients as arm64
release APKs and uploads the Android arm64 CLI. It does not run the test suites
above or upload debug APKs. The Kotlin release APK uses the runner's debug key;
configure your own signing variables for an APK intended for distribution.

## Remote workspaces

Pair a pmai/Forwiroh connection or an OpenCode pairing link in Hosts. Select a
project, then open **Workspace** from the folder icon in the chat list. The
folder icon in a conversation opens that chat's project, even when the list
shows a different project. **Files** supports browsing, downloads, sharing, and text previews.
When the host allows writes, Files also supports editing, uploads, and new folders.
**Changes** shows unstaged Git diffs. On pmai hosts that expose Git, **Git**
shows the current branch, branches and worktrees, and searchable commit history
with per-file diffs. **To-dos** shows open and completed tasks on hosts that
share their list. When the host allows edits, add tasks, tap a checkbox to complete
or reopen a task, or delete it from its menu. The workspace toolbar opens the
terminal for the selected project.

On pmai hosts that save reply failures, reconnecting to a chat restores the
provider's error and any safe retry action advertised by the host.
For an OpenCode prompt acknowledged before a disconnect, PocketMai can recognize
the finished reply when the same chat reconnects. Voice mode and enabled reply
notifications can use that result.

In **Git → Worktrees**, tap a checkout to resume a saved chat or start a new
one there. From a saved chat, **Fork current chat here** carries its history
into a separate chat in the selected checkout. Each chat keeps its own draft
and working directory.

Use **New worktree** to choose a base branch or commit and open a fresh chat
or a fork in the new checkout.

Workspace browsing uses independent host connections through `MaiMobile`.
To-dos opened from a chat use that chat's tool settings.


### Terminal sessions

The terminal button is available in local and remote chats. The + button opens
another independent session; tabs can belong to different hosts and projects.
Returning to chat keeps sessions running. Use **Close this session** to end a
shell. Remote pmai/Forwiroh hosts with PTY support provide live input/output,
resizing, job control and interactive programs. Each tab uses a separate
resumable connection and restores recent output after an app restart. OpenCode
and older hosts use command mode; commands run independently in the selected
project directory, with searchable command history. Stopping a command in this
mode only stops waiting for its result; it may continue on the host.

Local sessions prefer Termux when installed. Before first use:

- Install Python in Termux with `pkg install python`.
- Set `allow-external-apps=true` in `~/.termux/termux.properties`.
- Grant PocketMai the **Run commands in Termux environment** permission (the
  terminal offers **Allow Termux**). Termux must have been opened and initialized.

A small Python PTY relay runs through Termux's documented `RUN_COMMAND` API. It
connects to an authenticated, per-session loopback socket; the shell runs with
Termux's user, home, packages and configured shell. PocketMai does not install
packages or modify Termux settings automatically. If Termux is installed but
needs setup, the terminal shows the error instead of silently using a different
environment. Without Termux, a persistent `/system/bin/sh` runs in PocketMai's
workspace with the app's Android permissions (not adb shell or root privileges).
Local shell processes end when Android kills their owning app.

The terminal uses [ConnectBot termlib](https://github.com/connectbot/termlib)
(Apache 2.0, libvterm MIT) for ANSI/VT emulation and scrollback. Pinch to resize
the font; the setting is saved. The row above the keyboard provides one-shot
Ctrl/Alt, Enter, Esc, Tab, arrows and Page Up/Down. Swipes send arrow keys while
an application enables an alternate screen, application cursor keys or mouse
tracking, so full-screen tools such as radare2 receive navigation input. Drag
up/left to move down/right through content, and down/right to move up/left.
The terminal menu can force arrow keys or scrollback instead of automatic
detection. In live shells, command history and
line editing come from the shell itself. In command mode, Up/Down recall history
and the history button offers search, edit and run.

Run the host-side Termux relay check with
`python3 PocketMaiKotlin/scripts/test-terminal.py` from the repository root.
