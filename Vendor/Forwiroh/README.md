# Embedding Forwiroh with SwiftPM

`import Forwiroh` embeds the same networking core as the CLI. The package includes
the Swift API and precompiled Rust libraries: consuming it does not run Cargo,
generate bindings, start a daemon, or require a bridging header. Swift 6.2 or newer
is required (pmai's Android toolchain is already newer).

Pass `requireHybrid: true` to `Forwiroh.open` to require hybrid peer key
exchange. `Status.requireHybrid` reports the active setting. Connected peers
expose `keyExchangeGroup`, `handshakeMicroseconds` and `rttMicroseconds`.
These fields are optional for older snapshots and disconnected peers.

## Use from pmai

Download `Forwiroh-<version>-swiftpm.zip` from
[GitHub Releases](https://github.com/trufae/forwiroh/releases) and unpack it into
a stable directory. In
`pmai/MaiCore/Package.swift`, add the package and the product to the target that
will own the networking endpoint:

```swift
dependencies: [
    .package(path: "../../forwiroh"), // or the unpacked release's Forwiroh directory
],
targets: [
    .target(name: "YourTarget", dependencies: [
        .product(name: "Forwiroh", package: "forwiroh"),
    ]),
]
```

The sibling checkout works once its maintainer has populated `Artifacts/` using
the commands below. Binaries are generated output, not committed to the Rust
source tree. A fresh source checkout alone is not a binary distribution. The full
release ZIP contains everything SwiftPM needs, including offline builds.

```swift
import Foundation
import Forwiroh

let state = URL.applicationSupportDirectory.appendingPathComponent("pmai/Forwiroh")
let node = try await Forwiroh.open(stateDirectory: state, name: "pmai")
let status = try await node.status()
print(status.id, status.peers)

// Pair once: show this URI/QR and explicitly approve the requesting peer.
let invitation = try await node.invite()
let qr = try Forwiroh.qrCode(invitation.uri)
// The other device calls pair(invitation:device:).
// Inspect pendingPairings(), then approve(id:accept:) on this device.

// After pairing, expose a remote service on this device's loopback interface.
let tunnel = try await node.forward(peer: "home", listen: "127.0.0.1:2222",
                                    service: "127.0.0.1:22")
// pmai can now connect to localhost:2222 using its ordinary networking APIs.
try await node.stopTunnel(id: tunnel)
await node.close()
```

Keep the endpoint in a long-lived owner. Opening, commands, packets, and shutdown
run on worker threads. Commands can run concurrently, including pairing and its
approval/cancellation. Always `await close()` before reusing its state directory;
deinitialization also closes the endpoint, but can block the releasing thread.
Each concurrent close waits for all readers and commands before freeing Rust.
Cancelling a Swift task does not cancel a core operation: use `cancelPair()`,
`stopTunnel(id:)`, `stopVPN(id:)`, or `close()`.

`events` is a single-consumer `AsyncStream<CoreEvent>`. It buffers the newest 128
events; a `resync` event means refresh `status()` and `pendingPairings()`. Cancelling
observation does not close the endpoint. Avoid making an indefinitely running
event task the sole owner of the endpoint; close it when your feature stops.

A forward ID means the local listener was created. Each accepted TCP socket
emits `tunnel_ready` after the remote destination connects, or `tunnel_error`
when setup or forwarding fails. Forward events provide `peer` and `tunnel`;
failures also carry `stage`, `error`, and `retryable`. Before stopping the
tunnel, query the last failure with
`command(["op": .string("tunnel_failure"), "id": .string(tunnel)])`. This
returns the error event or JSON null and works even when local socket closure
arrives ahead of the event. A listener may serve multiple sockets, so use a
separate tunnel per socket if the caller needs unambiguous failure attribution.

Typed methods cover invitations, pairing approval/rejection/cancellation, peers,
policies, forwards, reverse forwards, SOCKS, VPN sessions and packets. `command`
accepts a Sendable `[String: JSONValue]` for protocol extensions. Core errors throw
`ForwirohError`; arrays and null responses retain their original JSON shape.
Its optional `code` identifies command failures without parsing `message`.
Older cores can omit codes, and unknown future code strings are preserved.
See [command errors](control-api.md) for the response format and supported codes.

## Platform coverage

| Platform | Release binary | Minimum |
| --- | --- | --- |
| macOS | Universal arm64 / x86_64 XCFramework slice | macOS 14 |
| iOS | arm64 device; arm64 / x86_64 simulator slices | iOS 17 |
| Linux | arm64 / x86_64 glibc and musl static archives | glibc 2.39 or musl |
| Android | arm64-v8a / x86_64 static archives | API 28 |
| Windows | arm64 / amd64 MSVC static libraries | Windows 10/11; Swift 6.4 |

Apple uses XCFrameworks. Linux, Android, and Windows use SwiftPM's
[static library artifact bundles (SE-0482)](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0482-swiftpm-static-library-binary-target-non-apple-platforms.md).
Their archives link into the consuming executable/shared library; no extra
`libforwiroh.so` needs packaging or a runtime search path. Use SwiftPM's native
build system when cross-compiling Android. Android variant metadata includes
API-level triples 28 through 40 (pmai currently selects `android28`).

Windows embeds `forwiroh.lib` into the host executable; no Forwiroh DLL is needed.
The SDK uses the shared MSVC C runtime to match Swift. The host must provide the
Swift and Visual C++ runtime DLLs as usual.

Mobile callers supply `identity: Data` containing a stable 32-byte seed stored in
their Keychain/Keystore. The core does not write external identities to disk.
macOS/Linux/Windows can omit it to use the core's owner-only identity file. The caller
chooses a writable, app-specific state directory. An app and its VPN extension
cannot own the same directory simultaneously.

### Android initialization

Before `open`, call `Forwiroh.initializeAndroid(environment:application:)` on a
JNI thread with its current `JNIEnv*` and Application `jobject`. This uses the
existing Rust JNI initialization, retains the Application, and installs Android's
certificate verifier. The host must check/propagate any pending JNI exception;
do not continue to `open` after initialization failed. Swift JNI libraries can
pass their existing raw references; no new Swift wrapper generation is needed.

The host Gradle build also needs the verifier's Java component. For the current
Cargo.lock it is `0.2.0`:

```groovy
// settings.gradle, dependencyResolutionManagement.repositories
maven { url 'https://raw.githubusercontent.com/rustls/rustls-platform-verifier/maven-archive/android-release-support/maven/' }

// app/build.gradle, dependencies
implementation 'org.rustls:rustls-platform-verifier:0.2.0'
implementation 'org.jetbrains.kotlin:kotlin-stdlib:2.1.0'
```

Keep that version synchronized with `rustls-platform-verifier-android` in
Cargo.lock when updating the core. If the host app enables R8/ProGuard, preserve
the classes called through JNI in the app's shrinker rules:

```proguard
-keep class org.rustls.platformverifier.** { *; }
```

The app needs the INTERNET permission. For
16-KiB Android devices, link the final host `.so` with
`-Wl,-z,max-page-size=16384`; static archives do not have load-segment alignment.

VPN still requires the host's NetworkExtension or VpnService integration and
entitlements/permissions. `startVPN`, `sendPacket`, and `receivePacket` provide
packet transport, not system routing. iOS ordinary tunnels follow the host app's
foreground lifetime. Android foreground/background service ownership also stays
with the host.

## Maintainer builds and binary releases

Only maintainers/CI need Rust. Install the desired Rust targets first. To populate
this checkout for an Apple Silicon Mac, iPhone, and Apple Silicon simulator:

```sh
rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
bash scripts/build-swift-core.sh aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
python3 scripts/package-swift.py
swift test
```

On Windows, install Swift 6.4 (matching pmai), Rust's MSVC toolchain, and Visual
Studio C++ Build Tools with the Windows SDK for the desired architecture. Build
on a native amd64 or arm64 host in PowerShell:

```powershell
# Use aarch64-pc-windows-msvc instead on arm64.
rustup target add x86_64-pc-windows-msvc
./scripts/build-swift-core.ps1 -Target x86_64-pc-windows-msvc
python scripts/package-swift.py
swift test --configuration release
swift run --package-path examples/swiftpm --configuration release Consumer
```

The Windows workflow runs this build on both native architectures, then unpacks
the generated ZIP and tests that distribution and an external SwiftPM consumer.
It uploads `Forwiroh-SwiftPM-windows-amd64` and `Forwiroh-SwiftPM-windows-arm64`
Actions artifacts for individual builds. The full release ZIP combines both
Windows libraries with the Apple, Linux, and Android variants.

For pmai's later Windows integration, unpack the complete package into
`pmai/Vendor/Forwiroh`, or set `PMAI_FORWIROH_PATH` to the unpacked `Forwiroh`
directory. Its `MaiACP` product dependency currently excludes Windows; add
`.windows` to that platform condition when enabling the integration.

`build-swift-core.sh` and `build-swift-core.ps1` write archives to
`dist/libraries/<rust-target>/` (`forwiroh.lib` on Windows). Run the shell script
on Linux for the Linux targets, or with `ANDROID_NDK_HOME` for Android. The release
builds use Ubuntu 24.04, `musl-tools`, and Zig 0.17.0 for musl linking (or supply
your own `CARGO_TARGET_<TARGET>_LINKER` and `CC_<target>` overrides). The release
workflow builds all architectures, combines their outputs on macOS, tests an
external SwiftPM consumer, and uploads the distributable packages. Musl archives
are built with `-C target-feature=-crt-static` so the final Swift link owns the C
runtime; consumers can still produce a fully static executable with the Swift
Static Linux SDK. `--require-all` rejects incomplete release sets.

`package-swift.py` only packages existing libraries. It creates local `Artifacts/`,
separate XCFramework/artifactbundle ZIPs, the complete SwiftPM package ZIP,
`SHA256SUMS`, and build provenance (`Artifacts/build-info.json`). You can specify
individual inputs with `--library RUST_TARGET=/path/to/libforwiroh.a`.

### Binary size

Release builds optimize for size with `opt-level = "z"` (Rust's `-Oz`), full LTO,
one code generation unit, and stripped binary symbols. Native app and SDK builds
request **only** `staticlib` so Rust completes LTO before Swift/NDK links it.
Building `rlib` alongside `staticlib` leaves embedded LLVM bitcode and prevents
these cross-crate savings in the native archive. The SDK script also removes
debug information from the prebuilt Rust standard library and local Apple
symbols, preserving the external symbols needed to link consumers.

Measured on Apple Silicon with Rust 1.99.1, version 0.1.1 (decimal MB):

| CLI build | Executable |
| --- | ---: |
| Previous release: `-O3`, thin LTO, debug info stripped | 16.74 MB |
| Previous release, additionally stripped | 12.63 MB |
| `-Os`, full LTO, one code generation unit, stripped | 5.99 MB |
| New default: `-Oz`, full LTO, one code generation unit, stripped | 4.72 MB |
| `min-size`: same settings, `panic = "abort"` | 3.67 MB |

The existing macOS arm64 SDK archive was 61.0 MB. With the new settings and
staticlib-only compilation it is about 8.2 MB, or 3.1 MB zipped. A stripped C
consumer exercising endpoint creation, commands, QR and crypto linked to 4.45 MB
versus 11.21 MB with the old SDK. Archives include code and symbols that the final
linker discards; universal XCFrameworks and the offline package also include
multiple architectures. Their total download size is not the installed app size.
These measurements do not predict Linux/Android sizes or networking throughput.
The `min-size` SDK archive measured 6.6 MB (2.6 MB zipped), with a 3.47 MB linked
C consumer.

Use the normal release for size optimization with panic unwinding intact:

```sh
cargo build --locked --release -p forwiroh-cli
bash scripts/build-swift-core.sh aarch64-apple-darwin
```

For the smallest build, explicitly opt into aborting the **whole process** on any
panic, including a Tokio worker task panic. This changes failure behavior; normal
releases can unwind a failed task. Compiler tests use unwinding regardless of this
profile, so validate the actual produced binary as well:

```sh
cargo build --locked --profile min-size -p forwiroh-cli
python3 scripts/cli-smoke.py target/min-size/forwiroh
FORWIROH_PROFILE=min-size bash scripts/build-swift-core.sh aarch64-apple-darwin
```

The CLI executable is in `target/min-size/`; SDK archives retain their usual
`dist/libraries/<rust-target>/` paths. Rebuild every release target with the same
profile before packaging. Host apps should enable release optimization and dead
code stripping; Swift supports `-Osize`. Strip the final executable before code
signing. Keep dSYMs separately when the host generates them. See the
[Cargo profile reference](https://doc.rust-lang.org/cargo/reference/profiles.html)
for the compiler settings and panic/test behavior.

To prepare a small Git-distributed Swift package, also pass
`--require-all --release-base-url https://HOST/OWNER/REPO/releases/download/TAG`.
This produces `Forwiroh-<version>-swiftpm-remote.zip` containing the Swift sources
and a manifest with immutable binary URLs and computed checksums. Publish the
binary assets at those exact URLs, then commit the contents of that remote
package to a distribution branch/repository and tag a semantic version. Consumers
can then use `.package(url: "YOUR_DISTRIBUTION_REPOSITORY", from: "VERSION")`.
Include `Artifacts/manifest.json` in that distribution commit. Do not tag the
unpackaged Rust source tree as a ready-to-consume Swift package.

### Publish a release

Use `./version.sh` to print the current version and `./version.sh X.Y.Z` to update
the workspace, lockfile, and application versions. Add `docs/releases/<version>.md`
and run `./version.sh --check` before committing. The script uses Python 3.11 or
newer. Replace `X.Y.Z` with the release version in these commands.

```sh
./version.sh X.Y.Z
# Write docs/releases/X.Y.Z.md.
./version.sh --check
git add Cargo.toml Cargo.lock apps/android/app/build.gradle apps/gtk/meson.build \
  apps/ios/Forwiroh/Info.plist apps/ios/PacketTunnel/Info.plist \
  apps/macos/Forwiroh/Info.plist docs/releases/X.Y.Z.md
git commit -m "Release X.Y.Z"
git tag -a X.Y.Z -m "Forwiroh X.Y.Z"
git push origin main
git push origin refs/tags/X.Y.Z
```

The tag must match the workspace version. The SwiftPM workflow builds and tests
all platforms, requires all thirteen SDK variants and all eight CLI targets, generates the remote
manifest using that tag's GitHub asset URLs, verifies checksums, then creates
the release and uploads both package ZIPs, both binary ZIPs, the CLI archives,
both installers, the Android debug APK, `SHA256SUMS`, `CLI-SHA256SUMS`, and
`ANDROID-SHA256SUMS`.
Only the final publishing job has permission to write releases. Pull requests
and manual runs with no `release_tag` upload Actions artifacts.

If an existing tag failed before publishing, dispatch the workflow from `main`
with its exact tag name. This also accepts older `vX.Y.Z` tags. The workflow
checks that the tagged source matches the dispatch commit. CI workflow files,
this guide, and that version's release notes may differ.

```sh
gh workflow run swiftpm.yml --ref main -f release_tag=X.Y.Z
```

The source tag itself remains a Rust source checkout. Consumers use the full ZIP
offline or the smaller remote ZIP, which downloads the binaries on first build.
A Git URL dependency still requires the separate distribution repository/branch
described above; publishing assets does not add a manifest to the source tag.

New peers start with no service grants. To grant a service during pairing, use
`try await node.setPairingPolicy(PeerPolicy(restricted: true, services: ["pmai-acp": "127.0.0.1:19283"]))`
before inviting peers. `PairingRequest.access` reports the proposed access on the
approving device when the core provides it.
