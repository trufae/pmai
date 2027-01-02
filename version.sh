#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PBXPROJ="$SCRIPT_DIR/PocketMai.xcodeproj/project.pbxproj"
MAICORE="$SCRIPT_DIR/MaiCore/Sources/MaiCore/MaiCoreRelease.swift"

usage() {
  cat <<'USAGE'
Usage: ./version.sh [TARGET] [X.Y.Z]

Read or bump an app version. With no X.Y.Z, print the current version.
With X.Y.Z, set the version to X.Y.Z and increment the build number by one.

Targets:
  --pocketmai  (default) PocketMai and its companion targets.
               Updates PocketMai.xcodeproj/project.pbxproj and the version
               string in MaiCore/Sources/MaiCore/MaiCoreRelease.swift.
  --forgemai   ForgeMai, which keeps its own version in
               sys/ForgeMai.xcconfig (MARKETING_VERSION and
               CURRENT_PROJECT_VERSION). MaiCore is left untouched.

Options:
  -h, --help   Show this message and exit.

Examples:
  ./version.sh                          Print the PocketMai version
  ./version.sh --forgemai               Print the ForgeMai version
  ./version.sh 2.4.1                    Bump PocketMai to 2.4.1
  ./version.sh --forgemai 0.1.7         Bump ForgeMai to 0.1.7
USAGE
}

# PocketMai and its companion targets use project settings. ForgeMai
# inherits its separate version from the target's base configuration.
settings=$PBXPROJ
case ${1:-} in
  -h|--help) usage; exit 0 ;;
  --forgemai) settings="$SCRIPT_DIR/sys/ForgeMai.xcconfig"; shift ;;
  --pocketmai) shift ;;
  -*) echo "version.sh: unknown option: $1" >&2; usage >&2; exit 1 ;;
esac
if [ "$#" -gt 1 ]; then
  echo "version.sh: expected a single argument" >&2
  usage >&2
  exit 1
fi

read_setting() {
  awk -v key="$1" '$1 == key && $2 == "=" { sub(/;$/, "", $3); print $3; exit }' "$settings"
}
current_version=$(read_setting MARKETING_VERSION)
current_build=$(read_setting CURRENT_PROJECT_VERSION)
case $current_build in
  ''|*[!0-9]*) echo "Invalid build number in $settings" >&2; exit 1 ;;
esac

if [ "$#" -eq 0 ]; then
  printf '%s\n' "$current_version"
  exit 0
fi

new_version=$1

if ! printf '%s\n' "$new_version" | grep -Eq '^[0-9]+(\.[0-9]+){2}$'; then
  printf '%s\n' "version.sh: expected version in the form X.Y.Z, got: $new_version" >&2
  exit 1
fi

new_build=$((current_build + 1))
if [ "$settings" = "$PBXPROJ" ]; then
  core_version=$(awk -F'"' '/static let version = "/ { print $2; exit }' "$MAICORE")

  if [ -z "$core_version" ]; then
    printf '%s\n' "version.sh: could not find version string in $MAICORE" >&2
    exit 1
  fi

  core_matches=$(grep -c 'static let version = "' "$MAICORE" || true)

  if [ "$core_matches" -ne 1 ]; then
    printf '%s\n' "version.sh: expected exactly one version string in $MAICORE, found $core_matches" >&2
    exit 1
  fi

  perl -0pi -e "s/static let version = \"[^\"]*\"/static let version = \"$new_version\"/" "$MAICORE"

  printf 'MaiCore: %s -> %s\n' "$core_version" "$new_version"
fi

perl -pi -e "s/^(\s*MARKETING_VERSION = )[0-9.]+/\${1}$new_version/; s/^(\s*CURRENT_PROJECT_VERSION = )[0-9]+/\${1}$new_build/" "$settings"

printf 'version: %s -> %s\n' "$current_version" "$new_version"
printf 'build:   %s -> %s\n' "$current_build" "$new_build"
