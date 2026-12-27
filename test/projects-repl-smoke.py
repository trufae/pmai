#!/usr/bin/env python3
"""Check indexed project switching and isolated chat, memory, and skill state."""
import json
from http.server import ThreadingHTTPServer
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
from smoke import start_server, JSONProvider, project_storage, clean_environment, read_chat, run_repl


def verify_worktrees(command, home, root):
    repo = root / "git project"
    repo.mkdir()

    def git(*args):
        return subprocess.run(["git", *args], cwd=repo, env=clean_environment(), check=True,
                              text=True, capture_output=True, timeout=25).stdout

    git("init", "-q", "-b", "main")
    git("-c", "user.name=Smoke Test", "-c", "user.email=smoke@example.test",
        "commit", "--allow-empty", "-qm", "base")
    git("branch", "alternate")
    (repo / "uncommitted.txt").write_text("Only in main.\n")
    output = run_repl(command, ["/chat rename Source", "Shared context",
                               "/fork --worktree comparison -- Follow-up on the fork",
                               "/git worktree list", "/view forks", "/git worktree main",
                               "/git branch alternate", "/git",
                               "/fork --reuse pmai/comparison -- Reuse the checkout",
                               "/git"], cwd=repo, env=clean_environment())
    assert "Switched branch to alternate." in output, output
    assert f"alternate · {repo}" in output, output
    assert "└─ › Follow-up on the fork" in output, output
    worktree = next((root / "git project.pmai-worktrees").iterdir())
    assert re.search(rf"pmai/comparison · [^·\n]+ · {re.escape(str(worktree))}", output), output
    assert not (worktree / "uncommitted.txt").exists()
    original = next(read_chat(path) for path in (project_storage(home, repo) / "chats").glob("*.json")
                    if read_chat(path)["title"] == "Source")
    copies = [read_chat(path) for path in (project_storage(home, worktree) / "chats").glob("*.json")]
    assert {chat["title"] for chat in copies} == {"Follow-up on the fork", "Reuse the checkout"}, copies
    assert all(chat["fork"]["parentID"] == original["id"] for chat in copies), copies
    assert "Follow-up on the fork" not in json.dumps(original["messages"]), original
    assert "Reuse the checkout" not in json.dumps(original["messages"]), original
    assert (repo / "uncommitted.txt").read_text() == "Only in main.\n"
    listing = subprocess.run(command + ["--reuse-worktree", "pmai/comparison", "-l"], cwd=repo,
                             env=clean_environment(), check=True, text=True, capture_output=True, timeout=25)
    assert "Follow-up on the fork" in listing.stdout and "Reuse the checkout" in listing.stdout, listing.stdout
    assert listing.stderr.startswith("Opened worktree at "), listing.stderr
    assert Path(listing.stderr.strip().removeprefix("Opened worktree at ")).samefile(worktree), listing.stderr
    (worktree / ".disk-usage-fixture").write_bytes(b"x" * (2 * 1024 * 1024))
    output = run_repl(command, ["/git worktree list"], cwd=repo, env=clean_environment())
    assert re.search(rf"pmai/comparison · 2(?:[.,]0)? MB · {re.escape(str(worktree))}", output), output
    # Cleanup should start a review in chat and leave even merged branches intact.
    before = git("branch", "--list"), git("worktree", "list", "--porcelain")
    review = run_repl(command, ["/git cleanup"], cwd=repo, env=clean_environment())
    assert "Hello from MaiCore" in review and "pull requests" in review and "approve" in review, review
    assert before == (git("branch", "--list"), git("worktree", "list", "--porcelain"))
    print("Worktree forks retain conversation history and run in the chosen checkout; branches switch independently.")


def verify_git_commit(binary, root):
    repo = root / "commit project"
    source = repo / "source"
    source.mkdir(parents=True)
    env = {key: value for key, value in clean_environment().items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)

    def git(*args):
        return subprocess.run(["git", *args], cwd=repo, env=env, check=True,
                              text=True, capture_output=True, timeout=15).stdout

    tracked = source / "tracked.txt"
    tracked.write_text("base\n")
    git("init", "-q", "-b", "main")
    git("config", "user.name", "Smoke Test")
    git("config", "user.email", "smoke@example.test")
    git("add", "source/tracked.txt")
    git("commit", "-qm", "base")
    requested = []
    selected = "literal [draft].txt"
    message = "Document the draft format"

    class Provider(JSONProvider):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requested.append(request)
            evidence = request["messages"][-1]["content"]
            match = re.search(r'^(\d+) selectable \[\?\?\] "literal \[draft\]\.txt"$', evidence, re.MULTILINE)
            ids = [int(match[1])] if match and len(requested) == 2 else [999]
            self.respond({"choices": [{"message": {"role": "assistant", "content": json.dumps(
                {"files": ids, "message": message})}, "finish_reason": "stop"}]})

    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        thread = start_server(server)
        try:
            config = root / "commit-config.json"
            config.write_text(json.dumps({
                "defaultAgent": "main", "providers": [{"id": "local", "kind": "openAICompatible",
                    "baseURL": f"http://127.0.0.1:{server.server_port}/v1"}],
                "agents": [{"id": "main", "provider": "local", "model": "fixture"}],
                "use": {"plan": False},
            }))
            command = [binary, "--home", str(root / "commit-home"), "--config", str(config), "--no-markdown"]
            help_output, long_help, clean = run_repl(command, ["/git help", "/longhelp git", "/git commit"],
                                                    cwd=source, env=env, split=True)
            start = "/git                          Show"
            assert help_output[help_output.index(start):].strip() == long_help[long_help.index(start):].strip()
            assert "Nothing to commit." in clean and not requested, (clean, requested)

            tracked.write_text("staged documentation\n")
            git("add", "source/tracked.txt")
            tracked.write_text("additional unstaged edits\n")
            (repo / selected).write_text("Draft format details\n")
            (repo / "literal d.txt").write_text("Unrelated edits\n")
            before = git("status", "--porcelain")
            output = run_repl(command, ["/git commit"], cwd=source, env=env, allow_errors=True)
            assert "did not select files available to stage" in output, output
            assert git("log", "-1", "--format=%s").strip() == "base"
            assert git("status", "--porcelain") == before

            output = run_repl(command, ["/git commit"], cwd=source, env=env)
            assert message in output and len(requested) == 2, (output, requested)
            assert git("log", "-1", "--format=%s").strip() == message
            assert git("show", f"HEAD:{selected}") == "Draft format details\n"
            assert git("show", "HEAD:source/tracked.txt") == "staged documentation\n"
            assert git("status", "--porcelain").splitlines() == [" M source/tracked.txt", "?? \"literal d.txt\""]
        finally:
            server.shutdown()
            thread.join(timeout=5)
    print("/git commit validates model selections and commits staged changes and selected files: passed")


def verify_git_pull(binary, root):
    env = {key: value for key, value in clean_environment().items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    remote = root / "pull origin"
    local = root / "pull checkout"
    remote.mkdir()

    def git(repo, *args):
        return subprocess.run(["git", *args], cwd=repo, env=env, check=True,
                              text=True, capture_output=True, timeout=15).stdout.strip()

    def commit(repo, name, **files):
        for path, contents in files.items():
            (repo / path).write_text(contents + "\n")
        git(repo, "add", "--all")
        git(repo, "commit", "-qm", name)

    def configure(repo):
        git(repo, "config", "user.name", "Smoke Test")
        git(repo, "config", "user.email", "smoke@example.test")

    script = "literal [script].sh"
    git(remote, "init", "-qb", "main")
    configure(remote)
    commit(remote, "Base", **{script: "base", "empty.txt": "base"})
    git(remote, "branch", "master")
    git(root, "clone", "-q", str(remote), str(local))
    configure(local)
    config = root / "pull-config.json"
    resolutions = {script: {"action": "write", "content": "upstream and local\n"},
                   "empty.txt": {"action": "upstream"}}
    requested = []
    manual_edits = []

    class Provider(JSONProvider):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            message = {"role": "assistant", "content": "Resolved"}
            last = request["messages"][-1]
            finish = "stop"
            if last["role"] == "user":
                path = next(path for path in resolutions if json.dumps(path) in last["content"])
                requested.append(path)
                if manual_edits:
                    manual_edits.pop().write_text("manual edit during resolution\n")
                message["tool_calls"] = [{"id": "read", "type": "function", "function": {
                    "name": "git_conflict", "arguments": json.dumps({"path": path, "action": "read",
                                                                     "version": "upstream"})}}]
                finish = "tool_calls"
            elif last.get("tool_call_id") == "read":
                path = requested[-1]
                assert last["content"] == ("upstream\n" if path == script else "upstream replacement\n"), request
                message["tool_calls"] = [{"id": "resolve", "type": "function", "function": {
                    "name": "git_conflict", "arguments": json.dumps({"path": path, **resolutions[path]})}}]
                finish = "tool_calls"
            self.respond({"choices": [{"message": message, "finish_reason": finish}]})

    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        thread = start_server(server)
        try:
            config.write_text(json.dumps({
                "defaultAgent": "main", "providers": [{"id": "local", "kind": "openAICompatible",
                    "baseURL": f"http://127.0.0.1:{server.server_port}/v1"}],
                "agents": [{"id": "main", "provider": "local", "model": "fixture",
                            "retry": {"attempts": 0}}],
                "use": {"plan": False},
            }))
            command = [binary, "--home", str(root / "pull-home"), "--config", str(config),
                       "--no-stream", "--no-markdown"]
            commit(remote, "Default branch", **{"main.txt": "main"})
            git(remote, "switch", "-q", "master")
            commit(remote, "Master branch", **{script: "upstream", "empty.txt": "upstream replacement"})
            master = git(remote, "rev-parse", "HEAD")
            git(remote, "switch", "-q", "main")
            run_repl(command, ["/git pull"], cwd=local, env=env)
            assert git(local, "rev-parse", "HEAD") == git(remote, "rev-parse", "main")
            assert (local / script).read_text() == "base\n"

            git(local, "config", "rebase.backend", "apply")
            git(local, "config", "pull.ff", "only")
            git(local, "config", "rerere.enabled", "true")
            git(local, "config", "rerere.autoUpdate", "true")
            if os.name != "nt":
                (local / script).chmod(0o755)
            commit(local, "Resolve script", **{script: "local"})
            commit(local, "Drop redundant resolution", **{"empty.txt": "local"})
            commit(local, "Keep remaining work", **{"local.txt": "local"})
            old_tip = git(local, "rev-parse", "HEAD")

            manual_edits.append(local / script)
            output = run_repl(command, ["/git pull origin master"], cwd=local, env=env, allow_errors=True)
            assert "changed while the model was resolving conflicts" in output, output
            assert (local / script).read_text() == "manual edit during resolution\n"
            assert git(local, "--literal-pathspecs", "ls-files", "-u", "--", script)
            output = run_repl(command, ["/git status", "/git pull origin master"], cwd=local, env=env,
                              allow_errors=True)
            assert "Unmerged paths:" in output and script in output, output
            assert "A rebase is already in progress" in output, output
            git(local, "rebase", "--abort")

            requested.clear()
            output = run_repl(command, ["/git pull origin master"], cwd=local, env=env)
            git(local, "merge-base", "--is-ancestor", master, "HEAD")
            assert git(local, "branch", "--show-current") == "main"
            assert git(local, "rev-parse", "--abbrev-ref", "@{upstream}") == "origin/main"
            subjects = git(local, "log", "--format=%s", f"{master}..HEAD").splitlines()
            assert subjects == ["Keep remaining work", "Resolve script", "Default branch"], (subjects, output)
            assert (local / script).read_text() == "upstream and local\n"
            assert (local / "empty.txt").read_text() == "upstream replacement\n"
            assert git(local, "status", "--porcelain") == ""
            if os.name != "nt":
                assert git(local, "--literal-pathspecs", "ls-files", "-s", "--", script).startswith("100755 ")
            assert set(requested) == {script, "empty.txt"}, requested

            resolved_tree = git(local, "rev-parse", "HEAD^{tree}")
            git(local, "switch", "-qc", "retry", old_tip)
            git(local, "config", f"url.{remote.as_uri()}.insteadOf", "https://github.com/example/project.git")
            requested.clear()
            run_repl(command, ["/git pull https://github.com/example/project/tree/master"], cwd=local, env=env)
            assert git(local, "rev-parse", "HEAD^{tree}") == resolved_tree
            assert git(local, "status", "--porcelain") == ""
            assert script not in requested, requested

            git(local, "switch", "-qc", "stash-check", "origin/master")
            git(remote, "switch", "-q", "master")
            commit(remote, "Update upstream", **{"empty.txt": "new upstream"})
            git(local, "config", "rebase.autoStash", "true")
            (local / "empty.txt").write_text("uncommitted edit\n")
            output = run_repl(command, ["/git pull origin master"], cwd=local, env=env, allow_errors=True)
            assert "unmerged files remain" in output, output
            assert git(local, "rev-parse", "HEAD") == git(remote, "rev-parse", "master")
            assert git(local, "show", "stash@{0}:empty.txt") == "uncommitted edit"
        finally:
            server.shutdown()
            thread.join(timeout=5)
    print("/git pull selects master, continues after conflicts, preserves edits, and reuses resolutions: passed")


def verify_git_squash(command, root):
    env = {key: value for key, value in clean_environment().items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    remote = root / "squash origin"
    local = root / "squash checkout"
    remote.mkdir()

    def git(repo, *args):
        return subprocess.run(["git", *args], cwd=repo, env=env, check=True,
                              text=True, capture_output=True, timeout=15).stdout

    def configure(repo):
        git(repo, "config", "user.name", "Smoke Test")
        git(repo, "config", "user.email", "smoke@example.test")

    git(remote, "init", "-qb", "master")
    configure(remote)
    (remote / "tracked.txt").write_text("base\n")
    git(remote, "add", "tracked.txt")
    git(remote, "commit", "-qm", "Published base")
    git(root, "clone", "-q", str(remote), str(local))
    configure(local)
    base = git(local, "rev-parse", "HEAD")

    output = run_repl(command, ["/git squash"], cwd=local, env=env, allow_errors=True)
    assert "no unpushed commits" in output and git(local, "rev-parse", "HEAD") == base, output
    tracked = local / "tracked.txt"
    tracked.write_text("committed\n")
    git(local, "add", "tracked.txt")
    git(local, "commit", "-qm", "First change", "-m", "Describe the first change.",
        "--author", "Original Author <original@example.test>")
    first = git(local, "rev-parse", "HEAD")
    output = run_repl(command, ["/git squash"], cwd=local, env=env, allow_errors=True)
    assert "only one unpushed commit" in output and git(local, "rev-parse", "HEAD") == first, output

    tracked.write_text("another commit\n")
    git(local, "commit", "-qam", "Second change")
    git(local, "commit", "-qm", "Third change", "--allow-empty")
    old_tip = git(local, "rev-parse", "HEAD")
    old_tree = git(local, "rev-parse", "HEAD^{tree}")
    tracked.write_text("staged change\n")
    git(local, "add", "tracked.txt")
    tracked.write_text("unstaged change\n")
    (local / "untracked.txt").write_text("untracked change\n")
    index = git(local, "diff", "--cached")
    worktree = git(local, "diff")

    subdir = local / "subdir"
    subdir.mkdir()
    status, output = run_repl(command, ["/git status", "/git squash"], cwd=subdir, env=env, split=True)
    assert "ahead of 'origin/master' by 3 commits" in status, status
    for section, path in [("Changes to be committed:", "tracked.txt"),
                          ("Changes not staged for commit:", "tracked.txt"),
                          ("Untracked files:", "untracked.txt")]:
        _, found, contents = status.partition(section)
        assert found and path in contents.split("\n\n", 1)[0], status
    assert "../tracked.txt" not in status and "../untracked.txt" not in status, status
    assert "Squashed 3 unpushed commits" in output, output
    assert git(local, "rev-parse", "HEAD^") == base
    assert git(local, "rev-parse", "HEAD^{tree}") == old_tree
    assert git(local, "rev-parse", "HEAD@{1}") == old_tip
    assert git(local, "show", "-s", "--format=%an <%ae>") == "Original Author <original@example.test>\n"
    assert git(local, "show", "-s", "--format=%B").strip() == (
        "First change\n\nDescribe the first change.\n\nSecond change\n\nThird change")
    assert git(local, "diff", "--cached") == index and git(local, "diff") == worktree
    assert (local / "untracked.txt").read_text() == "untracked change\n"

    git(local, "commit", "-qm", "More local work")
    git(remote, "commit", "-qm", "Upstream advanced", "--allow-empty")
    git(local, "fetch", "--quiet")
    diverged = git(local, "rev-parse", "HEAD")
    output = run_repl(command, ["/git squash"], cwd=local, env=env, allow_errors=True)
    assert "diverged from its upstream" in output and git(local, "rev-parse", "HEAD") == diverged, output
    print("/git squash combines only unpublished commits and preserves staged and unstaged work: passed")


def verify_git_split(binary, root):
    repo = root / "split project"
    repo.mkdir()
    env = {key: value for key, value in clean_environment().items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)

    def git(*args):
        return subprocess.run(["git", *args], cwd=repo, env=env, check=True,
                              text=True, capture_output=True, timeout=15).stdout

    git("init", "-qb", "master")
    git("config", "user.name", "Smoke Test")
    git("config", "user.email", "smoke@example.test")
    code = repo / "code.txt"
    original = "".join(f"line {index}\n" for index in range(1, 29))
    code.write_text(original)
    git("add", "code.txt")
    git("commit", "-qm", "Published base")
    base = git("rev-parse", "HEAD").strip()
    git("update-ref", "refs/remotes/origin/master", base)

    later_hunk = original.replace("line 24\n", "Fix later behavior\n")
    fixed = later_hunk.replace("line 2\n", "Fix earlier behavior\nKeep this together\n")
    code.write_text(fixed)
    (repo / "image.bin").write_bytes(b"fixture\0image")
    git("add", "code.txt", "image.bin")
    git("commit", "-qm", "Combined changes", "--author", "Original Author <original@example.test>")
    (repo / "readme.txt").write_text("Newer documentation\n")
    git("add", "readme.txt")
    git("commit", "-qm", "Document the changes")
    old_tip = git("rev-parse", "HEAD")
    old_tree = git("rev-parse", "HEAD^{tree}")
    code.write_text(fixed + "Staged change\n")
    git("add", "code.txt")
    code.write_text(fixed + "Unstaged change\n")
    (repo / "untracked.txt").write_text("Untracked change\n")
    staged, unstaged = git("diff", "--cached"), git("diff")

    requests = []
    groups = [{"changes": [2], "message": "Fix later behavior"},
              {"changes": [1], "message": "Fix earlier behavior"},
              {"changes": [3], "message": "Add the image fixture"}]

    class Provider(JSONProvider):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            evidence = request["messages"][-1]["content"]
            requests.append(evidence)
            plan = groups if "invalid plan" not in evidence else [groups[0], groups[0], groups[2]]
            self.respond({"choices": [{"message": {"role": "assistant", "content": json.dumps({"commits": plan})},
                                        "finish_reason": "stop"}]})

    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        thread = start_server(server)
        try:
            config = root / "split-config.json"
            config.write_text(json.dumps({
                "defaultAgent": "main", "providers": [{"id": "local", "kind": "openAICompatible",
                    "baseURL": f"http://127.0.0.1:{server.server_port}/v1"}],
                "agents": [{"id": "main", "provider": "local", "model": "fixture"}],
                "use": {"plan": False},
            }))
            command = [binary, "--home", str(root / "split-home"), "--config", str(config), "--no-markdown"]
            output = run_repl(command, ["/git split origin/master --yes"], cwd=repo, env=env, allow_errors=True)
            assert "already on a remote-tracking branch" in output and not requests, output
            output = run_repl(command, ["/git split HEAD~1 --yes -- invalid plan"], cwd=repo, env=env,
                              allow_errors=True)
            assert "assign each change exactly once" in output and git("rev-parse", "HEAD") == old_tip, output
            output = run_repl(command, ["/git split HEAD~1"], cwd=repo, env=env)
            assert "Fix later behavior" in output and git("rev-parse", "HEAD") == old_tip, output
            output = run_repl(command, ["/git split HEAD~1 --yes -- keep the image separate"], cwd=repo, env=env)
            assert "Split into 3 commits" in output and "keep the image separate" in requests[-1], output
        finally:
            server.shutdown()
            thread.join(timeout=5)

    assert git("log", "--reverse", "--format=%s", f"{base}..HEAD").splitlines() == [
        "Fix later behavior", "Fix earlier behavior", "Add the image fixture", "Document the changes"]
    assert git("show", "HEAD~3:code.txt") == later_hunk
    assert git("show", "HEAD~2:code.txt") == fixed
    assert git("log", "-3", "--format=%an", "HEAD~1").splitlines() == ["Original Author"] * 3
    assert git("rev-parse", "HEAD^{tree}") == old_tree and git("rev-parse", "HEAD@{1}") == old_tip
    assert git("diff", "--cached") == staged and git("diff") == unstaged
    assert (repo / "untracked.txt").read_text() == "Untracked change\n"
    print("/git split previews and splits hunks, preserves later commits and edits, and rejects unsafe plans: passed")


def verify_git_pr_create(command, root):
    if os.name == "nt":
        return
    repo = root / "pr checkout"
    remote = root / "pr remote"
    bin_dir = root / "pr tools"
    repo.mkdir()
    bin_dir.mkdir()
    git_path = shutil.which("git")
    env = {key: value for key, value in clean_environment().items()
           if not key.startswith(("GIT_", "GH_", "GITHUB_"))}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_SSH_COMMAND="false",
               GH_CONFIG_DIR=str(root / "empty-gh-config"))

    def git(*args):
        return subprocess.check_output([git_path, *args], cwd=repo, env=env, text=True, timeout=15).strip()

    git("init", "--bare", "-q", str(remote))
    git("init", "-qb", "main")
    git("config", "user.name", "Smoke Test")
    git("config", "user.email", "smoke@example.test")
    git("commit", "-qm", "Base", "--allow-empty")
    git("remote", "add", "origin", "git@github.com:fixture-owner/project.git")
    git("branch", "master")
    env.update(PATH=str(bin_dir) + os.pathsep + env["PATH"], PR_TEST_GIT=git_path,
               PR_TEST_REMOTE=str(remote), PR_TEST_PAYLOAD=str(root / "published-pr.json"))
    tools = bin_dir / "git"
    tools.write_text(f"#!{sys.executable}\n" + """\
import json
import os
from pathlib import Path
import subprocess
import sys

args = sys.argv[1:]
git = os.environ["PR_TEST_GIT"]
remote = os.environ["PR_TEST_REMOTE"]
payload = Path(os.environ["PR_TEST_PAYLOAD"])
if Path(sys.argv[0]).name == "git":
    if args[:2] == ["--no-pager", "push"]:
        remote_index = args.index("--") + 1
        assert args[remote_index] == "origin", args
        args[remote_index] = remote
    os.execv(git, [git, *args])

assert args[:3] == ["api", "--hostname", "github.com"], args
endpoint = args[3]
url = "https://github.com/upstream-owner/project/pull/42"
if endpoint == "repos/fixture-owner/project":
    print(json.dumps({"full_name": "fixture-owner/project", "default_branch": "main", "fork": True,
                      "parent": {"full_name": "upstream-owner/project", "default_branch": "master"}}))
elif args[4:6] == ["--method", "GET"]:
    assert endpoint in ("repos/upstream-owner/project/pulls", "repos/fixture-owner/project/pulls"), args
    assert "state=all" in args, args
    duplicate = "head=fixture-owner:existing" in args or (
        "head=fixture-owner:topic/fix" in args and payload.exists())
    print(json.dumps([{"html_url": url, "state": "closed"}] if duplicate else []))
else:
    assert endpoint == "repos/upstream-owner/project/pulls" and args[4:6] == ["--method", "POST"], args
    request = json.load(sys.stdin)
    assert request["head"] == "fixture-owner:topic/fix", request
    subprocess.run([git, "--git-dir", remote, "show-ref", "--verify", "refs/heads/topic/fix"],
                   capture_output=True, check=True, timeout=15)
    payload.write_text(json.dumps(request))
    print(json.dumps({"html_url": url}))
""")
    tools.chmod(0o755)
    (bin_dir / "gh").symlink_to(tools)

    for branch in ("main", "master", "existing"):
        if branch == "existing":
            git("switch", "-qc", branch)
        else:
            git("switch", "-q", branch)
        output = run_repl(command, ["/git pr create"], cwd=repo, env=env, allow_errors=True)
        error = "already has a pull request" if branch == "existing" else "Create a topic branch"
        assert error in output, output
        assert git("--git-dir", str(remote), "for-each-ref", "--format=%(refname)") == ""

    git("switch", "-qc", "topic/fix")
    git("commit", "-qm", "Fix the topic", "-m", "Describe the fix.", "--allow-empty")
    tip = git("rev-parse", "HEAD")
    output = run_repl(command, ["/git pr create"], cwd=repo, env=env)
    assert "https://github.com/upstream-owner/project/pull/42" in output, output
    assert json.loads(Path(env["PR_TEST_PAYLOAD"]).read_text()) == {
        "head": "fixture-owner:topic/fix", "base": "master", "title": "Fix the topic", "body": "Describe the fix."}
    assert git("--git-dir", str(remote), "rev-parse", "refs/heads/topic/fix") == tip

    git("commit", "-qm", "More work", "--allow-empty")
    output = run_repl(command, ["/git pr create"], cwd=repo, env=env, allow_errors=True)
    assert "already has a pull request" in output, output
    assert git("--git-dir", str(remote), "rev-parse", "refs/heads/topic/fix") == tip
    print("/git pr create publishes a topic branch and rejects protected and duplicate branches before pushing: passed")


def run():
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="pmai-projects-") as directory:
        root = Path(directory).resolve()
        one, two, new = [root / name for name in ["one", "two", "new project"]]
        for path in [one, two, new]:
            path.mkdir()
        # Explicit local directories keep the portable/legacy layout.
        (one / ".pmai").mkdir()
        (new / ".pmai").mkdir()
        home = root / "home"
        config = root / "settings.json"
        config.write_text(json.dumps({"defaultAgent": "main", "providers": [{"id": "hello", "kind": "hello"}],
            "agents": [{"id": "main", "provider": "hello", "model": "hello"}], "use": {"plan": False}}))
        command = [binary, "--home", str(home), "--config", str(config), "--no-markdown"]
        for path, prompt in [(one, "first project chat"), (two, "second project chat")]:
            result = subprocess.run(command + [prompt], cwd=path, env=clean_environment(),
                                    capture_output=True, text=True, timeout=25)
            assert result.returncode == 0, result.stderr
        for path, marker, skill in [(one, "FIRST_PROJECT_MEMORY", "first-project-skill"),
                                    (two, "SECOND_PROJECT_MEMORY", "second-project-skill")]:
            run_repl(command, ["/memory add " + marker], cwd=path, env=clean_environment())
            skill_dir = project_storage(home, path) / "skills" / skill
            skill_dir.mkdir(parents=True)
            (skill_dir / "SKILL.md").write_text(f"---\nname: {skill}\ndescription: Test project skill\n---\nTest instructions.\n")
        # Saved state must survive cleaning the checkout, including after /vdb.
        subprocess.run(['git', 'init', '-q', str(two)], check=True)
        (two / 'guide.md').write_text('CENTRAL_STORAGE_GUIDE describes durable project history.\n')
        subprocess.run(['git', '-C', str(two), 'add', 'guide.md'], check=True)
        (two / '.gitignore').write_text('.pmai/\n')
        output = run_repl(command, ['/todo add Survive cleanup', '/set debug on',
                                   '/vdb index guide.md'], cwd=two, env=clean_environment())
        assert not (two / '.pmai').exists(), 'Opening or indexing created local project storage'
        storage = project_storage(home, two)
        assert (storage / 'settings.json').is_file()
        subprocess.run(['git', '-C', str(two), 'clean', '-xdf'], check=True, capture_output=True)
        output = run_repl(command, ['/chat list', '/memory', '/todo', '/skills list',
                                   '/vdb query CENTRAL_STORAGE_GUIDE'], cwd=two, env=clean_environment())
        for marker in ('second project chat', 'SECOND_PROJECT_MEMORY', 'Survive cleanup',
                       'second-project-skill', 'CENTRAL_STORAGE_GUIDE'):
            assert marker in output, (marker, output)
        assert json.loads((storage / 'settings.json').read_text())['debug'] is True
        assert (storage / 'debug.jsonl').is_file()
        assert not (two / '.pmai').exists()
        print('Central chats, memory, todo, skills, settings and vector index survive git clean -xdf: passed')
        files_one = set((one / ".pmai/chats").glob("*.json"))
        files_two = set((project_storage(home, two) / "chats").glob("*.json"))
        if os.name != "nt":
            # Catch inflated totals from sparse files, hard links, or following
            # symlinks outside storage, and omitted nested/hidden storage files.
            nested = project_storage(home, two) / ".cache/nested"
            nested.mkdir(parents=True)
            payload = nested / "payload"
            payload.write_bytes(b"x" * 32768)
            os.link(payload, nested / "hardlink")
            with (nested / "sparse").open("wb") as stream:
                stream.truncate(64 * 1024 * 1024)
            outside = root / "outside"
            outside.mkdir()
            (outside / "payload").write_bytes(b"x" * 524288)
            (nested / "external").symlink_to(outside, target_is_directory=True)
            (nested / "loop").symlink_to(project_storage(home, two), target_is_directory=True)
        output = run_repl(command, ["/projects", "/projects open two", "/project", "/chat list", "/memory", "/skills list",
            "/projects rename one First", "/projects tint First mint", "/projects open First",
            "/project", "/chat list", "/memory", "/skills list", f'/projects open "{new}"', "/chat rename newly opened",
            "/projects open two", f'/projects del "{new}"'], cwd=one, env=clean_environment())
        assert "Opened project 'two'" in output, output
        assert "second project chat" in output, output
        assert "Opened project 'First'" in output, output
        assert "first project chat" in output, output
        assert "Tint:      mint" in output, output
        assert "Forgot 'new project'" in output, output
        assert "FIRST_PROJECT_MEMORY" in output and "SECOND_PROJECT_MEMORY" in output, output
        assert "first-project-skill" in output and "second-project-skill" in output, output
        assert "Disk" in output, output
        assert set((one / ".pmai/chats").glob("*.json")) == files_one
        assert set((project_storage(home, two) / "chats").glob("*.json")) == files_two
        assert any(json.loads(p.read_text())["title"] == "newly opened" for p in (new / ".pmai/chats").glob("*.json"))
        index = json.loads((home / "projects.json").read_text())
        assert {p["name"] or Path(p["workingDirectory"]).name for p in index["projects"]} == {"First", "two"}
        if os.name != "nt":
            def check_usage(listing, name, storage):
                row = re.search(r"^\s*\*?\s+\d+\s+" + name + r"\s+(\S+)", listing, re.MULTILINE)
                assert row, listing
                size = re.fullmatch(r"([\d.]+)([BKMGTPE])", row[1])
                assert size, row[0]
                scale = 1024 ** "BKMGTPE".index(size[2])
                actual = float(size[1]) * scale
                usage = subprocess.run(["du", "-sk", str(storage)], check=True,
                                       capture_output=True, text=True, timeout=25)
                expected = int(usage.stdout.split()[0]) * 1024
                assert abs(actual - expected) <= max(1024, scale * .051), (row[0], usage.stdout)

            check_usage(output, "two", project_storage(home, two))
            fallback = dict(index["projects"][0], id=str(uuid.uuid4()).upper(), name="fallback",
                            workingDirectory=str(root / "gone"))
            missing = dict(fallback, id=str(uuid.uuid4()).upper(), name="missing",
                           workingDirectory=str(root / "missing"))
            storage = home / "projects" / fallback["id"]
            storage.mkdir(parents=True)
            (storage / "payload").write_bytes(b"x" * 16384)
            index["projects"].extend([fallback, missing])
            (home / "projects.json").write_text(json.dumps(index))
            listing = subprocess.run(command + ["--projects"], cwd=one, env=clean_environment(),
                                     check=True, capture_output=True, text=True, timeout=25).stdout
            check_usage(listing, "First", one / ".pmai")
            check_usage(listing, "two", project_storage(home, two))
            check_usage(listing, "fallback", storage)
            assert re.search(r"^\s*\d+\s+missing\s+-\s", listing, re.MULTILINE), listing
            print("Project disk usage matches du, includes fallback storage, and handles missing storage: passed")
        print("/projects lists, switches chats and cwd, renames, colors, opens new directories, and forgets without deleting data: passed")
        verify_worktrees(command, home, root)
        verify_git_commit(binary, root)
        verify_git_pull(binary, root)
        verify_git_squash(command, root)
        verify_git_split(binary, root)
        verify_git_pr_create(command, root)


if __name__ == "__main__":
    run()
