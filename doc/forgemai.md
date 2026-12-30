# ForgeMai for iPhone and iPad

ForgeMai is the repository-first client for a remote pmai workstation.
It uses iOS 18 or later. Open `PocketMai.xcodeproj`, select **ForgeMai**
and run it. For an unsigned simulator build use `make build SCHEME=ForgeMai`.
Device builds need a signing team and a provisioning profile for
`io.github.trufae.forgemai` with the `group.io.github.trufae.mai` App Group.

## Connect a project

1. Open **Projects → +**. Choose GitHub, GitLab or Gitea, enter the HTTPS
   server origin and a repository like `owner/repo`. GitLab subgroups work too.
2. Paste a token for the selected server, use **Sign in with GitHub**
   on github.com, or leave the token empty for anonymous reads.
3. For coding tasks, run `/remote serve --path .` inside pmai on the
   workstation. Paste its `pmai-acp://connect/…` link into ForgeMai. Approve
   the device on the workstation. Use an absolute checkout path or keep the
   shared folder. Check that the selected repository matches that checkout.
4. Save the project. You can add the remote later with **Projects → Edit**.

### GitHub sign-in

Use the public client ID of a [registered OAuth app](https://github.com/settings/developers)
with Device Flow enabled. The client ID is remembered on the phone.
Choose public repositories or include private repositories, copy the displayed
code, open GitHub, check the permissions and authorize. Return to ForgeMai
to finish and save the project. No client secret is needed. A token with
narrower permissions can also be used. To revoke access, use GitHub's
authorized applications settings.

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

## Review a change

Open a pull or merge request in **Inbox → Diff**. Filter files, collapse
sections, adjust the font or tap a source line to save a comment. **Ask pmai**
attaches the patch. Inspect the result, then use **Use draft** to populate
the review. Review drafts are local to the project, request and head commit.
**Import from gsadv** reads matching saved drafts on the paired host.

Use **Review** to check the decision, summary and annotations before submitting.
When the head changes, reopen the diff and review the new revision. For
GitLab, submit one discussion, one comment or a standalone approval at a time.
GitHub and Gitea support grouped review submissions.

## Manage issues and advisories

Use the archive button to switch between open and closed issues. You can
create, edit, comment, close and reopen them. Search filters the loaded pages.

GitHub **Advisories** lists repository advisories. Create private drafts
with package, severity and version information and edit draft text. Use
GitHub for publication. GitLab **Confidential** manages confidential issues.
Gitea omits this queue. Private reports have no automatic model actions.

## Work on code

- **Tasks** lists saved runs and the host's to-dos. Start from a preset,
  edit the prompt, or save a custom action. An isolated worktree starts
  at the current HEAD. Opening a PR does not check out its branch.
- Different tasks can run concurrently. Use separate worktrees when changing
  files in parallel. Open a task to approve a tool, answer a question,
  stop work, follow up or open the associated checkout.
- **Reload remote session** attaches with the same task ID and requests
  history without resubmitting the prompt. Recovery of active work depends
  on the gateway retaining the worker. A host restart can interrupt a turn.
- **Code** shows files, unstaged changes, commit diffs and an interactive
  terminal. Tap a current line in an unstaged diff to open its file. Edit
  UTF-8 files up to 512 KiB. If the file changed on the host, copy your
  edits and reopen it before reconciling changes.

## Modules

`MaiForge` is a standalone Swift package. Run its offline API tests with
`swift test --package-path MaiForge`. The local `MaiCore` package exports
`MaiCoding`, `MaiWorkspaceUI` and `MaiTerminalUI` alongside `MaiACP`
and `MaiUI`. Each app owns its navigation and project state.

## Preview the iPhone UI

In **Actions → CI → Run workflow**, enable **Capture ForgeMai screens**
and download the `forgemai-screenshots` artifact. To request the same
previews on a push to main, include `[screenshots]` in the head commit message.

Locally, run `make build SCHEME=ForgeMai` followed by
`bash test/forgemai-screenshots.sh`. The script installs the Debug build
on an iPhone simulator and writes PNGs into `build/forgemai-screenshots/`.
The previews use sample data and never require a GitHub account or a pmai host.
