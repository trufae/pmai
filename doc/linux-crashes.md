# Linux CPU compatibility and crashes

Linux x64 builds should run on baseline x86-64 CPUs, including the Intel
Celeron N4120. Keep the default CPU target; `-Osize` optimizes for size without
selecting the build host's instruction set. Do not add `-march=native`, AVX,
or x86-64-v3 requirements to portable builds. The N4120 supports SSE4.2 but
does not support AVX. Linux has a single fully static asset, published as both
`pmai-linux-x64.zip` and `pmai-linux-x64-musl.zip`; it needs no glibc or system
libraries, so the same binary is used on Alpine and on glibc distributions.

`Illegal instruction` / SIGILL alone does not identify a CPU mismatch.
Swift also deliberately traps for failed preconditions, force unwraps,
out-of-range numeric conversions, integer overflow, `try!` failures and
errors escaping a throwing entry point. On x86 these can end at `ud2`.
Such traps cannot be caught with `do/catch`: fix the operation that traps.

The CLI entry point is nonthrowing and catches setup errors. Both one-shot
requests and REPL turns already catch provider errors. Ordinary connection
failures and HTTP errors should be reported, with exit status 1 for a failed
one-shot turn, or a usable prompt in the REPL.

One concrete trap was an unchecked Double-to-Int conversion in
`JSONValue.intValue`, reachable from server-supplied token counts and tool
call indices. Values such as `1e100` are valid JSON but not representable as
Int. Conversion now returns nil, and invalid token usage throws a provider
error. Token-count addition is also checked before constructing usage.
This is a demonstrated code path, not a diagnosis of a particular crash
without its backtrace.

Tool arguments had separate unchecked conversions: the 1.7.8 musl release
also exits with SIGILL when a text tool call supplies `1e100` or `inf` as
`run_shell.timeout_seconds`, or `1e100` as `files_read_range.start_line`.
Normalization now converts integers exactly and keeps large finite numbers
as numbers. Invalid required integer arguments reach the usual tool validation;
numeric timeouts still use the Run tool's existing bounds. Context message
numbers retain their integer representation, and transcript log counts are
capped before conversion.

An in-range integer can also overflow later arithmetic: `files_read_range`
with `start_line: 9223372036854775807` and no `end_line` trapped while adding
199 before checking the file's line count. Bounds are now checked first.
GitHub and Mastodon tool counts also avoid round-tripping Int through Double,
which could round `Int.max` out of range before conversion back to Int.

Shell completion had another trap: Linux Foundation closes a monitored file
handle by synchronizing with its readability queue. Closing the handle from
that same queue can trip libdispatch's deadlock check. Concurrent process tests
also exposed a `Source finalized twice` trap in libdispatch during cleanup.
The runner now owns its read sources and closes each pipe in the source's
cancellation handler, after Dispatch stops monitoring it. Completion waits
for both readers to close. Bounded POSIX reads report errors instead of using
the nonthrowing `FileHandle.availableData`, which traps on a read failure.

Cancellation and timeout signal the shell's process group with SIGTERM, then
SIGKILL after two seconds, even if the shell has already exited. This covers
ordinary children and pipelines; a program that deliberately creates a new
session or process group is outside that group. The runner waits for the
escalation before reporting cancellation.

Run the release HTTP regressions (local mock server; no model credentials):

```sh
python3 test/linux-network-smoke.py "$(swift build --package-path MaiCore -c release --show-bin-path)/pmai"
# Fully static musl binary, SSE4.2 CPU model without AVX:
python3 test/linux-network-smoke.py --isa-only qemu-x86_64 -cpu Nehalem ./pmai
```

CI checks success, HTTP 401, disconnects, malformed responses, invalid token
usage, and numeric tool arguments with streaming enabled and disabled.
Tool calls cover text, XML, JSON and native protocols, including real shell
subprocesses, delayed pipe EOF after shell exit, and context-message lookup.
Malformed and non-object native arguments are rejected; quoted boolean flags
are normalized without discarding invalid values or unknown fields.
CI runs the full matrix directly and repeats the successful HTTP and native tool
cases under QEMU to exercise the linked runtime, networking and subprocess
paths on a CPU without AVX. Release CI runs the full matrix under QEMU.

For a remaining crash, retain the exact binary, Swift crash output and core
dump. With an unstripped build, inspect `bt` and `x/i $pc` in gdb. `ud2`
alongside `_assertionFailure` or `swift_errorInMain` suggests a deliberate
trap; an unsupported vector instruction suggests a CPU target or dependency
problem. Do not ignore SIGILL or disable Swift safety checks to hide it.

## CPU usage while waiting

The REPL updates its status on state changes. Its active spinner redraws one
cell every 200 ms and the elapsed time redraws the status row once per second.
Both stop when idle; neither re-renders the saved transcript or unchanged
thinking rows.

There is a separate Swift 6.4.0 FoundationNetworking issue while waiting for
HTTP responses: a 1.2 MB POST reproduced high CPU even in a standalone
`URLSession.shared.data(for:)` program without pmai. A small POST on a fresh
connection also reproduced it. Its libcurl
socket wrapper creates write-ready dispatch sources but does not remove them
when interest changes to read-only. The OpenAI-compatible and ChatGPT
subscription providers bypass that loop with `/usr/bin/curl` when available.
OpenAI-compatible providers can explicitly select URLSession with
`/set http.transport urlsession`. See the upstream
[`_SocketSources.createSources` implementation](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.0-RELEASE/Sources/FoundationNetworking/URLSession/libcurl/MultiHandle.swift).

The local-server regression checks model catalogs, deadlines, cancellation,
and terminal redraws without model credentials:

```sh
python3 test/repl-models-smoke.py ./pmai
```

Sources:
- [Intel N4120 specifications](https://www.intel.com/content/www/us/en/products/sku/197309/intel-celeron-processor-n4120-4m-cache-up-to-2-60-ghz/specifications.html)
- [Swift top-level error handling](https://github.com/swiftlang/swift/blob/main/stdlib/public/core/ErrorType.swift)
- [Swift fixed-width integer conversion](https://github.com/swiftlang/swift/blob/main/stdlib/public/core/IntegerTypes.swift.gyb)
- [Linux Foundation file handle cleanup](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.0-RELEASE/Sources/Foundation/FileHandle.swift)
