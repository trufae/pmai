# ForgeMai for iPhone and iPad

ForgeMai is the repository-first client for a remote pmai workstation.
It uses iOS 18 or later. Open `PocketMai.xcodeproj`, select **ForgeMai**
and run it. For an unsigned simulator build use `make build SCHEME=ForgeMai`.
Device builds need a signing team and a provisioning profile for
`io.github.trufae.forgemai` with the `group.io.github.trufae.mai` App Group.

## Release ForgeMai

**Settings → App → Versions** shows the installed ForgeMai version and
build number alongside the bundled MaiCore and Forwiroh versions.

ForgeMai uses its own version and build number in `sys/ForgeMai.xcconfig`.
Read it with `./version.sh --forgemai`. To set a specific version and
increment only its build number, use `./version.sh --forgemai X.Y.Z`.
The default `./version.sh` and `./version.sh --pocketmai` operate on PocketMai
and its companion targets.

### TestFlight and App Store

To prepare a build for a separate upload, follow the
[local release commit steps](releases.md#commit-a-forgemai-version).

Run `bash sys/release-forgemai.sh testflight` from a clean checkout with
Xcode signing configured. This uploads the configured version and build to
App Store Connect for TestFlight or App Store review. It skips GitHub CI,
commits, tags and pushes. If Apple already received this build, increment
the build number before another upload. You can pass the same version to
`./version.sh --forgemai X.Y.Z` and commit the updated configuration.

### Tagged releases

Start on clean main synced
with origin, with `gh` authenticated and Xcode set up for signing and App
Store Connect. Preview either command by adding `--dry-run` before the mode.

| Command | Change from A.B.C |
| --- | --- |
| `bash sys/release-forgemai.sh small` | Increment C |
| `bash sys/release-forgemai.sh big` | Increment B and reset C to zero |

Both commands check main CI and Android, build the ForgeMai simulator app,
increment the build number, commit the version and verify a local iOS archive.
They push main and the `forgemai-X.Y.Z` tag together and upload to App Store
Connect. These tags skip the numeric GitHub release workflow. Submit for
App Review separately.

If archiving fails before tagging, the version commit stays local. Resolve
the signing or build issue before tagging and pushing that commit. If the
upload fails after pushing, check whether App Store Connect received the build.
If missing, run `bash sys/release-forgemai.sh resume` from the clean pushed
tag to rebuild and upload without another bump.

## Switch between views

Double-tap a bottom tab to scroll the current panel to the top without changing its subtab.
Swipe left or right within **Repository** to switch queues and within **Code**
to move between Commits, Files and Changes. On wide diffs, swipe the
segmented control to switch pages. Swiping the lines scrolls horizontally.
Start away from the screen edge to preserve the Back gesture. Pull down to
refresh the inbox or discussion. Tap the project title on a main tab to
switch among pinned, active and recent projects. The same menu lets you
pin the current project or open **All projects** to search your saved list.

In **Chats → Conversations**, use the top-right magnifier to search titles.
Cancel search to return to the floating composer without losing your draft.
Use the sliders to choose the model and effort before sending.

On other lists, tap the floating magnifier at the bottom right to search
or find text in a job log. Tap the outer **×** to clear the query and
collapse the field. In Files, Git status and hidden-file settings stay
active when search closes. A tinted magnifier indicates an active filter.
In paginated lists, scroll to the bottom to fetch the next page or tap
**Load more**.

In **Code → Commits**, tags from the checkout appear below the commit subject.
Search loaded commits by subject, author, hash, tag or private emoji.
In **Changes** or an open commit, search for a file path
to see the whole file diff or enter text to see matching lines. Opening a
result uses the original line number. Choose **… → Review with pmai** to review the full diff.

## Project details

Tap the project title or touch and hold a saved project in **Settings → Projects**,
then choose **Project details**. The page shows the repository
link, stars, forks and Markdown README when available. Expand **Repository details**
for the default branch, language, license and topics. Expand a machine name
to see the checkout path. Tap **Edit** beside
the description to update the repository using the selected account. For a
folder without a linked repository, the description stays on this device
and the README comes from the remote folder.

For private GitHub repositories, a fine-grained token needs
[Contents read access](https://docs.github.com/en/rest/repos/contents#get-a-repository-readme)
for the README. Updating a repository description requires
[Administration write access](https://docs.github.com/en/rest/repos/repos#update-a-repository).
Grant that permission only if you intend to manage the repository.

## Projects and connections

On first launch, choose **Pair a pmai machine** for files and chats,
**Connect GitHub** to browse your account, or **Open a repository** if
you know its name. You can read public repositories without a token.

Later, open **Settings → Connections** to browse machines and accounts.
Tap **+** to add another connection. In **Settings → Projects**, tap
**Add project** to see folders from all paired pmai machines. Search by
name, machine or checkout path. A checkmark identifies a saved folder.
Tap a folder to open it, or pull down to refresh the list. Tap **Manual**
at the top right to enter a repository by name. To browse GitHub repositories,
open **Settings → Connections** and tap the GitHub account.
In **Settings → Projects**, touch and hold a saved project and choose **Pin**
to keep it at the top. The same menu lets you unpin, edit or remove it.
Opening a project saves it locally. Browsing a connection does not import
its whole list.

- **Pair pmai machine** connects a workstation once. Run `/remote serve --path .`
  there, scan the QR code or paste the connection link, then tap **Pair**
  and approve with `/remote accept`. Tap a machine to browse its pmai projects
  and shared folder. A folder opens directly in **Code** without a forge account.
- **Add GitHub account** saves a token under a label you choose. Tap the
  account to browse its repositories and open one in **Repository**.
- **Add repository manually** accepts GitHub, GitLab or Gitea. Enter the HTTPS
  server origin and a repository like `owner/repo`. GitLab subgroups work too.
  Leave the token blank for public reads.

Opening a pmai checkout in **Code** checks its Git origin. A GitHub.com
origin adds **Repository** with pull requests, issues and advisories. ForgeMai
uses a saved account already linked to that repository, or your only
GitHub account. If several accounts could apply, choose one in
**Edit project → Authentication**.
Use **Edit project → Unlink repository** to stop automatic linking. Explicit links
take precedence over origin detection.

From **Code** or **Chats**, tap **Link a machine** to choose a checkout
on a paired machine or pair a new one. To change the link or add a repository
to a folder, touch and hold the project in **Settings → Projects** and choose
**Edit project**. Check that the checkout matches.
Swipe a connection to update credentials or remove it. Removing a saved
project removes its local tasks and project-specific credentials. Shared
credentials remain available to other projects.

### GitHub CLI on a paired machine

For a GitHub.com project linked to a pmai checkout, enable **Use GitHub CLI
on this machine** in **Edit project**. The choice applies to this project.
Sign in with `gh auth login` on the host as the user running pmai.
The host needs a POSIX shell, `gh` on its PATH and `run_shell` enabled.
ForgeMai runs `gh api` over ACP, including Forwiroh connections. Reads and
writes use the host’s active GitHub account. If it disconnects, ForgeMai
does not switch to a phone token. Switch back in **Edit project**.

When GitHub denies a phone token access with HTTP 403, linked GitHub.com
projects retry once through the paired host’s `gh` account for these actions.

- List, create, assign or remove labels.
- List, create, edit, close, reopen, assign or clear milestones.
- Close or reopen issues.
- Merge a pull request after checking its head and target again.

The token stays on the phone. Rate limits, timeouts and server errors do
not trigger a retry. Comments, reviews, reactions and milestone deletion
keep using the selected account.

Large responses use ACP file reads from a private, Git-ignored temporary
directory in the checkout, which needs to be writable. A lost connection
can leave a `.forgemai-<UUID>` directory behind. Browsing an entire GitHub
account from Connections still uses a token.

### GitHub personal access token

Choose **Access** before tapping **Create token on GitHub**. Select the
repository owner and only the repositories you need, check the permissions,
then generate and paste the token. No app registration is needed.

- **Read only** requests read access to Issues, Pull requests, Contents,
  Actions and Repository security advisories.
- [**Contributor**](https://github.com/settings/personal-access-tokens/new?name=ForgeMai&issues=write&pull_requests=write&contents=write&actions=write&repository_advisories=write)
  is the default. Write access to those five permissions covers issue and
  PR management, merges, release notes, CI retries and advisory drafts.
- **All features** adds Administration write access for editing the project
  description. This also permits other repository settings changes.

For a saved token, tap **Manage existing tokens** to change its repository
selection and permissions on GitHub. Changing the preset only affects new
tokens. GitHub still enforces account roles and organization policies.

### PocketMai providers

In PocketMai open **Settings → Providers → Share providers with ForgeMai**.
Select enabled OpenAI-compatible endpoints with API-key authentication and
a default model. Save again after changing credentials. The copy includes
API keys and custom headers in the device-only App Group Keychain.
OAuth refresh tokens and host identities stay separate. Reopen ForgeMai to
refresh the list after sharing or stopping sharing.

Choose a shared provider in **Run with** for a text-only draft. This sends
the prompt and attached text to the provider. Remote tasks use the host's
models, files and tool permissions. Forge tokens stay on the phone. Remote
tools that require forge access need their own workstation configuration.

### AI in editors

Tap the sparkles beside the text to review it or suggest a rewrite. Choose a
destination and check what you are sending, especially for private reports.
The request includes the full field or file, its name and your instructions.
A remote pmai session may use tools and retain history. A shared provider
receives a text-only request. **Replace draft** applies the suggestion
locally. Review your edits before saving, posting or sending.

## GitHub CI, releases and sharing

Open **Repository → …** or **Project details** to choose
**CI runs** or **Releases**. Pick a workflow run to see its jobs and
expand **Artifacts** to download ZIP files. Tap a job for its raw log.
Search finds matching rows, with arrows for the previous and next hits.
Pinch to resize. Repeated failures, warnings and XX markers are highlighted.
Long lines are split into display chunks around 2 KiB. Searches stay within
a chunk. Tap **Retry job** on a failed job or touch and hold a completed
job to retry it. Confirm before rerunning the job and its dependents.
Use [Actions read access](https://docs.github.com/en/rest/actions/workflow-jobs)
for private runs and logs and [Actions write access](https://docs.github.com/en/rest/actions/workflow-runs#re-run-a-job-from-a-workflow-run)
for retries.

Open a release from **Alerts** or **Repository** to see its notes and downloads.
Share its link from the top right. GitHub assets open a Files picker. GitLab
and Gitea downloads use the links published with each release. Tap the pencil
to write Markdown or, on GitHub, append generated changes since an optional previous
tag. Preview the combined text before saving. Generating notes only updates
your draft. To save release notes, grant [Contents write access](https://docs.github.com/en/rest/releases/releases#update-a-release).

Long press a PR, issue, commit or tracked file to share its link. PR and
issue details also have Share in the menu. Use the share icon on commits
and **… → Share** in the file viewer. File links point to the checkout
commit. Local edits are excluded and unpushed commits must reach GitHub
before links work.

## Pins, colors and private emoji

Touch and hold a PR, issue or commit. Choose **Pin** to keep it at the
top of its list, **Color** to tint its row or **Private emoji** to give
it a reaction. Each picker keeps your six most recent choices in the top
row as you scroll. Spare slots show defaults until you’ve used six different
colors or emoji. Tap the selected choice again or use **Clear** to remove
it without affecting the other marks.
Use **Unpin** to remove a pin. Search for the emoji to find marked items.
ForgeMai stores these choices locally and never posts them to the forge.

To move marks between devices, open **Project details → Private marks → Export**
and save the JSON file in Files, for example in iCloud Drive. Open the same
repository on the other device, choose **Import** and confirm the merge.
The file contains the repository address, item IDs and marks. Imported
colors and emoji take precedence on conflicts. Pins from both devices stay.
This is a manual transfer. Clearing a mark on one device leaves the other
device unchanged.

Repository pins follow the current state and search filters. **Code → Commits**
includes pinned commits available in the checkout, even from other branches.
PR timelines keep their chronological order and show the same marks.

Green and red numbers show lines added and removed. History uses the first
parent for merge commits. The counts appear as they load and stay hidden
when the host or forge cannot provide them.

## Notifications, labels and milestones

**Alerts** shows activity across saved projects. Swipe or tap to filter
by **Chats**, **Issues**, **PRs** or **Releases**. Chats shows completed
and stopped ForgeMai tasks. Releases tracks the latest 30 releases from
each repository, excluding drafts. The first check marks them as read.
Each category badge counts unread alerts matching the current project and search.
Opening a chat, issue, PR or release anywhere in ForgeMai marks its alerts as read.
Tap the title to filter by project
or choose **… → Show unread alerts only**. Tap the floating magnifier
to search. **… → Mark all matching alerts as read** asks for confirmation
and respects the project, category and search filters. Touch and hold a row for **Mark as unread**,
**Mark as read**, **Color** or **Private emoji**. Alert marks are independent
of ticket marks and stay on this device.

Hold the **Alerts** tab or a notification and choose **Clear all notifications**.
Confirm to clear the current alerts across all projects, including hidden and
read alerts. This does not delete conversations or change the forge. New
activity, including another turn in a cleared chat, still appears.

Visiting the tab or pulling to refresh checks open issues and pull requests
in saved repositories. The first check establishes a baseline. Later checks
compare PR heads and comment counts and look for newly opened issues. GitHub
checks also include inline review comments. Each repository keeps its latest
100 entries. Activity that opens and closes between checks can be missed.
This is an in-app feed without background polling or push notifications.

Use the magnifier at the bottom right of **Repository** to filter loaded items
by title, number, author, milestone or label. Tap **×** to clear and collapse search.
Open an issue or pull request and tap **Labels**.
Tap a label to apply or remove it. To create one, enter its name in search,
choose **Create repository label**, then tap the new label to apply it.
The label list is cached for ten minutes. Pull down to refresh sooner.

Choose **Repository → … → Milestones** and tap a milestone to browse its
issues and pull requests, including closed and merged items. Tap a result
to open it. Use the pencil to edit the milestone or **+** in the list to
create one. Tap the diagonal arrows beside the description for more room,
Markdown preview and AI assistance.

Open milestones appear newest first by default. Switch to **Closed**
or **All**, sort by name or due date, or search across pages. Touch and
hold a milestone to close, reopen or permanently delete it. Deletion asks
for confirmation. Touch and hold a PR or issue and choose **Milestone** to assign,
change or remove it. You can also tap **Milestone** in the overview.

## Review a change

The Repository tabs show totals for **PR** and **Issues** when available.
Each queue keeps its own search and state filter as you swipe. A trailing
**+** indicates a partial count. In **Repository → PR**, tap **…** to choose **Open**,
**Closed** or **Merged**. Closed excludes merged pull requests. Green and
red counts show lines added and removed in the list and the PR title bar.
Activity indicators show linked pmai conversations running or waiting for
input. Local activity updates immediately. While Repository is visible, ForgeMai
checks the host once a minute for activity on linked sessions known to
this device. Open the **Review** tab to resume a PR conversation. Issue
conversations appear below the discussion. Touch and hold a pull request
to preview the description, edit its title or manage labels.

Open a pull request to see the Markdown description followed by commits,
comments, reviews and inline feedback in date order. Tap a short commit ID
to open it or hold it to share its link. The floating reply field stays
available as you scroll. Tap a Markdown `<summary>` to show or hide its
`<details>` block. Use `<details open>` to show it initially.
Swipe to move between **Overview**, **Diff** and **Review**. On a wide
diff, swipe the segmented control to leave horizontal scrolling to the code.
The Diff and Review tabs share one draft. Hold a numbered line to **Copy reference**
or **Insert into prompt**. References use the new path and line, or the old side
for deletions. The same actions work in commit diffs, even when filtered.

On a linked machine the send arrow starts a chat directly with the full diff.
Tap the sparkles to launch an agent with any text you typed, or insert a
prompt to edit first. **Review** lists linked chats, including new chats on
commits opened from this PR. Chat replies are not submitted as reviews.

The bubble count includes inline review comments when GitHub provides them.
In the PR list, the sparkles count shows linked AI conversations, including
completed ones. The date appears below the author beside the line counts.
On GitHub, a dot under the avatar shows CI for the latest commit. Green means
passed, red means failed, orange means pending or running, and grey means
no checks ran. The dot stays hidden when the status is unavailable.

Touch and hold a comment to reply. Replies to GitHub inline comments go to
the original thread. Other replies quote the message in the discussion.
Choose **React** on GitHub discussion or inline comments to add an emoji.
Choose the same emoji again to remove your reaction.

On an open GitHub PR, tap **Apply suggestion** under an inline comment in
**Overview**. Check the branch, file, lines and replacement, then tap
**Commit suggestion**. You need write access to the PR's source branch.
ForgeMai only offers suggestions on the current revision and refreshes the
PR after the commit.

Tap **Edit** beside a description or comment. Switch between **Write**
and **Preview** by tapping or swiping. Drag down in the text or tap the
keyboard icon to hide the keyboard. Pinch to change the text size.
Server permissions determine which edits you can save. Read-only entries
offer **Source**.

Tap the diagonal arrows beside a comment or review draft to expand it.
**Done** returns to the same draft. Use the send arrow or **Submit review**
to publish it. Long chat messages also show the expand button above the
left-hand control.

Choose **Diff** to see additions in green and removals in red. A stronger tint
marks the words and characters that changed within a line. Filter files, collapse
sections, adjust the font or tap a source line to save a comment. Long press the PR number,
commit title or pinned filename to jump between files or choose **Wrap** or
**Scroll** for long lines. Pull down to refresh changes.

### Ask about an issue, commit or pull request

Open the item and tap **… → Ask AI**. Type a question or choose an editable
built-in or saved prompt under **Prompt presets**. Tap **Start** to send it.
ForgeMai attaches the issue and loaded discussion, commit details and patch,
or PR description and diff. **PR URL only** sends the link and relies on the
agent having access. Resume a commit chat under **… → Conversations**.

Pick a default in **Settings → App → Chat prompts → Default for Ask AI**.
The initial setting is **Blank message**. Select a saved prompt to use your
own instructions. You can edit or clear them before sending.

On **Review**, you can also type a question in the bottom field. ForgeMai
uses your words directly. Choose **… → Draft review with AI** to start with
the code review prompt. On **Overview**, the sparkles beside a comment
help edit that comment.

For a linked GitHub.com project, **Checkout** controls where pmai runs.

- **Current checkout** keeps the existing files and branch.
- **New PR worktree** checks out the reviewed commit in a separate folder.
- **New PR branch** creates a local branch at the PR head and switches the
  existing checkout after confirmation. Commit or stash local changes first.
- **Rebase in new worktree** replays the PR commits on the latest remote
  master, main or PR base branch in a separate folder. A conflict stops
  the task and leaves the folder available for inspection.

These actions use Git access on the paired host and never push. The checkout
must have a matching GitHub origin and the host must support workspace Git
and `run_shell`. Use **… → Open terminal** in the chat to run tests there.

Inspect the result, then tap **Add to review** to append it to the local draft.
For a task started from **Overview → … → Ask AI**, **Use as comment** fills the comment field instead.
Neither action posts anything. Review drafts are local to the project, request and head commit.
Tap **Write a review** or **Continue review** to choose a decision and
write a summary. **Import from gsadv** appends the latest unposted review
for this PR on the paired host. Check the text and any line comments before
tapping **Submit review**. For GitLab, submit one discussion, one comment
or a standalone approval at a time. GitHub and Gitea support grouped reviews.

For open GitHub PRs, expand **Merge into …** in **Overview** and choose
**Squash** or **Rebase**. Squash combines the PR title and commit messages
on this device. Edit the text directly. The first line is the subject.
Rebase preserves the original messages. Use **… → Convert to draft** to
pause a PR or **Mark ready for review** to reopen it for review.

**Draft commit message** sends the current squash draft, PR summary, a diff
excerpt and available target-branch guidance from `AGENTS.md` and
`CONTRIBUTING.md` to the selected provider. You can edit or undo the
suggestion. Tap **Merge…** and check the method, repository and target
branch before confirming.

On a linked GitHub.com checkout, if the direct request returns HTTP 403
for access, ForgeMai retries once as the machine’s signed-in `gh` account.
It rechecks the PR head and target before merging. Rate limits and network
timeouts do not trigger this fallback. The selected account stays unchanged.
If the head or target changes, reload the PR before trying again.

## Manage issues and advisories

Tap **…** to switch between open and closed issues. You can
create, edit, comment, close and reopen them. Search filters the loaded pages.

On GitHub, choose **Repository → … → Advisories**. Tap **+** to create private drafts
with package, severity and version information and edit draft text. Use
GitHub for publication. GitLab **Private** manages confidential issues.
Gitea omits this queue. Private reports have no automatic model actions.

## Run agent presets

On a project linked to pmai, long press a PR or issue. Tap **Run Code review**
or **Run Follow-ups** for an immediate run, or **Run agents…** to select several.
The same picker is in the ticket’s actions menu and VoiceOver actions.
Open the chat dock to follow each conversation or answer approvals.

Use **Settings → App → Agent presets** to add, edit and reorder shortcuts.
The first three are shown directly. Each prompt can start from an existing
chat prompt. **Model, effort and tools** uses the paired machine's chat settings.
Press **Apply**, then **Save**. Prompts are shared on this device. Overrides
are specific to that machine; other machines use their normal chat defaults.

Each launch attaches the description, first discussion page and, for PRs,
the diff. Sessions are independent but use the same project checkout.
Use read-only prompts for parallel reviews. Presets don't switch branches
or post reviews themselves. Private advisories are excluded.

## Configure a chat

Focus a prompt in a linked project to see provider, model and effort controls
above the keyboard. Tap a value to change it, or filter a long list by name
or ID. Choices come from the host. A running turn locks these controls until
it finishes. Starting an agent preset uses that preset’s configuration.

By default, tap a tool in the conversation to inspect its input and output.
Tap **Reasoning** to read the full text when the host provides it.
Turn on **Compact tool calls and reasoning** in **Settings → App**, the
conversation’s **…** menu or by tapping the chat title, even during a run
or while offline. Quiet mode groups tool calls and reasoning under the
message that started each turn. Each **Activity** entry shows that turn’s
counts and latest reasoning lines. Only the current turn shows **Working…**.
Tap an entry to expand its individual tools and
reasoning, then **Show full log** for the whole conversation in a sheet.
This applies to all chats on this device. Approval requests stay visible.
Turn the option off to see the activity inline again.

Pull down a conversation sheet or tap its down arrow to minimize it.
The conversation stays below the tabs while you browse. Tap the bar to
resume, or tap the count to choose another minimized conversation. The
× removes a shortcut without stopping the agent. For a chat opened from
a list, choose **… → Minimize conversation**. Unsent messages, reply quotes
and unfinished answers stay with their chat during this app session.
Minimizing never submits an answer or approves a tool request.

In a linked PR conversation, tap **… → View PR diff** to read the current
patch, **Open terminal** for a shell in the chat’s working directory, or
**Browse project code** to inspect the checkout. Back returns to
the conversation. **Close conversation** dismisses the window without
stopping the agent or deleting the chat.

In **Chats → Conversations**, touch and hold a saved pmai session to rename,
pin, unpin, fork or delete it on the host. **Duplicate (fork)** copies history
to a new session without sending another prompt. Deletion affects other devices
and removes the associated local task. Active sessions must finish or stop first.
Colors and private emoji stay on this device and are not exported with repository
marks. You can also mark, rename and pin unsent chats locally.
Hold a message to quote it in a reply or attach a personal emoji. Chat
emoji are saved on this device. Tap the emoji to remove it.

In **Settings → App → Chat prompts**, save a name and instructions.
For example, name a prompt `tests` and enter “Suggest regression tests for
these edits.” Type `/te` in a new or existing chat, then tap `/tests` to
insert the text. Edit it before sending.

On hosts that support live input, send another message while a tool runs.
If another device controls the turn, you can draft a reply and send it
when that turn ends.

Choose **Settings → App → Global AI defaults** for new remote chats on
this device. **Project details → Project AI defaults** overrides that
choice for one project and all its worktrees. Choose **Use global defaults**
to clear the override, or **Use host defaults** to clear the global choice.
You can also save the current selection from **Chat settings → New chats**.
Only the provider, model and effort (or variant) are saved. Existing chats
keep their settings.

Tap **Provider, model and effort** before sending your first message,
starting a task or running a PR review. You can also tap the title to
open **Chat settings**, including for writing requests and follow-ups.
The title shows the provider and model when the host supports previews. Opening
settings starts or resumes a remote session without sending your draft.
The host can keep an empty conversation if you cancel, change providers
in the defaults editor or run in a new worktree. For a shared PocketMai
provider, tap the title to override the model ID for this draft only.

Choose the agent first. Switching agents keeps the conversation and loads
the selected agent’s instructions, model and tools. Choose a provider to
refresh its model list, then adjust effort or thinking budget if available.
Use **Tools** to search and toggle individual tools. Changes apply to the
next message in this chat.

The floating composer keeps the latest messages in view. When reading
earlier messages, tap the down arrow to jump to the end. Shell rows show
the command when the host supplies it. Expand a row for full inputs and output.
Choose **Copy result** from the chat menu or touch and hold a finished task.

On pmai hosts with agent profiles, **System prompt** shows the current
instructions. Hosts with chat-specific prompt editing let you save a
replacement without modifying the shared agent. Switching agents replaces
that override.

## Staying connected

Brief interruptions leave the last loaded content visible. An orange
crossed-out Wi-Fi icon appears in the toolbar after a sustained connection failure.
ForgeMai retries interrupted reads with increasing delays while the screen
is active. If the connection drops during a pmai reply, ForgeMai reconnects
to the same session and looks for the original prompt ID. It can pick up a
running reply or show the finished result without sending the prompt again.
If the host cannot confirm the turn, check the chat before sending it again.
The same applies to interrupted saves.

## Work on code

For linked projects, **Open terminal** is in the project title menu and
the **…** menus for the repository, PRs, issues, files and commit diffs.
CI, job logs, releases and Project details have a terminal button. **Done**
returns to the screen you left. The terminal uses the selected checkout
without switching branches to match a PR.

- Tap the branch icon in **Code → Files** or choose **… → Worktrees** in Commits or Changes. Opening this list
  refreshes it. Search by branch, path or commit prefix. A checkmark marks
  the current checkout. Missing and bare checkouts cannot be opened.
  The host limits this list to shared paths.

- **Chats → Conversations** starts and lists conversations for the exact
  folder selected in Code, including a selected worktree. Switch worktrees there to change the chat list. Search
  by title. Each row shows activity when the host reports it, and relative
  times refresh once a minute.
- Open the same chat on multiple devices paired to the same pmai workspace
  to follow replies and tool progress live. Keep the chat in the foreground.
  The device that sent the prompt handles approvals and stopping the turn.
  Other viewers can follow along without resending the prompt. After the
  turn ends, send a follow-up when the host releases the session. With
  older hosts, use **Reload remote session** to refresh saved messages.
  Update the pmai host and ForgeMai for live viewing.
- **Chats → Tasks** lists only the linked project's local pmai to-dos, not
  global items or conversation history. Use **+** to add an item and the
  circle to mark it done. Tap the title or long press and choose **Start chat**
  to discuss it. **Plan only** asks for a proposal without changes.
  **Implement in new worktree…** preselects a fresh worktree from HEAD.
  Review the prompt and checkout before sending. None of these actions
  automatically marks the item done.
- Use **Conversations** for prompts, drafts and replies. The Discuss and
  Plan only prompts also work on issues, PRs and commits. These prompts
  guide the agent; configure tools separately to restrict permissions.
  Selecting Implement on a supported GitHub PR suggests a new PR worktree.
- **Reload remote session** attaches with the same task ID and requests
  history without resubmitting the prompt. Recovery of active work depends
  on the gateway retaining the worker. A host restart can interrupt a turn.
- **Code** shows files, unstaged changes, commit diffs and an interactive
  terminal. Tap a current line in an unstaged diff to open its file. Edit
  UTF-8 files up to 512 KiB. If the file changed on the host, copy your
  edits and reopen it before reconciling changes.

### Recent reads

ForgeMai keeps recent screens in memory, scoped to the project, checkout
and account. It reuses file reads for 10 seconds, unstaged changes for
8 seconds and Repository pages and review data for 20 seconds. Pull down on a
listing to refresh it. File saves still check the remote file version.

Commit pages and diffs can be reused for 10 minutes by Git object ID.
History comes from the checkout, including local commits. For GitHub
projects, ForgeMai requests the patch directly from GitHub and also asks
the paired host if GitHub is slow or cannot find the commit. The first
successful response supplies the diff.

### Remote files

In **Code → Files**, use the filter next to search to show all uncommitted
changes or just one status. Orange marks unstaged edits, green marks staged
changes, purple marks untracked files and red marks conflicts. Blue folders
show status icons for changes inside. A partially
staged file shows both icons.
Touch and hold a changed row for an explanation. Pull down to refresh.
Git status requires an updated pmai host and a Git checkout.

Tap **…** in Files to open Terminal, create a file or folder, or upload from
the iOS Files picker. Touch and hold a file or folder to rename, move or
delete it. For files, choose **Save to Files** to download a copy. Enter a relative path such as
`docs/guide.md` to move and rename in one step. The destination folder
must already exist. Uploads and downloads support files up to 16 MiB.
Touch and hold a file and choose **Select files**. Tap more files in the
same folder, then use the bottom bar to save copies together or confirm
deletion. Each file has the same 16 MiB download limit. Folders are
excluded from multi-selection.

Uploads preserve existing files. Folder deletion includes the contents
and requires confirmation. Write actions depend on host permissions.

Pinch to resize text in files, Markdown, diffs and terminals. Under
**Settings → App → Text wrapping**, choose whether source files, diffs
and Markdown code blocks wrap independently.

Tap **…** next to the filename for **Edit**, **AI assistance** and
**Ask pmai**. File extensions select syntax colors for source, configuration,
markup and diff files. After editing, open **…** to **Save** to the host
or **Discard changes**. Discarding requires confirmation.
### Write Markdown and edit books

Open **Project details → Markdown documents** for the linked checkout. README,
AGENTS.md and the book summary appear first. Tap **+** to create a page in an
existing folder. To add a top-level chapter, enable **Append chapter**. To nest
or reorder chapters, edit the summary directly. Saving changes the working tree.
Review the diff in **Code → Changes** before committing.

Markdown files also open directly from **Code → Files**. Tap the pencil to
write and the eye to preview your draft. Select text and use the scrolling
format bar to style it. Tap the book icon to insert a relative page link.
Tap the checkmark to save. Opening a line from a diff shows the source.

The list button opens three views.

- **Pages** follows the nested links in mdBook’s `src/SUMMARY.md` or another
  `SUMMARY.md`. Use the arrows under a chapter to read in order.
- **Sections** jumps to a heading in your draft or preview.
- **Links** shows local Markdown links and scans the checkout for pages
  linking here. Tap a backlink to open its source line. Refresh the index
  after external edits.

The index skips hidden paths, symbolic links and common build and dependency
folders. It covers up to 1,500 directories and 2,000 pages. The editor and
backlink scan use UTF-8 files up to 512 KiB. Large or unreadable files
can leave backlinks incomplete.

## Modules

`MaiForge` is a standalone Swift package. Run its offline API tests with
`swift test --package-path MaiForge`. The local `MaiCore` package exports
`MaiCoding`, `MaiWorkspaceUI` and `MaiTerminalUI` alongside `MaiACP`
and `MaiUI`. Each app owns its navigation and project state.

## Preview the iPhone UI

On a Mac, run `make build SCHEME=ForgeMai` followed by
`bash test/forgemai-screenshots.sh`. The script installs the Debug build
on an iPhone simulator and writes PNGs into `build/forgemai-screenshots/`.
The previews use sample data and never require a GitHub account or a pmai host.
