#!/bin/bash
# Capture isolated, offline simulator previews of the actual SwiftUI views.
set -euo pipefail
app=${1:-build/DerivedData/Build/Products/Debug-iphonesimulator/ForgeMai.app}
out=${2:-build/forgemai-screenshots}
device=$(xcrun simctl list devices available --json | jq -r '
  [.devices | to_entries[] | select(.key | contains("SimRuntime.iOS-"))
    | . as $runtime | .value[] | select(.isAvailable and (.name | startswith("iPhone")))
    | {runtime: ($runtime.key | split("iOS-")[1] | split("-") | map(tonumber)), udid: .udid}]
  | sort_by(.runtime) | last | .udid // empty')
test -n "$device"
mkdir -p "$out"
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
for screen in inbox review tasks code prompt advisory project; do
  SIMCTL_CHILD_FORGEMAI_PREVIEW="$screen" xcrun simctl launch --terminate-running-process "$device" io.github.trufae.forgemai
  sleep 4
  xcrun simctl io "$device" screenshot "$out/$screen.png"
done
xcrun simctl terminate "$device" io.github.trufae.forgemai
