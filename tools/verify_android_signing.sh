#!/usr/bin/env bash
# Verify that all Android release APKs use the same expected certificate.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: verify_android_signing.sh <certificate-sha256> <apk...>" >&2
  exit 2
fi
EXPECTED="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
shift

if [[ -z "${APKSIGNER:-}" ]]; then
  APKSIGNER="$(find "${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}/build-tools" -type f -name apksigner | sort -V | tail -1)"
fi
if [[ -z "$APKSIGNER" || ! -x "$APKSIGNER" ]]; then
  echo "error: apksigner not found" >&2
  exit 1
fi

for APK in "$@"; do
  ACTUAL="$("$APKSIGNER" verify --print-certs "$APK" | awk '/Signer #1 certificate SHA-256 digest:/ {print $NF; exit}')"
  ACTUAL="$(printf '%s' "$ACTUAL" | tr '[:upper:]' '[:lower:]')"
  if [[ "$ACTUAL" != "$EXPECTED" ]]; then
    echo "error: unexpected signing certificate in $APK" >&2
    echo "expected: $EXPECTED" >&2
    echo "actual:   $ACTUAL" >&2
    exit 1
  fi
  printf 'Android signing certificate verified: %s\n' "$(basename "$APK")"
done
