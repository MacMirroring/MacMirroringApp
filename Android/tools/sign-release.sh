#!/usr/bin/env bash
#
# Build and sign Mac Mirroring for Android.
#
# Usage:
#   tools/sign-release.sh
#
# Writes dist/Mac-Mirroring-<version>.apk (release key, for GitHub) and
# dist/Mac-Mirroring-<version>.aab (upload key, for Google Play).
# Google Play must hold the release key as its app signing key, so the two install over each other.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "error: $*" >&2; exit 1; }
KEYSTORE="${MM_KEYSTORE:-$HOME/.macmirroring-signing/macmirroring-release.p12}"
UPLOAD="${MM_UPLOAD_KEYSTORE:-$HOME/.macmirroring-upload-signing/macmirroring-upload.p12}"
[ -f "$KEYSTORE" ] || die "no release keystore at $KEYSTORE"
[ -f "$UPLOAD" ] || die "no upload keystore at $UPLOAD"
SDK="${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}"
APKSIGNER="$(ls -1d "$SDK"/build-tools/*/apksigner | sort -V | tail -1)"
VERSION="$(sed -n 's/.*versionName = "\([^"]*\)".*/\1/p' app/build.gradle.kts)"

ANDROID_HOME="$SDK" ./gradlew -q assembleRelease bundleRelease
mkdir -p dist
APK="dist/Mac-Mirroring-$VERSION.apk"
AAB="dist/Mac-Mirroring-$VERSION.aab"

MM_PW="$(security find-generic-password -a macmirroring-release -s "Mac Mirroring release keystore" -w)" \
  "$APKSIGNER" sign --ks "$KEYSTORE" --ks-key-alias macmirroring-release --ks-pass env:MM_PW \
    --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true \
    --out "$APK" app/build/outputs/apk/release/app-release-unsigned.apk
rm -f "$APK.idsig"

cp app/build/outputs/bundle/release/app-release.aab "$AAB"
MM_PW="$(security find-generic-password -a macmirroring-upload -s "Mac Mirroring upload keystore" -w)" \
  "${JAVA_HOME:+$JAVA_HOME/bin/}jarsigner" -keystore "$UPLOAD" -storepass:env MM_PW \
    -sigalg SHA256withRSA -digestalg SHA-256 "$AAB" macmirroring-upload >/dev/null

"$APKSIGNER" verify --print-certs --verbose "$APK" | grep -E "Verified using|certificate (DN|SHA-256)"
for f in "$APK" "$AAB"; do echo "$(shasum -a 256 "$f" | cut -d' ' -f1)  $f"; done
