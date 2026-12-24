#!/usr/bin/env bash
# Release APK with obfuscated Dart code. Needs android/key.properties
# (android/setup-release-key.sh creates it); without it Gradle falls back to the
# debug key and the APK must not be published.
#
# Keep build/symbols/<version>: it is the only way to read a crash stack trace
# from this build (flutter symbolize -d build/symbols/<version> -i trace.txt).
set -euo pipefail
cd "$(dirname "$0")"

if [[ ! -f android/key.properties ]]; then
  echo "android/key.properties is missing. Run android/setup-release-key.sh first." >&2
  exit 1
fi

version="$(grep -E '^version:' pubspec.yaml | awk '{print $2}')"
flutter build apk --release \
  --obfuscate \
  --split-debug-info="build/symbols/${version}" \
  "$@"
echo "APK: build/app/outputs/flutter-apk/app-release.apk"
echo "Symbols: build/symbols/${version} (keep these)"
