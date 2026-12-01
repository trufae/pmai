#!/bin/sh
set -eu

swift=$1
app_dir=$2
"$swift" package --package-path "$app_dir" --disable-prefetching resolve

# SwiftPM makes a revised checkout read-only, including artifacts left by
# swift-java's Gradle plugin. Restore write access only to generated state.
checkout="$app_dir/.build/checkouts/swift-java"
for path in .build .gradle build BuildLogic/.gradle BuildLogic/build SwiftKitCore/build Package.resolved; do
  if [ -e "$checkout/$path" ]; then
    chmod -R u+w "$checkout/$path"
  fi
done
