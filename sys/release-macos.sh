#!/bin/bash
# Run from the Apple silicon release Mac. See doc/build.md for recovery.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=trufae/pmai
project=PocketMai.xcodeproj/project.pbxproj
cli=MaiCore/Sources/MaiCLI/MaiCLI.swift
die() { echo "$*" >&2; exit 1; }
usage() {
  echo "Usage: bash sys/release-macos.sh [--dry-run] small|big|resume|TAG"
  echo "small bumps C, big bumps B and uploads PocketMai to App Store Connect."
  echo "Both publish after verification. resume finishes the current tagged draft."
  echo "A numeric TAG only updates and verifies the draft."
}

dry=false
if [[ ${1:-} == --dry-run ]]; then dry=true; shift; fi
[[ $# == 1 ]] || { usage; exit 2; }
mode=$1
version=$(./version.sh)
numeric='^[0-9]+\.[0-9]+\.[0-9]+$'
[[ $version =~ $numeric ]] || die "Invalid project version $version"
IFS=. read -r major minor patch <<< "$version"
ios=false
case "$mode" in
  small) tag="$major.$minor.$((patch + 1))" ;;
  big) tag="$major.$((minor + 1)).0"; ios=true ;;
  resume) tag=$version; if [[ $patch == 0 ]]; then ios=true; fi ;;
  -h|--help) usage; exit 0 ;;
  *) [[ $mode =~ $numeric && $mode == "$version" ]] || { usage; exit 2; }
     tag=$mode; mode=draft ;;
esac
echo "$mode release $tag (App Store Connect upload: $ios)"
if $dry; then exit 0; fi

[[ $(uname -sm) == "Darwin arm64" ]] || die "Use an Apple silicon Mac."
export GH_REPO=$repo
unset PMAI_NO_MLX PMAI_TEST_PROFILE
check_tree() {
  local changes current
  changes=$(git status --porcelain)
  current=$(git rev-parse HEAD)
  [[ -z "$changes" && "$current" == "$head" ]] || die "Expected clean checkout of $head."
  grep -Fq "static let version = \"$version\"" "$cli" || die "CLI and project versions disagree."
}

# A missing run can mean GitHub hasn't registered the push yet. Never
# substitute the latest green run from another commit.
wait_run() {
  local workflow=$1 ref=$2 run status url deadline=$((SECONDS + 7200))
  echo "Waiting for $workflow on $ref at $head"
  while (( SECONDS < deadline )); do
    run=$(gh run list --workflow "$workflow" --commit "$head" --event push \
      --json headBranch,status,conclusion,url \
      --jq "map(select(.headBranch == \"$ref\"))[0]"' | select(. != null) |
        [if .status == "completed" then .conclusion else .status end, .url] | join(" ")')
    read -r status url <<< "$run"
    case "$status" in
      success) echo "$workflow passed $url"; return ;;
      ''|queued|in_progress|requested|waiting|pending) sleep 20 ;;
      *) die "$workflow: $run. Resolve the failed run before continuing." ;;
    esac
  done
  die "Timed out waiting for $workflow at $head."
}

check_main() {
  local remote
  remote=$(git ls-remote origin refs/heads/main "refs/tags/$tag")
  [[ "$remote" == "$head"$'\t'refs/heads/main ]] || die "Sync main with origin and check that tag $tag is unused."
  if git show-ref --verify --quiet "refs/tags/$tag"; then die "Local tag $tag already exists."; fi
  [[ $(git branch --show-current) == main ]] || die "Start on main."
  check_tree
}

head=$(git rev-parse HEAD)
check_tree
case "$(git remote get-url --push origin)" in
  git@github.com:$repo.git|https://github.com/$repo.git|https://github.com/$repo) ;;
  *) die "Expected origin to push to github.com/$repo." ;;
esac
if [[ $mode == small || $mode == big ]]; then
  check_main
  python3 sys/build-mlx-metal.py --ensure-toolchain
  wait_run ci.yml main
  wait_run android-app.yml main
  check_main
  ./version.sh "$tag"
  version=$tag
  git commit -m "$tag" -- "$project" "$cli"
  head=$(git rev-parse HEAD)
  check_tree
  git tag "$tag" "$head"
  git push --atomic origin "$head:refs/heads/main" "refs/tags/$tag"
else
  python3 sys/build-mlx-metal.py --ensure-toolchain
fi

check_tag() {
  local local_commit remote
  local_commit=$(git rev-parse "refs/tags/$tag^{commit}")
  remote=$(gh api "repos/$repo/commits/$tag" --jq .sha)
  [[ "$local_commit" == "$head" && "$remote" == "$head" ]] || die "Expected local and remote tag $tag at $head."
}
check_draft() {
  local draft
  check_tag
  draft=$(gh release view "$tag" --json isDraft --jq .isDraft)
  [[ "$draft" == true ]] || die "Expected a draft for $tag."
}

check_tag
if [[ $mode == draft ]]; then check_draft; fi
mkdir -p build
out=$(mktemp -d "$PWD/build/release-$tag.XXXXXX")
echo "Preparing assets in $out"

# Build immediately while the tag workflow runs. Isolate SwiftPM environment
# changes and restore the lockfile before any further checkout checks.
build_mac() (
  # The Intel graph excludes MLX and can prune pins required by the arm64 CLI.
  cp MaiCore/Package.resolved "$out/pins"
  trap 'cp "$out/pins" MaiCore/Package.resolved' EXIT
  for arch in arm64 x86_64; do
    name=pmai-macos-${arch/x86_64/x64}
    make mac-dmg CONFIG=Release MAC_ARCH="$arch" MAC_MLX=0 MAC_SIGN_IDENTITY=- \
      MAC_APP="$out/pmai.app" MAC_DMG="$out/$name.dmg"
    lipo -verify_arch "$arch" "$out/pmai.app/Contents/MacOS/pmai"

    args=(--package-path MaiCore --build-system native --disable-index-store --disable-prefetching
          --arch "$arch" -c release --product pmai -Xswiftc -Osize)
    if [[ "$arch" == arm64 ]]; then
      scratch=MaiCore/.build-cli-release
      args+=(--scratch-path "$scratch")
    else
      export PMAI_NO_MLX=1
    fi
    swift build "${args[@]}"
    bin=$(swift build "${args[@]}" --show-bin-path)
    cp "$bin/pmai" "$out/pmai"
    lipo -verify_arch "$arch" "$out/pmai"
    strip -x "$out/pmai"
    codesign --force --sign - "$out/pmai"
    files=("$out/pmai")
    if [[ "$arch" == arm64 ]]; then
      python3 sys/build-mlx-metal.py --scratch-path "$scratch" --bin-dir "$bin"
      test -s "$bin/mlx.metallib"
      files+=("$bin/mlx.metallib")
    fi
    zip -j "$out/$name.zip" "${files[@]}"
    unzip -t "$out/$name.zip"
  done
)
build_mac
if $ios; then
  archive="$out/PocketMai.xcarchive"
  xcodebuild -project PocketMai.xcodeproj -scheme PocketMai -configuration Release \
    -destination 'generic/platform=iOS' -allowProvisioningUpdates -archivePath "$archive" archive
  cat > "$out/ExportOptions.plist" <<'PLIST'
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
fi

wait_run release.yml "$tag"
check_tree
check_draft
gh release download "$tag" -p SHA256SUMS -D "$out"
# Accept only the expected CI names, even on a retry with a combined manifest.
cd "$out"
ci=(pmai-linux-{arm64,x64}{,-musl}.zip pmai-windows-{arm64,x64}.zip pmai-android-arm64.zip PocketMai-Android.apk)
mac=(pmai-macos-{arm64,x64}.{zip,dmg})
for asset in "${ci[@]}"; do
  awk -v name="$asset" '$2 == name && length($1) == 64 && $1 ~ /^[a-f0-9]+$/ {
    print $1 "  " name; n++
  } END { exit n != 1 }' SHA256SUMS >> combined || die "Missing or duplicate checksum for $asset"
done
shasum -a 256 "${mac[@]}" >> combined
mv combined SHA256SUMS
gh release upload "$tag" --clobber "${mac[@]}" SHA256SUMS
mkdir verify
gh release download "$tag" -D verify
cmp SHA256SUMS verify/SHA256SUMS
(cd verify && shasum -a 256 -c SHA256SUMS)
cd ../..
check_draft
if [[ $mode == draft ]]; then
  echo "Verified $tag. Release is still a draft."
  exit 0
fi
gh release edit "$tag" --draft=false
if $ios; then
  echo "GitHub release published. Uploading $archive to App Store Connect."
  xcodebuild -exportArchive -allowProvisioningUpdates -archivePath "$archive" \
    -exportPath "$out/export" -exportOptionsPlist "$out/ExportOptions.plist"
fi
