[Documentation](README.md) · [Remote hosts](remote-hosts.md) · [Project boxes](boxes.md)

# Choose where your chat works

Start with the machine that has your repository. Use the local CLI on that
machine or select a paired host in PocketMai. A **project box** runs pmai in a
Docker or Podman container with its own clone, settings, and permissions. A
**Git worktree** adds a checkout and branch within the selected environment.
Use a box for sandboxing and a worktree when you want independent code changes.

## Start the CLI

```sh
pmai --cd ~/src/project
pmai --cd ~/src/project --worktree comparison
pmai --cd ~/src/project --reuse-worktree pmai/comparison -r

pmai box list
pmai --box ~/src/project --worktree comparison
```

`--box` takes the project path or an unambiguous ID prefix from `pmai box list`.
Create and enable the box from the project directory with `pmai box create`.
When the box is enabled, starting pmai in that project also enters it.
`--worktree` starts from the checked-out commit and makes a branch named
`pmai/NAME`. Leave the name out to generate one. Use `--` before an initial
message if you leave out the name. `--reuse-worktree` accepts the path or branch
of a checkout already registered with that Git repository. The CLI reports
the checkout path at startup.

## Change checkouts and branches

| What you want to do | CLI command |
| --- | --- |
| See the current branch and checkout path | `/git` |
| Pick a checkout in the modal list | `/git worktree` |
| List worktrees, disk usage, saved chats, and running agents | `/git worktree list` |
| Open a checkout by path or its checked-out branch | `/git worktree PATH` or `/git worktree BRANCH` |
| Create a worktree from a branch or commit | `/git worktree new comparison --from main` |
| Delete a linked worktree | `/git worktree`, then `d` and confirm |
| Pick a branch in the current checkout | `/git branch` |
| Switch to a local branch by name | `/git branch BRANCH` |
| Show the branch, upstream, and pending changes | `/git status` |
| Review local branches, worktrees and pull requests for cleanup | `/git cleanup` |
| Count unstaged lines added and removed | `/git locdiff` |
| Count lines added and removed for a GitHub change | `/git locdiff GITHUB_URL` |
| Pull commits with rebase and resolve conflicts with the model | `/git pull [URL]` or `/git pull REMOTE BRANCH` |
| Commit changes in a local checkout | `/git commit` |
| Combine the current branch's unpushed commits into one | `/git squash` |
| Split one unpublished commit into separate commits | `/git split [REF]` |
| Push a topic branch and open a GitHub pull request | `/git pr create` |

The modal lists open in buffer mode. In a plain terminal, the same commands
print choices you can select by name. Quote paths containing spaces. If a
branch is already checked out elsewhere, open that worktree. Git stops a
branch switch if it would overwrite edits. PocketMai also stops a switch while
a pmai agent is using the checkout. The CLI prompt shows the current branch
or a short commit ID for a detached checkout.

The worktree picker and list show how much disk space each checkout uses,
including hidden and untracked files. Nested worktrees are measured separately.
Linked worktrees share Git's object database, which counts toward the checkout
where that database is stored.

Press `Ctrl+D` to open the worktree deletion dialog while filtering the list.
The dialog starts on Cancel. Git can refuse deletion when the worktree has
local edits or untracked files.

`/git cleanup` starts a turn in the current chat from a local checkout. It
asks the agent to check merged branches, unused worktrees, stale worktree
registrations and related PRs (using `gh` when available). Review the proposed
names, paths and PR numbers and reply with the actions you approve. The agent
is instructed to recheck those items, avoid force deletion, leave remote
branches alone and report the result. Approval is conversational.

In a local checkout, `/git commit` asks the configured compaction model, or
the current model, to select files and write a commit message from the Git
status and diff excerpts. The command commits staged changes as staged along
with the files it selects. Git uses the repository's usual hooks and settings.
Both `/git help` and `/longhelp git` show the full command reference.

`/git status` shows how far the current branch is ahead of or behind its
locally recorded upstream. It lists staged, unstaged, untracked, and conflicted
paths from the checkout root and works in local and paired checkouts.

With no URL, `/git locdiff` compares tracked files across the checkout against
the Git index. Stage a new file with `git add -N` to include it in the diff.
Pass a GitHub `/pull/NUMBER` or `/commit/SHA` link for its line totals,
a `/tree/BRANCH` link to compare against the default branch, or a
`/compare/BASE...HEAD` link to choose both refs. For private repositories,
configure the GitHub tool token, set `GITHUB_TOKEN`, or sign in with `gh auth login`.

`/git pull` rebases the current branch onto its configured upstream. Use
`/git pull origin master` to pull the remote's `master` branch, or
`/git pull . master` to rebase onto your local `master`. A GitHub PR or
branch URL selects that ref, and a Git repository URL selects the remote's
default branch. The current model resolves conflicted files through its
tool loop. If the rebase pauses, use `git status` to inspect it. Resolve the
remaining conflicts and run `git rebase --continue`, or run
`git rebase --abort` to return to the original branch state.

`/git squash` combines all commits ahead of the current branch's locally
recorded upstream, such as `origin/master`. It keeps the oldest commit's author
and combines the original messages in history order. Staged, unstaged, and
untracked changes stay in the checkout. The command requires at least two
unpushed commits. If the branch has diverged from its upstream, run
`/git pull` first.

`/git split` asks the configured compaction model, or the current model, to
group the files and hunks in the selected commit and propose messages. It
defaults to `HEAD` and previews the plan. Confirm it in the buffer or use
`--yes` to generate and apply the plan in plain mode. Add instructions after
`--` to guide the grouping, for example
`/git split HEAD~1 -- put the tests in a separate commit`. A split keeps the
original author and committed contents, recreates newer commits in the same
order, and preserves staged, unstaged, and untracked changes. Choose an
unpublished commit in a linear stretch ending at the current branch tip.

`/git pr create` pushes the current topic branch to its configured push remote
on GitHub.com and opens a PR against the repository's default branch. For a
fork, it targets the upstream repository's default branch. The latest commit
supplies the title and description. The command uses `gh` authentication and
rejects `main`, `master`, and branches with an existing PR before pushing.

Opening a local worktree brings up that folder's saved chats. Opening a
worktree from a paired CLI chat starts a fresh chat on the host in the selected
folder. Run separate CLI sessions or open separate remote chats to work in
multiple checkouts concurrently.

## Fork a conversation

```text
/fork Try a second approach
/fork --worktree experiment --from main -- Try this in isolation
/fork --reuse pmai/experiment -- Compare this with the first approach
/view forks
```

`/fork` copies the conversation into a new chat. Use `--worktree` to create
a checkout or `--reuse` to select one that already exists. The optional
message after `--` goes to the fork. A new worktree starts from a commit,
including the latest committed change at `HEAD` when you omit `--from`.
Uncommitted edits stay in their original checkout. Reusing an existing
worktree uses the files already there.

`/view forks` shows the original chat, branches of its conversation, and the
selected chat marked with `›`. In buffer mode this opens in the split. In a
plain terminal it prints the tree. Fork relationships are saved with the
conversation. Copies created before fork ancestry was recorded appear as
separate roots. Deleting a conversation keeps its Git checkout on disk.

## Work from a paired host

Run `/remote connect HOST` in the CLI after pairing. The same `/git` and
`/fork` commands then use the host's checkout. Use `/remote disconnect` to
return to a local chat.

On iOS, open the workspace drawer and choose **Git**. On macOS, choose **Git**
in the workspace inspector. **Branches** shows the checked-out branch and
lets you switch local branches. **Worktrees** shows checkouts, conversations,
and active pmai agents. Open a worktree's menu for **New Chat Here**,
**Fork Current Chat Here**, or **Browse Files**. Tap or click **New Worktree**
to choose a name and a base branch or commit. Refresh Git to update the
activity list.

To pair directly to a box, start pmai with `--box PROJECT` on the host machine.
Inside that REPL, run `/remote serve --name 'Project Box'` and pair to the
resulting host. The box needs the network access required by the chosen
transport and model provider. Keep the serving REPL running while you work
from another device. For pairing and transport options, see [Remote hosts](remote-hosts.md).

Remote worktree creation and cross-worktree forking require an updated pmai
host. Git changes follow the host's shell tool permissions. When a remote host
serves only the repository directory, pmai can create worktrees in
`.git/pmai-checkouts` so they stay inside the served root. To access an existing
checkout outside a restricted root, add its path to the host's served paths.

## How this compares

- Claude Code keeps sessions with their working directories. Its resume picker
  starts with the current worktree, and `/branch` gives a copy of the chat its
  own session ID. PocketMai includes the checkout choice in the fork command
  and shows the parent relationship in the split. [Claude Code sessions](https://code.claude.com/docs/en/how-claude-code-works#work-with-sessions)
- Codex Remote lets you choose a branch or create an isolated worktree for a
  new chat on a connected machine. Its `/fork` copies the current history and
  `/status` shows the session's workspace. PocketMai puts the branch in the
  CLI prompt and checkout choices in the remote Git inspector. [Codex Remote workflow](https://developers.openai.com/blog/mastering-codex-remote-for-engineering)
- T3 Code treats the server as an environment, with desktop, iOS, and Android
  clients choosing projects and checkouts there. Threads sharing a checkout
  share its branch. PocketMai uses paired hosts for the same machine selection
  and offers a project box for container isolation. [T3 Code environments](https://t3.codes/docs) · [T3 Code threads and worktrees](https://t3.codes/docs/thread-sidebar)
