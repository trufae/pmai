[Documentation](README.md) · [Project home](../README.md)

# Bring your workstation to your phone

In the pmai REPL's buffer mode, type `/remote` to open **Remote connections**.
Use the arrow keys or type `/` to filter, Enter to select, and Esc to go back.
You can start or stop sharing, show the QR code, review pairing requests,
revoke clients, and connect to saved hosts. The start menu shares all indexed
projects for ACP. Use `/remote serve --path` to limit sharing. In classic mode
or with piped input, `/remote` prints the same summary as `/remote list`.

Forwiroh is pmai's built-in Iroh transport. In the host's pmai REPL, share a
project with:

```text
/remote serve --path /path/to/project
```

In PocketMai, open **Hosts → +**, choose **pmai**, tap **Scan Host QR**, name the
host, and tap **Add**. Manual import and connection fields are under **Advanced**.
Compare the eight emoji on the connecting device and the host before approving
the Forwiroh request. Use `/remote pending` to see them again on the host.
If any emoji differ or appear in a different order, use `/remote reject`.
If they match, use `/remote accept` for the device and then approve the separate
ACP chat request. The emoji identify the pair of public device IDs and stay the
same when the same devices pair again. Each device keeps its own private key.
The serving REPL stays usable; `/remote stop` or exiting it ends the server.

Forwiroh is the default and needs no external tunnel command. For direct LAN
access, use `/remote serve --protocol local --path /path/to/project`. To use
OpenTunnel, install its CLI on the host and run
`/remote serve --protocol opentunnel --path /path/to/project`.
Scan the connection QR in PocketMai, paste its URI in Android's **Hosts** tab,
or run `/remote pair '<URI>'` on another CLI. Saved hosts reconnect
without scanning again; `/remote qr` creates a fresh five-minute invitation for
another device. Forwiroh grants access only to pmai's loopback ACP endpoint.

Pair each workstation once. In the CLI, open `/remote connect` in buffer mode
to pick a saved host, or use `/remote list` and `/remote connect NAME`.
If two Forwiroh hosts advertise the same name, the CLI and Mac app save them
as separate entries such as `Studio` and `Studio-2`. Pairing the same device
again keeps its saved name unless you supply a new one.

## Remote files and commands

CLI users can use `/remote ls HOST`, `/remote get HOST REMOTE [LOCAL]`,
`/remote put HOST LOCAL [REMOTE]`, and `/remote run HOST COMMAND` for files and
commands on paired pmai or OpenCode hosts. `/remote shell HOST` sends typed
commands directly to that host until `exit`. See `/help remote` for pairing and
path examples.

## Workspace drawer on iOS

Swipe horizontally from the right side of the chat to open the workspace
drawer. Swipe right across the drawer to return to chat. The picker at the top
switches between views. Swipe right from the left edge of chat to open
conversation history.

- **Files** starts in the chat's working folder. Tap a file to preview it,
  then choose **Edit** for writable text files. Touch and hold a file or
  folder to copy its path or insert it into chat. Local folders and updated,
  write-enabled pmai hosts also support **Move To**, **Cut** and **Paste**,
  and **Remove**. Removing a folder includes its contents after confirmation.
  OpenCode file browsing is read-only in the drawer.
- **Changes** shows the remote repository's `git diff` with full source
  context. Tap a filename or line to see its source, or touch and hold a line
  to copy its code or insert a file and line reference into chat. Touch and hold
  a filename for Preview, Cut, Move To or Remove when supported by the host.
- **Unstaged** shows review text from the current chat next to its pull
  request or issue. Use **Draft Review** to prepare a new review prompt in
  the composer, or ask for a review in chat with the item's link.
  On a remote checkout, it also reads the repository’s saved review drafts from
  an installed gsadv that supports the [review-drafts command](https://github.com/trufae/gsadv).
- **Subagents** shows the child agents attached to the chat. Tap one to read
  its transcript. **Terminal** opens in the same working folder.

On local chats, **Files** shows the associated folder and
**Attachments** shows the files and images shared in that conversation.

## Workspace on Android

Open the folder icon from a remote chat or its chat list. **Files** opens the
project browser, **Changes** previews unstaged Git diffs, and **To-dos** shows
open and completed tasks from pmai hosts that share a project list. Use the
refresh button to reload changes or tasks. Open the terminal from the workspace
toolbar to work in the same project.

## Persistent iOS terminals

PocketMai's iOS terminal uses SwiftTerm with a persistent Unix PTY on updated
pmai hosts, including Forwiroh connections. It supports interactive programs
such as Vim, pinch font sizing, a keyboard control bar, and separate terminal
sessions selected through the `…` menu. Closing the workspace drawer detaches
the terminal. Close Terminal ends that shell. Sessions reconnect after an app restart or network loss while
the host's pmai server stays running.
Use `/set limits.terminalTimeout 3m20s` (or `1h20m`, or plain seconds) on the host
to expire terminals with no input or output; `0` (the default) keeps them until explicitly closed.
Older pmai hosts and OpenCode use command mode instead: each
command starts in the selected workspace. SwiftTerm is an iOS app dependency;
it is not linked into the CLI or Android clients. Open a terminal from a host's
long-press menu or a remote workspace. Add Host offers PocketMai, WebSocketACP,
and OpenCode; WebSocketACP includes a local gateway command and QR setup hint.

## Let an agent use a remote host

To let a local conversation work on a remote host, edit that host and enable
**Allow Remote Tool**, then enable the native **Remote Hosts** tool in the
conversation. On the CLI, use `/remote tools HOST on` and enable the `remote`
tool group with `/tools`. The `remote_hosts`, `remote_files`, `remote_run`, and
`remote_terminal` tools access only hosts you have explicitly enabled. Turning
host access off prevents subsequent calls and closes its agent terminals;
ordinary tool approvals and the remote host's permissions still apply.

## Transport dependency

Forwiroh [0.4.0](https://github.com/trufae/forwiroh/releases/tag/0.4.0) is supplied as a prebuilt SwiftPM dependency under `Vendor/Forwiroh`:
no Rust build or wrapper generation is needed. Its release binaries support
macOS, iOS, Linux, Android and Windows (x64/ARM64). Linux glibc binaries require Ubuntu 24.04/glibc
2.39 or newer; pmai's own Linux releases use the fully static musl variants. The source package requires
Swift 6.2 or newer (Android and Windows use the project's matching Swift 6.4 SDK). See
[remote pmai hosts](../MaiCore/README.md#remote-pmai-hosts) for setup and connection
options, and [file browsing over ACP](acp.md#file-browsing-from-pocketmai).

See [Workspaces, branches, and forks](workspaces.md) to choose a checkout,
start or fork a chat there, or pair your device directly to a project box.
