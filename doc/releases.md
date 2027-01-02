# Making releases

Run commands from the repository root on the Apple silicon build Mac.
ForgeMai has its own version and build number. Choose the workflow for
the destination you want.

| Goal | Workflow |
| --- | --- |
| Prepare a ForgeMai commit for someone else to upload | [Commit a ForgeMai version](#commit-a-forgemai-version) |
| Upload the current ForgeMai build without tagging | [TestFlight and App Store](#testflight-and-app-store) |
| Tag ForgeMai and upload to App Store Connect | [Tagged ForgeMai release](#tagged-forgemai-release) |
| Publish pmai downloads, optionally uploading PocketMai for iOS | [GitHub and PocketMai](#github-and-pocketmai) |

## Commit a ForgeMai version

Check the current version with `./version.sh --forgemai`. To prepare a
local release commit, replace `0.1.4` below with the desired version.
Stop if the build fails and inspect the diff before committing.

```sh
./version.sh --forgemai 0.1.4
make build SCHEME=ForgeMai
git diff -- sys/ForgeMai.xcconfig
git commit -m "ForgeMai 0.1.4" -- sys/ForgeMai.xcconfig
```

This leaves the commit local. Each invocation of `./version.sh --forgemai`
**with a version argument** increments the build number, even when the
version stays the same. If the commit already exists, go straight to
the upload step. The default `./version.sh` targets PocketMai.

## TestFlight and App Store

Configure signing and App Store Connect access in Xcode. Check that
`git status --short` is empty, including untracked files. Review the
version and build printed by the dry run before uploading.

```sh
bash sys/release-forgemai.sh --dry-run testflight
bash sys/release-forgemai.sh testflight
```

The second command archives the current checkout, verifies the app ID,
version and build, and uploads to App Store Connect. After processing, you
can use the build for TestFlight or select it for App Store review. The
script skips GitHub CI and makes no commits, tags or pushes.
If Apple already received the build and you need a replacement,
repeat the commit step with the same version to get a new build number.

## Before a tagged release

- Start on clean `main` synced with `trufae/pmai` on `origin`. Authenticate
  `gh` for Actions read access and, for GitHub releases, release write access.
  Install Xcode and Metal. Configure signing and App Store Connect for iOS uploads.
- Run the [affected Apple checks](../AGENTS.md) locally. Hosted Apple jobs
  are paused. Both scripts wait for **CI** and **Android app** push runs
  on the starting commit. Push any fixes before starting.
- Choose one command below. Both `small` and `big` create their own version
  commit. Skip the manual commit step for these workflows. Insert `--dry-run`
  before the mode to preview the version without checking CI or changing anything.
  Leave the checkout untouched while the script runs.

## Tagged ForgeMai release

| Command | Version change |
| --- | --- |
| `bash sys/release-forgemai.sh small` | Increment the patch version |
| `bash sys/release-forgemai.sh big` | Increment the minor version and reset the patch to zero |

Both modes build for the simulator, bump the version and build, commit,
and verify a signed iOS archive. The script pushes `main` and the
`forgemai-X.Y.Z` tag atomically, then uploads to App Store Connect.
ForgeMai tags skip the GitHub download workflow. Submit for App Review separately.

If archiving fails before tagging, the commit stays local. Resolve the
archive issue before tagging and pushing that commit. If uploading fails
after the push, check App Store Connect first. If the build is missing,
run `bash sys/release-forgemai.sh resume` from a clean checkout of the
pushed tag to rebuild and upload without another bump.

## GitHub and PocketMai

| Command | Version change | Distribution |
| --- | --- | --- |
| `bash sys/release-macos.sh small` | Increment the patch version | GitHub |
| `bash sys/release-macos.sh big` | Increment the minor version and reset the patch to zero | GitHub and PocketMai on App Store Connect |

The script updates PocketMai and MaiCore, commits, then pushes `main`
and a numeric tag atomically. The **Release** workflow creates a draft
with Linux, Windows and Android assets. The Mac builds the macOS CLI
archives and DMGs, adds them and the combined `SHA256SUMS` to the draft,
then downloads and verifies the assets before publishing.

A big release also archives PocketMai and uploads it after GitHub publication.
Check processing in App Store Connect and submit for App Review separately.

- To finish a pushed draft, check out the tag with a clean tree and run
  `bash sys/release-macos.sh resume`. A tag ending in `.0` includes the iOS upload.
- To update and verify the draft without publishing or uploading to Apple,
  run `bash sys/release-macos.sh X.Y.Z` from the matching tag.
- For a failed push or an iOS upload failure after publication, follow the
  [recovery instructions](build.md#recover-an-interrupted-release).
