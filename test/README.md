# pmai tests and coding-workflow benchmark

## Deterministic suites

`make test-core` builds only MaiCore and its tests, without resolving UI, server,
or inference dependencies. `python3 test/run-tests.py chat` does the same for
the portable chat layer. Use `python3 test/run-tests.py voice` for offline voice
tests. Each focused suite uses a separate build directory. `make test-unit`
runs all module-owned Swift targets; shared parsing and document-indexing cases
run here instead of booting the iOS app. `make test` runs the iOS-specific suite.
Real speech playback tests require a working audio service and explicit opt-in:
set `PMAI_TEST_AUDIO_PLAYBACK=1` in Xcode's Test environment. They are skipped in default CI;
speech chunking, provider requests, cancellation, and errors remain covered offline.

`python3 test/run-tests.py http` builds the CLI/server test target without the
unrelated test graphs or MLX. `RemoteHostingTests` uses local fixtures to cover
the Mac hosting API: OpenAI responses, start/stop, pairing decisions, active
client tracking, revocation, and cancellation of pending approvals.

`python3 test/build-dependencies.py` checks the native and cross-build dependency
profiles without downloading packages. CI runs it on Linux to verify
that Forwiroh declares only its selected artifact and that disabling MLX omits
the full inference dependency graph. Build and test commands disable SwiftPM
prefetching so unused pins from another platform are not cloned.

`make test-cli` builds once and runs the small `platform` suite. Use
`TEST_ARGS="--skip-build"` to reuse a current binary. Select `TEST_PROFILE=smoke`
or `terminal` for broader CLI checks. `TEST_PROFILE=full` explicitly runs the
Swift suite, smoke and terminal scripts, and benchmark-accounting unit tests;
it excludes stress tests and external fixtures. PTY suites run serially by
default. The runner rejects unassigned smoke scripts.

To run just the affected scripts after a CLI build, use
`python3 test/run-tests.py smoke --skip-build --only repl-chat repl-history`.
Use script names without the `-smoke.py` suffix. The runner checks membership
in the selected profile and prints individual and total script times. For
independent, non-terminal fixtures use `--jobs 2` to overlap their work.

Choose tests by the user-visible failure they prevent. Idle CPU sampling,
terminal silence, redraw counts, and measured throughput ranges are not
correctness gates. Timing calculations use fixed timestamps in unit tests;
performance measurements belong in opt-in benchmarks. See the repository's
[testing rules](../AGENTS.md) for test selection and flaky-test maintenance.
The separate redraw/idle and wall-clock speed smoke checks have been removed.
Buffer/view integration tests retain visible resize and thinking coverage;
`ModelUsageTests` covers speed calculations with fixed timestamps.

The queue PTY smoke owns input, cancellation and approval shutdown in classic
mode. It synchronizes on chat requests and queue decisions, without model
catalog assumptions. Catalog loading and cancellation belong to the models
and startup suites; pure queue ordering is covered by `AgentInboxTests`.
The platform profile checks portable behavior. CI runs it and the shared CLI
and PTY checks on the shipped Linux musl x64 binary. Linux musl arm64 checks
startup, HTTP fetch and updating. Native Linux x64 runs the MaiCore unit suite
and checks the glibc source build and networking. Run the macOS updater, HTTP
and iOS checks [locally](../AGENTS.md#apple-builds-and-releases) while hosted
Apple runners are paused.
The 80-agent terminal stress test is opt-in via the CI workflow's
`terminal-stress` input, or `python3 test/run-tests.py stress`. It is excluded
from the `terminal` and `full` profiles.
The tool-context smoke uses piped input and checks provider requests and saved
history; `ToolResultContextTests` owns exact live context-size checks.

Two smoke scripts require separately built fixtures:
`python3 test/run-tests.py external --tailcat /path/to/tailcat --ghostty /path/to/ghostty-web`.
Buffer scrolling has an opt-in, offline PTY benchmark:
`python3 test/bench/terminal-scroll.py MaiCore/.build/debug/pmai --lines 200 --events 100`.
Use `--split horizontal --pane view` to scroll the view, `--split vertical`
to scroll the main pane in a side-by-side layout, or `--split vertical --drag`
to drag the divider. `--drag` also works with a horizontal split. Add
`--markdown` to include Markdown rendering.
Use the release binary for the same comparison, or increase both sizes to check
long transcripts and queued wheel bursts. It reports resident memory (RSS),
virtual address space (VSZ), transcript bytes, elapsed scrolling time,
terminal bytes, and process CPU time (including startup). `--mode classic`
also measures retention in the classic REPL. RSS is the physical-memory
comparison; VSZ includes address space that need not occupy RAM. Compare the
same fixture and build flags, for example `--lines 80000 --events 10` for an
8 MB transcript. These measurements have no CI pass/fail thresholds. Output is drained
without emulating a terminal, so these are application throughput measurements.
On macOS, `--sample /tmp/pmai-scroll.sample` captures stacks during scrolling;
measure timings separately because sampling adds overhead.

On 2026-11-10, replacing per-character terminal storage with style runs reduced
the following local measurements (`43d31561` versus the change, macOS 27.0.1
arm64, Swift 6.4, identical `make repl-build` debug settings). Each row is one
offline benchmark run per binary, with 10 scroll events and Markdown disabled.
The final 16 MB comparison ran after the builds completed:

| Transcript | RSS before | RSS after | Process CPU before | Process CPU after |
| --- | ---: | ---: | ---: | ---: |
| 8 MB / 80,000 lines | 536.69 MiB | 152.30 MiB | 13.42 s | 5.37 s |
| 16 MB / 160,000 lines | 1031.62 MiB | 263.55 MiB | 20.57 s | 7.64 s |

The buffer previously retained two Swift Strings per glyph, then cached wrapped
rows. Style runs retain contiguous text together; ordinary ASCII appends and
cache invalidations now happen per line. These figures measure transcript
loading and scrolling locally; Linux server RSS should be measured separately.

The iOS rendering components also have an opt-in macOS harness, compiled from
the same Swift sources used by the app:

```sh
swiftc -O PocketMai/Services/SyntaxHighlighter.swift PocketMai/Services/RenderCache.swift test/bench/ios-rendering.swift -o /tmp/pmai-ios-render
/usr/bin/time -l /tmp/pmai-ios-render highlight
/usr/bin/time -l /tmp/pmai-ios-render count-only
/usr/bin/time -l /tmp/pmai-ios-render bounded
```

On 2026-11-10 (macOS 27.0.1 arm64, Swift 6.4, `-O`), highlighting 294,912 bytes
with identical text and style runs used 0.92 s of CPU before the change
(`cc6e8c3b`'s `SyntaxHighlighter.swift`) and 0.21 s afterward. For a repeatable
baseline, extract that file with `git show` and compile it in place of the
current highlighter above.

The cache modes insert 384 growing snapshots starting at 250 KB. They compare
the former count-only policy with a 4 MiB estimated-cost budget using the same
cache implementation: peak RSS was 239.66 MiB versus 13.73 MiB, and accounted
retained cost was 184.56 MiB versus 3.87 MiB. The six app text-rendering caches
now have individual byte-cost budgets totaling 31 MiB; costs estimate text and
rendered storage rather than measuring heap allocations. These are component
stress measurements, not whole-app iOS memory figures or required CI checks.

Live-provider checks and coding benchmarks remain explicit commands below.
`python3 test/repl-history-smoke.py MaiCore/.build/debug/pmai` checks input
history listing, search, deletion, clearing, persistence, path overrides,
failed writes, and live Up/Down and Ctrl+R recall.
`python3 test/tool-calling-live.py --base-url URL --model MODEL` runs six
isolated tool tasks in streamed and buffered modes, checks actual artifacts,
and retains debug logs. See [the LFM2.5 investigation](lfm25-tool-calling.md)
for observed native/fallback failures and results.
`python3 test/vim-smoke.py MaiCore/.build/debug/pmai` checks the bundled Vim
installer from a detached binary and, when Vim is available, transforms selections
against a local provider. It covers updates, custom prompts, and uninstall.
`python3 test/repl-policy-smoke.py MaiCore/.build/debug/pmai` checks HTTP and
streaming policy rejections against a local fixture: no automatic retries,
retained diagnostics, and preserved chat history after the failed turn.
Every smoke script also remains independently runnable. `smoke.py` shares only
environment isolation, REPL response delimiters, PTY waits, and HTTP responses.

`python3 test/repl-startup-smoke.py MaiCore/.build/debug/pmai` reports time to
the first prompt and first local command in both terminal layouts. It verifies
that startup makes no model/voice catalog requests, stalled discovery leaves
commands usable, explicit voice listings populate completion, and input handoffs
do not scan skill files. Catalogs are fetched on the first relevant Tab request;
press Tab again after discovery finishes to use the results.

To compare startup before and after a change, build both revisions with the
same toolchain and flags, then run
`python3 test/bench/startup.py BEFORE AFTER --runs 15 --output /tmp/startup.json`.
It measures process launch to the first prompt and first local command reply in
both layouts, with zero and 300 skills. Two warmups per binary precede 15
alternating samples; the printed values are medians and the JSON retains every
sample. Fixtures use the offline provider and command voice backends, so no
network or native audio initialization is involved. These are warm filesystem
measurements; terminal rendering and cold OS cache costs are not measured.
For phase timings within one binary, including Android/Termux, use
`PMAI_STARTUP_TIMING=1 pmai`; see the [startup diagnostics](../doc/build.md#startup-diagnostics)
in the build guide.

Measured on 2026-10-29, comparing `d6b3cbd` with the startup changes on macOS 27
arm64 using Swift 6.4. Both binaries used debug builds, `PMAI_NO_MLX=1`, the
native build system, and identical dependency revisions. The benchmark above
produced these medians across 15 alternating samples after two warmups:

| Layout | Skills | Prompt before | Prompt after | First reply before | First reply after |
| --- | ---: | ---: | ---: | ---: | ---: |
| classic | 0 | 44.8 ms | 42.8 ms | 47.8 ms | 45.8 ms |
| classic | 300 | 91.4 ms | 70.4 ms | 94.8 ms | 73.7 ms |
| buffer | 0 | 45.6 ms | 44.1 ms | 49.0 ms | 47.6 ms |
| buffer | 300 | 91.3 ms | 69.6 ms | 95.4 ms | 73.0 ms |

Android timings still need measurement on a device. The diagnostic environment
variable starts its clock at `main`; the external benchmark also includes
process creation and loading before `main`.

`python3 test/repl-modal-smoke.py MaiCore/.build/debug/pmai` exercises approvals
arriving during typing, history search, and heredoc input. It checks immediate
prompt/status updates, answer validation, JSON editing, cancellation, draft and
cursor restoration, and exclusion of modal replies from input history.

`python3 test/repl-reset-smoke.py MaiCore/.build/debug/pmai` changes settings
across every `/set` group, verifies reset/cancel confirmation and Ctrl+C in both
terminal layouts, stops active voice, and checks stock defaults after restart.

Sample coding tasks that pmai should solve, plus a harness that records every
model call so the runs can be studied for wasted turns and tokens.

For repeated baseline/candidate comparisons, held-out cases, full evidence
bundles, and resumable experiments, see [harness refinement](../doc/harness-refinement.md).
Preview the included example without model calls:

    python3 test/bench/refine.py --spec test/bench/examples/context.json --output test/results/context-study --dry-run

Session persistence regression checks use temporary projects and configurations:

    make repl-build
    python3 test/repl-defaults-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-resume-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-fork-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-chat-smoke.py MaiCore/.build/debug/pmai
    python3 test/projects-repl-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-indexes-smoke.py MaiCore/.build/debug/pmai
    python3 test/remote-repl-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-resume-state-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-resume-routing-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-export-smoke.py MaiCore/.build/debug/pmai
    python3 test/provider-routing-smoke.py MaiCore/.build/debug/pmai

Interactive `run_shell` handoffs have a terminal regression check:

    python3 test/repl-interactive-run-smoke.py MaiCore/.build/debug/pmai

It edits a file in Vim, preserves a partially typed prompt, checks terminal
input and output stay out of model results, and exercises Ctrl+C, explicit
timeouts, working directories, arguments, one-shot runs, and piped-session
errors. It uses a local fixture provider and requires Vim on `PATH`.

Voice settings and controls have two hardware-free terminal checks:

    python3 test/repl-voice-settings-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-voice-smoke.py MaiCore/.build/debug/pmai

The settings check covers every persisted key, rejected values without config
changes, JSON commands and resets, Tab completion, off-state controls, active
versus saved settings, empty transcription, and recorder failure diagnostics.
The streaming check covers capture, concurrent typed turns, speech playback,
and send/discard controls using fixture audio programs and a loopback provider.

Files sandbox policy commands and required prompts have their own check:

    python3 test/repl-path-smoke.py MaiCore/.build/debug/pmai

It covers `/path` grants, denials, repeated asks in yolo mode, unattended
rejection, fixed and changing workspaces, quoted paths, model command limits,
tool reconfiguration, startup ask defaults for sensitive and hidden paths,
saved rules across restarts, and the hint printed when prompt paths are granted.

The defaults check starts with a clean user home and verifies saved model,
provider, and settings across restarts and projects, precedence over stale
environment variables, and temporary command-line overrides.
The state check covers provider/task snapshots, removed definitions, chat
switching, and saved subagent trees. It also checks `/job`,
`/agent list`, compatibility aliases, transcript
inspection, and durable clearing. The defaults check covers definition aliases
and job command help and usage errors. The routing check starts a local mock HTTP
provider and verifies actual requests, credential rotation, one-shot history,
and recovery after terminating a process during nested work.
The provider check verifies qualified bootstrap environment/flag models against a local
HTTP server, URL and credential precedence, provider editor changes, and
renaming connections with task references and chat resume.
The suspend check also exercises provider editing through a job-controlling
shell: readable validation errors, field-specific repair hints, Enter before
retry, retained drafts, cancellation, normal child signals, and repeated
Ctrl+Z/`fg` with a fixture editor and real Vim when installed.

Native provider checks cover URL-free setup, defaults, persistence, renaming,
and isolation from remote URL/key settings, without downloading model data:

    python3 test/repl-local-providers-smoke.py MaiCore/.build/debug/pmai
    swift test --package-path MaiCore --filter LocalProviderTests

The installer and updater share one release fixture in
`python3 test/update-smoke.py MaiCore/.build/debug/pmai`. On macOS it checks
installation both with and without the MLX resource.

The shared Swift tests also check tool-result preservation, model/hardware
validation, and serialization of failing MLX loads. The iOS Apple conversation
and MLX provider/cache tests verify the app's adapters and explicit-download policy.
The installer check uses checksummed local archives to verify installation with
and without the colocated MLX resource.
On a supported Mac, exercise actual native inference from an isolated working
directory with:

    python3 test/repl-local-providers-live.py MaiCore/.build/debug/pmai --provider apple
    python3 test/repl-local-providers-live.py MaiCore/.build/debug/pmai --provider apple --default-tools
    python3 test/repl-local-providers-live.py MaiCore/.build/debug/pmai --provider mlx

The MLX live check downloads `mlx-community/LFM2-350M-MLX` into
`/tmp/pmai-local-provider-models` by default; `--model` and `--cache` override it.
Add `--stream` to check streaming output. The Apple check requires Apple
Intelligence enabled and its model ready.
`--default-tools` retains the main agent's default instructions and tool catalog
to check their input cost; the minimal check disables tools entirely.

Verification on 2026-10-06 passed native Apple and MLX inference in both streaming
and non-streaming modes on macOS, the CLI setup and installer checks, 543 shared
Swift tests, and 17 selected iOS simulator provider tests. CLI and iOS builds
passed, as did a separate `MaiLocalProviders` build with `PMAI_NO_MLX=1`.

Skill/context regressions use a local fixture provider that deliberately returns
an incomplete smart brief, so instruction preservation is checked independently
of the model's summarization quality:

    python3 test/repl-skills-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-smart-context-smoke.py MaiCore/.build/debug/pmai
    python3 test/repl-tool-context-smoke.py MaiCore/.build/debug/pmai

The skill smoke checks eight representative protocol/context/proxy combinations.
The runtime suite owns all 32 combinations of native, JSON, XML, and text calls,
tool-proxy settings, and `cache`, `size`, `smart`, and `tools` modes. The CLI smoke
checks exact instructions and task arguments after later tool calls, `$NAME`,
`/skills prompt`, and disabling a single skill while keeping the others enabled.
Swift tests additionally cover tool proxies, long
skills, duplicate loads, preserved catalog schemas, automatic/manual compaction
and context edits with mixed tool exchanges, legacy system-role summaries,
failed loads, and invocation disabled by an edited file.

To exercise a real model and retain requests, transcripts, and checked output files:

    python3 test/repl-skills-live.py MaiCore/.build/debug/pmai \
      --upstream http://192.168.1.60:8000/v1 --model ornith \
      --results /tmp/pmai-skills-live

The live runner tests four context modes and four invocation paths. Add
`--protocols native json` for both calling protocols, `--long-skill` for instructions
larger than the tool-summary threshold, or `--compact-tokens 500` to exercise
automatic compaction. Each isolated case checks loading, exact file contents,
reading the output back, exact final-answer text, and whether full skill instructions
reach the conversation model. Provider failures stop the run and keep the logs.

Verification on 2026-10-05 used `ornith` at the endpoint above. Before the fix,
smart-mode tool and `$NAME` runs completed the stamp task, but forwarded only
summaries of the skill: none of their conversation requests contained its full
instructions. A long-skill `tools` run forwarded the instructions once and then
summarized them. The deterministic regressions reproduced the instruction loss
and the single-skill disable bug, then passed after the fixes.
The full Swift suite passed 508 tests, and the CLI skill matrix passed 36 cases.
The existing smart-context and tool-context CLI smoke checks also passed.
Post-fix Ornith requests included the full instructions, but the server returned
an EngineCore HTTP 500 error and stopped accepting connections before the first
task finished. The complete post-fix live matrix remains unverified.

## Layout

- `cases/<NN-name>/` — one workflow each: `prompt.txt` (the user message),
  `fixture/` (the project files), optional `setup.sh` (runs in the working
  directory before pmai, e.g. `git init`), optional `check.sh` (exit 0 when the
  task was solved; gets `FIXTURE`, `STDOUT`, `WORK` in the environment).
- `bench/proxy.py` — logging forward proxy for OpenAI-compatible endpoints.
  Every request body and the assembled response (streamed or not) become one
  JSON line: messages, tool schemas, tool calls, usage, timings.
- `bench/run.py` — runs the cases through pmai behind the proxy.
- `bench/clients.py` — runs the same cases through opencode 2, Codex, or Claude Code.
- `bench/analyze.py` — summary table and per-call timelines of a run.
- `results/<run-id>/<case>/` — `work/` (the directory after the run),
  `proxy.jsonl`, `stdout.txt`, `stderr.txt`, `meta.json`, `pmai.json`.

## Running

The buffer-mode check covers Page Up/Down and mouse-wheel navigation during
streamed output, a fixed multiline draft, resize reflow, persisted mode changes,
editor handoffs, and restoration of the terminal screen, mouse, and raw modes:

    python3 test/repl-buffer-smoke.py MaiCore/.build/debug/pmai

The view check covers the buffer-only `/view` split, empty-prompt Tab focus,
read-only input, independent scrolling, live thinking/tools/applied diffs,
background agent conversations, short-terminal resize, and saved content.
It also checks dragging the separator with SGR and legacy mouse packets,
preserving drafts and focus, size bounds, release, and mouse-mode cleanup. Space
switches split layouts and Enter toggles fullscreen; focused `/` search checks
highlight colors, first-hit scrolling, cancellation, and `ui.highlight` persistence.

    python3 test/repl-view-smoke.py MaiCore/.build/debug/pmai

The reflow regression also runs those terminal bytes through Ghostty's headless
engine. It checks that resizing leaves exactly one status row, no footer fragments
in scrollback, and the complete transcript. Install the optional test engine in
a temporary directory, then pass its package path:

    npm install --prefix /tmp/pmai-terminal-tests --ignore-scripts ghostty-web@0.4.0
    python3 test/repl-reflow-smoke.py MaiCore/.build/debug/pmai /tmp/pmai-terminal-tests/node_modules/ghostty-web

The recap integration smoke test uses a local mock provider and isolated chat
state to check model routing, prompt edits, and history preservation:

    python3 test/repl-recap-smoke.py MaiCore/.build/debug/pmai

The small-context smoke test compacts a saved chat larger than a hard 32k
provider window, checks `/set ctx.window` persistence, and verifies that a
failure partway through chunking preserves the original history:

    python3 test/repl-small-context-smoke.py MaiCore/.build/debug/pmai

The smart-context smoke test checks `ctx.strategy=smart`, skipped reductions for
small tasks, compact-model routing for large history, prompt editing, and saved
history across resumed turns:

    python3 test/repl-smart-context-smoke.py MaiCore/.build/debug/pmai

The tool-context smoke test checks result-only summaries, saved full output,
and live status growth and reduction through a tool loop in a real PTY:

    python3 test/repl-tool-context-smoke.py MaiCore/.build/debug/pmai

The endpoint and key come from `UPSTREAM` / `UPSTREAM_KEY`, or from
`env-ollamacloud.sh` at the repository root. pmai must be built first:

    (cd MaiCore && swift build --product pmai)
    python3 test/bench/run.py                       # native tools, inline
    python3 test/bench/run.py --strategy text       # text / xml / json protocols
    python3 test/bench/run.py --variant proxy       # list-tools / call-tool
    python3 test/bench/run.py --variant subagent    # toolDelegation: subagent
    python3 test/bench/run.py --model gpt-oss:120b 02-fix-failing-test
    python3 test/bench/analyze.py test/results/<run-id>
    python3 test/bench/analyze.py test/results/<run-id> --detail 04-rename-symbol

Each run isolates `PMAI_HOME`, the chat state and the config, and unsets the
`PMAI_*` variables so the shell's provider never leaks in. The agent uses the
default instructions from MaiCore
and the `files`, `run` and `todo` groups; `--system FILE` replaces the
instructions to compare prompts.

To compare installed opencode 2 using its built-in build agent, native tools,
isolated configuration/state, and the same logging proxy and fixture checks:

    python3 test/bench/clients.py --client opencode --model qwen38 \
      --upstream http://192.168.1.60:8000/v1 \
      --run-id opencode2-qwen38 --timeout 180 \
      02-fix-failing-test 11-multi-step
    python3 test/bench/analyze.py test/results/opencode2-qwen38

The opencode runner uses a private server, caps the build agent at 40 steps,
and disables delegation and interactive questions. It clears inherited
directory hints and sends the prompt through stdin, because the CLI prefers
`PWD` over its process working directory and quotes positional message arguments.
Existing run directories are never overwritten. Provider configuration follows
the [opencode 2 provider schema](https://opencode.ai/v2/docs/providers).

The same runner supports Codex and Claude Code against a server exposing native
Responses and Anthropic Messages endpoints:

    python3 test/bench/clients.py --client codex --model qwen38 \
      --upstream http://192.168.1.60:8000/v1 --run-id codex-qwen38 \
      02-fix-failing-test 11-multi-step
    python3 test/bench/clients.py --client claude --model qwen38 --effort xhigh \
      --upstream http://192.168.1.60:8000/v1 --run-id claude-qwen38 \
      02-fix-failing-test 11-multi-step

Codex ignores user configuration/rules, disables local skills, plugins and
delegation, and uses an ephemeral session with the workspace-write sandbox.
Its normal home location is preserved. Claude uses safe mode, isolated state,
explicit file/shell tools and disabled skills/MCP configuration. `--bare` is an
optional Claude variant with a much smaller prompt and tool set. Neither client
receives a replacement system prompt. The proxy forwards each API unchanged;
only the recorded response and offline history analysis are normalized.
Catalog and token-count requests are retained in logs but excluded from model
generation counts. Input-token totals include cache reads once, not twice.

The local Qwen server rejects Claude's default `high` effort. `--effort xhigh`
selects the server's supported default explicitly; other clients leave it unset.
Provider setup follows the [Codex custom-provider documentation](https://learn.chatgpt.com/docs/config-file/config-advanced#custom-model-providers)
and [Claude gateway configuration](https://code.claude.com/docs/en/llm-gateway-connect).
Offline accounting checks run with:

    python3 -m unittest discover -s test/bench -p 'test_*.py'

## Cases

| case | workflow | tools it should need |
|---|---|---|
| 01-explain | explain a small package, list public symbols | list/read or grep |
| 02-fix-failing-test | run unit tests, fix two arithmetic bugs | run, read, patch |
| 03-add-flag | add `--json` to an argparse script and document it | read, patch ×2 |
| 04-rename-symbol | rename a function across code, tests, docs | grep, patch ×6, run |
| 05-write-tests | write a unittest file for a module, run it | read, write, run |
| 06-c-build-fix | make fails: missing includes and an unused variable | run, read, patch |
| 07-find-usage | where is a function defined and called | grep |
| 08-commit-message | describe uncommitted changes, do not commit | run (git) |
| 09-loc-stats | lines per extension as a table | run |
| 10-readme | write a README for a JS package | read ×3, write |
| 11-multi-step | three edits in one file, then verify | read, patch ×3, run |
| 12-config-edit | change one key, add one key in a JSON file | read, patch |
| 13-big-log | count and rank errors in a 4000-line log | run (grep/sort), never a full read |

The findings and the todo list live in `PLAN.md` next to this file.

## Qwen38 prompt smoke comparison, 2026-10-01

Two fixtures (`02-fix-failing-test`, `11-multi-step`) were run once each against
the user's vLLM `qwen38` endpoint, with native tools, inline execution, and cache
context. Both runs used the updated runtime. Only the system prompt changed:
the earlier one-sentence prompt versus `SystemPrompt.defaultInstructions`.

| Combined result | Earlier prompt | New default |
|---|---:|---:|
| Fixture checks passed | 2/2 | 2/2 |
| Model calls | 9 | 10 |
| Tool calls | 13 | 10 |
| Input tokens, summed across calls | 35.6k | 39.9k |
| Completion tokens | 2,005 | 1,213 |
| Elapsed time | 72.7s | 48.3s |

The shorter completions and fewer tool calls suggest better focus on these
fixtures; the extra model turn increased input tokens. This is a smoke check,
not a statistically reliable performance comparison or a test of long-context
compaction. Logs from this local run are in
`test/results/20261001-qwen38-{old,new}-prompt/` (ignored by Git).

The implementation was informed by opencode's recent-tail compaction,
malformed-call feedback, and repetition guards in `src/session/compaction.ts`,
`src/session/llm.ts`, and `src/session/processor.ts` under the local
`opencode/packages/opencode` checkout. MaiCore keeps its existing configurable
tool protocols and context modes; the changes share their runtime policy.

## Qwen38 opencode 2 and old/new pmai comparison, 2026-10-01

The same two prompts and fixture checks were run with installed opencode
**v2.0.21** and a freshly built pre-change pmai from **fe1e310**. The new-pmai
measurements above are reused, so each client has one measured run per fixture.
The old binary uses its original one-sentence instructions explicitly via
`--system`; the new binary uses `SystemPrompt.defaultInstructions`. This is an
actual old/new runtime comparison, separate from the prompt-only control above.

All used `qwen38` at `http://192.168.1.60:8000/v1`, native tool calling,
no subagents, fresh fixture copies and configuration, and a 180-second timeout.
pmai used inline execution with cache context and its files/run/todo tools;
opencode used its built-in build agent and tools. Both had a 40-model-turn cap;
pmai also had a 40-tool-call cap. No run approached these limits.
The clients retained their prompts and tool schemas. Neither request specified
temperature or a seed; opencode specified a 32,768-token completion limit,
while pmai left the limit to the server. Every recorded request succeeded.

| Task | Client | Check | Model calls | Tool calls | Input tokens (sum) | Completion tokens | Time |
|---|---|---|---:|---:|---:|---:|---:|
| Fix failing tests | opencode 2.0.21 | PASS | 6 | 7 | 28,858 | 1,381 | 40.3s |
| Fix failing tests | Old pmai, fe1e310 | PASS | 6 | 7 | 24,464 | 1,166 | 35.0s |
| Fix failing tests | New pmai | PASS | 6 | 7 | 25,233 | 588 | 25.3s |
| Three edits and verify | opencode 2.0.21 | PASS | 4 | 6 | 19,084 | 2,334 | 74.4s |
| Three edits and verify | Old pmai, fe1e310 | PASS | 4 | 3 | 15,617 | 1,653 | 61.0s |
| Three edits and verify | New pmai | PASS | 4 | 3 | 14,634 | 625 | 23.0s |

| Combined result | opencode 2.0.21 | Old pmai | New pmai |
|---|---:|---:|---:|
| Fixture checks passed | 2/2 | 2/2 | 2/2 |
| Model calls | 10 | 10 | 10 |
| Tool calls | 13 | 10 | 10 |
| Input tokens, summed across calls | 47,942 | 40,081 | 39,867 |
| Completion tokens, including reasoning | 3,715 | 2,819 | 1,213 |
| Elapsed time | 114.7s | 96.0s | 48.3s |

For completeness, the earlier **new runtime with old prompt** control passed
both tasks: failing-tests used 5 model calls, 8 tools, 20,634 input tokens,
954 completion tokens, and 33.8s; multi-step used 4 calls, 5 tools, 15,005
input tokens, 1,051 completion tokens, and 38.9s. These are the earlier
35.6k-input/72.7s figures, not the old-binary results.

Counts and tokens come from the same unmodified forwarding proxy and analyzer.
Input tokens sum all requests, including repeated context; completion tokens
include reasoning. Tool calls count model-emitted native calls, not subprocesses.
Elapsed time includes CLI startup, tool execution and model generation, excluding
the post-run checker. The failing-test check also verifies the tests were not
modified. There were no tool errors. Exact repeated calls in these runs were
verification (rerunning tests or rereading the changed file), not stuck loops.

In the failing-test request, opencode's full system message was 6,451 characters
(including environment and Code Mode catalog), versus 1,002 for new pmai and
51 for old pmai. Its serialized tool schemas were smaller: 7,485 versus 11,346
characters. Prompt length alone therefore does not explain total input tokens.
New pmai generated less output in these runs. One sample per small fixture
cannot establish a reliable speedup, general completion rate, or improvement
in long-context management; no fixture triggered compaction.

Raw requests, responses, checks and modified fixtures are under these ignored
local result directories:

- `test/results/20261001-opencode2-qwen38-isolated/`
- `test/results/20261001-qwen38-old-runtime/` (includes binary provenance/hash)
- `test/results/20261001-qwen38-new-prompt/`
- `test/results/20261001-qwen38-old-prompt/` (prompt-only control)

Two setup attempts are retained as diagnostics and excluded from the comparison:
`20261001-opencode2-qwen38` rejected the provider configuration before any model
request; `20261001-opencode2-qwen38-native` inherited the parent `PWD`, selected
the repository instead of the fixture, and was stopped. The successful runner
fixes both setup issues and its captured requests confirm exact user prompts
and fixture working directories.

## Codex and Claude Code extension, 2026-10-01

Both installed clients were tested on the same two fixtures, prompts and Qwen38
server, using native Responses (Codex) and Messages (Claude) APIs. These are
**Qwen38-driven CLI benchmarks**, not measurements of OpenAI or Anthropic models.
The earlier pmai and opencode measurements are reused unchanged.

| Client | Passed | Model calls | Tool calls | Input tokens (sum) | Completion tokens | Time |
|---|---:|---:|---:|---:|---:|---:|
| opencode 2.0.21 | 2/2 | 10 | 13 | 47,942 | 3,715 | 114.7s |
| Old pmai (fe1e310) | 2/2 | 10 | 10 | 40,081 | 2,819 | 96.0s |
| New pmai | 2/2 | 10 | 10 | 39,867 | 1,213 | 48.3s |
| Codex 0.159.3 | 2/2 | 12 | 12 | 99,006 | 6,147 | 207.6s |
| Claude Code 2.1.283 | 2/2 | 11 | 11 | 58,385 | 2,794 | 94.1s |

| Task | Client | Check | Model calls | Tool calls | Input tokens (sum) | Completion tokens | Time |
|---|---|---|---:|---:|---:|---:|---:|
| 02-fix-failing-test | Codex 0.159.3 | PASS | 7 | 8 | 56,907 | 1,570 | 51.8s |
| 11-multi-step | Codex 0.159.3 | PASS | 5 | 4 | 42,099 | 4,577 | 155.8s |
| 02-fix-failing-test | Claude Code 2.1.283 | PASS | 5 | 6 | 27,037 | 1,082 | 35.5s |
| 11-multi-step | Claude Code 2.1.283 | PASS | 6 | 5 | 31,348 | 1,712 | 58.6s |

Codex used its built-in prompt with local skills disabled. Claude used its
regular built-in prompt in safe mode with six file/shell tools, no custom
instructions, and `xhigh` effort. All runs finished within the same 180-second
limit. Claude had a 40-turn cap; Codex was bounded by wall time. No subagents
were used. Proxy totals agree exactly with each client's final usage event.
Claude marks the intentionally failing initial unit-test command as a tool
error; the final tests pass and their source remains unchanged.

Codex's multi-step run spent 129.1s in one model request, producing 3,906 output
tokens, including 3,712 reasoning tokens. This single long generation dominates
its result. These are single samples, without fixed seeds or controlled cache
warmup, and do not establish a general ranking or isolate the cause of the
latency differences. No compaction was triggered.

Additional completed variants are retained, rather than selected into the main
table based on speed:

| Task | Variant | Check | Model calls | Tool calls | Input tokens (sum) | Completion tokens | Time |
|---|---|---|---:|---:|---:|---:|---:|
| 02-fix-failing-test | Codex with local skill catalog | PASS | 6 | 5 | 50,077 | 1,261 | 42.0s |
| 11-multi-step | Codex with local skill catalog | PASS | 4 | 3 | 31,454 | 1,212 | 40.1s |
| 02-fix-failing-test | Claude Code --bare, xhigh | PASS | 5 | 6 | 12,496 | 1,109 | 32.8s |
| 11-multi-step | Claude Code --bare, xhigh | PASS | 7 | 6 | 18,216 | 1,838 | 53.3s |

The initial Codex run still included the machine's skill catalog despite
ignoring user configuration. Its combined result was 81,531 input tokens,
2,473 completion tokens and 82.1s. Explicitly disabling those skills produced
the clean run in the main table; the samples cannot attribute the timing change
to that setting. Claude's `--bare` variant used only Bash/Edit/Read and a much
shorter prompt; it totaled 30,712 input tokens, 2,947 completion tokens and 86.1s.

The initial Claude default-effort attempt returned HTTP 400 for each fixture:
`Unexpected reasoning effort high. Supported types are xhigh (default), medium,
and low.` Both attempts generated zero tokens and changed no fixture files;
they are compatibility failures, excluded from task-performance totals.
Codex also logged model-catalog decoding warnings for `/v1/models`; its actual
Responses requests all succeeded. Catalog requests are not counted as model
turns. The two tiny endpoint probes were connectivity checks, not fixture runs.

Raw logs and checks are in these ignored directories:

- `test/results/20261001-codex-qwen38-clean/` — main Codex results
- `test/results/20261001-claude-qwen38-full/` — main Claude results
- `test/results/20261001-codex-qwen38/` — local skill catalog present
- `test/results/20261001-claude-qwen38-xhigh/` — minimal `--bare` variant
- `test/results/20261001-claude-qwen38/` — rejected default effort

`python3 test/repl-tool-policy-smoke.py MaiCore/.build/debug/pmai` verifies the
hybrid default, mixed GitHub members, MCP server/member overrides with custom
prefixes, skill inheritance, persistent counters, automatic promotion, and
manual/automatic settings through the actual CLI against local fixtures.

`python3 test/repl-redact-smoke.py MaiCore/.build/debug/pmai` checks `/edit
redact`, `on|off|warn`, restart persistence, restored tool paths, filtered tool
results, and locally readable compaction summaries against a loopback provider.
It uses a temporary pmai home and stops enabled startup on invalid rules.

`python3 test/repl-btw-smoke.py MaiCore/.build/debug/pmai` holds a streaming
chat request open while multiple side questions finish out of order. It also
checks queue routing, cancellation, exit, transcript isolation, and piped input.
The iOS `BTWTests` exercise the app's provider path while a main reply runs,
including independent cancellation and fresh context.

`python3 test/repl-goal-smoke.py MaiCore/.build/debug/pmai` checks bounded
goal reviews, saved state across restart, resume, completion, clearing and
disabled tools against a local deterministic provider. Core tests cover worker
handoffs, evidence requirements, queued steering and turn limits.

`python3 test/forwiroh-remote-smoke.py /path/to/pmai` checks device and ACP
approval, service restrictions, remote chat, reconnect, and device revocation
using the prebuilt Forwiroh SDK. Run it directly when network access for real
device discovery and relay connections is available.
