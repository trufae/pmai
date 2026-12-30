#!/bin/bash
# Add both Mac distributions to the draft prepared by release.yml.
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${1:?Usage: bash sys/release-macos.sh TAG}
repo=trufae/pmai
version=$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' MaiCore/Sources/MaiCLI/MaiCLI.swift)
if [[ $(uname -sm) != "Darwin arm64" || "$tag" != "$version" ]]; then
  echo "Use an Apple silicon Mac and the CLI version tag ($version)." >&2
  exit 1
fi
head=$(git rev-parse HEAD)
tag_commit=$(git rev-parse "refs/tags/$tag^{commit}")
changes=$(git status --porcelain)
if [[ "$tag_commit" != "$head" || -n "$changes" ]]; then
  echo "Use a clean checkout of tag $tag." >&2
  exit 1
fi
check_draft() {
  local draft remote
  draft=$(gh release view "$tag" -R "$repo" --json isDraft --jq .isDraft)
  remote=$(gh api "repos/$repo/commits/$tag" --jq .sha)
  if [[ "$draft" != true || "$remote" != "$head" ]]; then
    echo "Expected a draft for $tag at $head." >&2
    exit 1
  fi
}
check_draft
mkdir -p build
out=$(mktemp -d "build/release-$tag.XXXXXX")
echo "Preparing assets in $out"
gh release download "$tag" -R "$repo" -p SHA256SUMS -D "$out"
# Keep the original CI checksums on a retry after a partial upload.
sed -i '' '/  pmai-macos-/d' "$out/SHA256SUMS"
for asset in pmai-linux-{arm64,x64}{,-musl}.zip pmai-windows-{arm64,x64}.zip pmai-android-arm64.zip PocketMai-Android.apk; do
  grep -Fq "  $asset" "$out/SHA256SUMS" || { echo "Missing checksum for $asset" >&2; exit 1; }
done

unset PMAI_NO_MLX PMAI_TEST_PROFILE
python3 sys/build-mlx-metal.py --ensure-toolchain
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
(cd "$out" && shasum -a 256 pmai-macos-*.zip pmai-macos-*.dmg >> SHA256SUMS)
check_draft
gh release upload "$tag" -R "$repo" --clobber "$out"/pmai-macos-*.{zip,dmg} "$out/SHA256SUMS"
echo "Mac assets uploaded. Release $tag is still a draft."
