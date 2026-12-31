#!/bin/bash
# ForgeMai ships independently through App Store Connect.
set -euo pipefail
cd "$(dirname "$0")/.."
source sys/release-common.sh

usage() {
  echo "Usage: bash sys/release-forgemai.sh [--dry-run] small|big|resume|testflight"
  echo "small increments C. big increments B and resets C. Both upload to App Store Connect."
  echo "testflight uploads the current build to internal testers without changing Git."
  echo "resume rebuilds and uploads the current ForgeMai tag without a bump."
}

dry=false
if [[ ${1:-} == --dry-run ]]; then dry=true; shift; fi
[[ $# == 1 ]] || { usage; exit 2; }
mode=$1
config=sys/ForgeMai.xcconfig
version=$(./version.sh --forgemai)
build=$(awk '$1 == "CURRENT_PROJECT_VERSION" {print $3}' "$config")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $build =~ ^[0-9]+$ ]] || die "Invalid version in $config"
IFS=. read -r major minor patch <<< "$version"
case "$mode" in
  small) version="$major.$minor.$((patch + 1))" ;;
  big) version="$major.$((minor + 1)).0" ;;
  resume|testflight) ;;
  -h|--help) usage; exit 0 ;;
  *) usage; exit 2 ;;
esac
if [[ $mode == small || $mode == big ]]; then build=$((build + 1)); fi
tag=forgemai-$version
if [[ $mode == testflight ]]; then
  echo "ForgeMai $version (build $build) → internal TestFlight only"
else
  echo "$tag (build $build) → App Store Connect"
fi
if $dry; then exit 0; fi

[[ $(uname -s) == Darwin ]] || die "Use a Mac with Xcode."
unset PMAI_NO_MLX PMAI_TEST_PROFILE
head=$(git rev-parse HEAD)
check_checkout
if [[ $mode != testflight ]]; then check_origin; fi
if [[ $mode == resume ]]; then
  check_tag
elif [[ $mode != testflight ]]; then
  check_main
  wait_run ci.yml main
  wait_run android-app.yml main
  make build SCHEME=ForgeMai
  check_main
  ./version.sh --forgemai "$version"
  git commit -m "ForgeMai $version" -- "$config"
  head=$(git rev-parse HEAD)
  check_checkout
fi

# Check the signed archive before creating a tag or sending anything.
mkdir -p build
out=$(mktemp -d "$PWD/build/release-$tag.XXXXXX")
echo "Preparing archive in $out"
archive_ios ForgeMai "$out"
info="$out/ForgeMai.xcarchive/Products/Applications/ForgeMai.app/Info.plist"
[[ $(plutil -extract CFBundleIdentifier raw "$info") == io.github.trufae.forgemai &&
   $(plutil -extract CFBundleShortVersionString raw "$info") == "$version" &&
   $(plutil -extract CFBundleVersion raw "$info") == "$build" ]] || die "Unexpected ForgeMai archive identity or version."
check_checkout
if [[ $mode == testflight ]]; then
  plutil -insert testFlightInternalTestingOnly -bool YES "$out/ExportOptions.plist"
elif [[ $mode != resume ]]; then
  git tag "$tag" "$head"
  git push --atomic origin "$head:refs/heads/main" "refs/tags/$tag"
fi
if [[ $mode != testflight ]]; then check_tag; fi
upload_ios ForgeMai "$out"
