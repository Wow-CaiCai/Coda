#!/usr/bin/env bash
#
# prepare-trollstore-ipa.sh — ad-hoc / ldid pseudo-sign an iOS .app with minimal
# Siri entitlements (no embedded.mobileprovision) for TrollStore & universal
# resigning tools (Feather / ESign / Sideloadly / AltStore).
#
# Usage:
#   bash Scripts/prepare-trollstore-ipa.sh <path-to-CodaIOS.app> [output.ipa]

set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-CodaIOS.app> [output.ipa]" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="$1"
OUTPUT_IPA="${2:-}"
ENTITLEMENTS="$REPO_ROOT/Sources/iOS&iPadOS/Config/SiriMinimal.entitlements"

if [[ ! -d "$APP_PATH" ]]; then
  echo "App bundle not found: $APP_PATH" >&2
  exit 1
fi

if [[ ! -f "$ENTITLEMENTS" ]]; then
  echo "Entitlements file not found: $ENTITLEMENTS" >&2
  exit 1
fi

# Strip any personal provisioning profile so the universal IPA works on any device.
rm -f "$APP_PATH/embedded.mobileprovision"

# Resolve the app's CFBundleIdentifier and inject a complete TrollStore-compatible
# entitlements set:
#   - 10-char TeamID prefix (`TROLLTROLL`, matching TrollStore's own fallback) on
#     `application-identifier` and `keychain-access-groups`, plus
#     `com.apple.developer.team-identifier` and `com.apple.token`.
#   - Without a 10-char TeamID prefix and `com.apple.developer.team-identifier`,
#     iOS 16 securityd rejects SecItem* calls with -34018 (errSecMissingEntitlement).
#   - Including `TROLLTROLL.*` also preserves Keychain compatibility with TrollStore's
#     default fallback group.
TEAM_ID="${CODA_TROLLSTORE_TEAM_ID:-TROLLTROLL}"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist" 2>/dev/null || echo "wow.caicai.coda")"
APP_ID="${TEAM_ID}.${BUNDLE_ID}"
WORK_ENTITLEMENTS="$(mktemp /tmp/coda-trollstore-entitlements.XXXXXX.plist)"
trap 'rm -f "$WORK_ENTITLEMENTS"' EXIT
cp "$ENTITLEMENTS" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Set :application-identifier $APP_ID" "$WORK_ENTITLEMENTS" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :application-identifier string $APP_ID" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Set :com.apple.developer.team-identifier $TEAM_ID" "$WORK_ENTITLEMENTS" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Delete :keychain-access-groups" "$WORK_ENTITLEMENTS" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Add :keychain-access-groups:0 string $APP_ID" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Add :keychain-access-groups:1 string ${TEAM_ID}.*" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Add :keychain-access-groups:2 string com.apple.token" "$WORK_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c "Set :com.apple.developer.siri true" "$WORK_ENTITLEMENTS" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :com.apple.developer.siri bool true" "$WORK_ENTITLEMENTS"

if command -v ldid >/dev/null 2>&1; then
  if [[ -d "$APP_PATH/Frameworks" ]]; then
    shopt -s nullglob
    for item in "$APP_PATH/Frameworks"/*.dylib "$APP_PATH/Frameworks"/*.framework; do
      ldid -S "$item"
    done
    shopt -u nullglob
  fi
  ldid -S"$WORK_ENTITLEMENTS" "$APP_PATH"
  echo "✅ Pseudo-signed with ldid + SiriMinimal.entitlements ($APP_ID)"
else
  if [[ -d "$APP_PATH/Frameworks" ]]; then
    shopt -s nullglob
    for item in "$APP_PATH/Frameworks"/*.dylib "$APP_PATH/Frameworks"/*.framework; do
      codesign --force --sign - --timestamp=none "$item"
    done
    shopt -u nullglob
  fi
  codesign --force --sign - --entitlements "$WORK_ENTITLEMENTS" --timestamp=none "$APP_PATH"
  echo "✅ Ad-hoc signed with codesign + SiriMinimal.entitlements ($APP_ID; install ldid if preferred)"
fi

if [[ -n "$OUTPUT_IPA" ]]; then
  mkdir -p "$(dirname "$OUTPUT_IPA")"
  ABS_OUTPUT_IPA="$(cd "$(dirname "$OUTPUT_IPA")" && pwd)/$(basename "$OUTPUT_IPA")"
  WORK_DIR="$(mktemp -d /tmp/coda-trollstore-ipa.XXXXXX)"
  trap 'rm -f "$WORK_ENTITLEMENTS"; rm -rf "$WORK_DIR"' EXIT
  mkdir -p "$WORK_DIR/Payload"
  cp -R "$APP_PATH" "$WORK_DIR/Payload/$(basename "$APP_PATH")"
  rm -f "$ABS_OUTPUT_IPA"
  (cd "$WORK_DIR" && zip -qry "$ABS_OUTPUT_IPA" Payload)
  echo "✅ Packaged universal IPA: $ABS_OUTPUT_IPA"
fi
