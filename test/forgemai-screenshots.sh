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
container=$(xcrun simctl get_app_container "$device" io.github.trufae.forgemai data)
marker="$container/Documents/preview-ready"
for screen in inbox details milestones discussion edit review reviewForm chats conversation tasks files changes worktrees code markdown prompt advisory project settings connections token projects addProject notifications; do
  rm -f "$marker"
  SIMCTL_CHILD_FORGEMAI_PREVIEW="$screen" xcrun simctl launch --terminate-running-process "$device" io.github.trufae.forgemai
  # A cold launch can take much longer than a transition on a busy runner.
  deadline=$((SECONDS + 90))
  until [[ -f "$marker" && $(cat "$marker") == "$screen" ]]; do
    if (( SECONDS >= deadline )); then
      echo "ForgeMai did not present $screen" >&2
      exit 1
    fi
    sleep 1
  done
  # Allow the launch transition to finish after SwiftUI appears.
  sleep 3
  xcrun simctl io "$device" screenshot "$out/$screen.png"
done
xcrun simctl terminate "$device" io.github.trufae.forgemai
