#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/environment.sh"
export CONFIGURATION=${CONFIGURATION:-debug}
case "$CONFIGURATION" in
  debug) task=:app:assembleDebug; suffix=-debug ;;
  release) task=:app:assembleRelease; suffix= ;;
  *) echo 'Use CONFIGURATION=debug or release.' >&2; exit 1 ;;
esac

expected_certificate=${PMAI_ANDROID_CERT_SHA256:-}
if [[ -n "$expected_certificate" ]]; then
  expected_certificate=${expected_certificate//:/}
  expected_certificate=$(printf '%s' "$expected_certificate" | tr '[:upper:]' '[:lower:]')
  if [[ "$CONFIGURATION" != release || ! "$expected_certificate" =~ ^[0-9a-f]{64}$ ]]; then
    echo 'PMAI_ANDROID_CERT_SHA256 must be a SHA-256 certificate fingerprint for a release build.' >&2
    exit 1
  fi
fi

if [[ -n "${PMAI_ANDROID_KEYSTORE_BASE64:-}" ]]; then
  if [[ -z "$expected_certificate" || -n "${PMAI_ANDROID_KEYSTORE:-}" ]]; then
    echo 'Base64 release signing requires PMAI_ANDROID_CERT_SHA256 and uses its own temporary keystore.' >&2
    exit 1
  fi
  : "${PMAI_ANDROID_KEY_ALIAS:?Set the release key alias.}"
  : "${PMAI_ANDROID_STORE_PASSWORD:?Set the release keystore password.}"
  : "${PMAI_ANDROID_KEY_PASSWORD:?Set the release key password.}"
  PMAI_ANDROID_KEYSTORE=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pocketmai-signing.XXXXXXXX")
  export PMAI_ANDROID_KEYSTORE
  trap 'rm -f -- "$PMAI_ANDROID_KEYSTORE"' EXIT
  printf '%s' "$PMAI_ANDROID_KEYSTORE_BASE64" | base64 --decode > "$PMAI_ANDROID_KEYSTORE"
  unset PMAI_ANDROID_KEYSTORE_BASE64
fi

"$app_dir/gradlew" -p "$app_dir" "$task"
apk="$app_dir/app/build/outputs/apk/$CONFIGURATION/app-$CONFIGURATION.apk"
if [[ -n "$expected_certificate" ]]; then
  signer=$("$ANDROID_HOME/build-tools/36.0.0/apksigner" verify --print-certs "$apk")
  actual_certificate=$(printf '%s\n' "$signer" | awk '/^Signer #[0-9]+ certificate SHA-256 digest:/ {print $NF}')
  if [[ "$actual_certificate" != "$expected_certificate" ]]; then
    echo 'The APK signing certificate does not match PMAI_ANDROID_CERT_SHA256.' >&2
    exit 1
  fi
fi
version=$(sh "$app_dir/../version.sh")
output="$app_dir/PocketMaiKotlin-$version$suffix.apk"
cp "$apk" "$output"
echo "APK: $output"
