#!/usr/bin/env bash
# Builds an unsigned iOS IPA for sideloading (AltStore / SideStore / Sideloadly).
# Works both locally on macOS and in GitHub Actions without signing credentials.
#
# Usage:
#   Scripts/build-ipa.sh [Release|Debug]
#
# Optional environment variables:
#   MARKETING_VERSION   Override CFBundleShortVersionString (default: Shared.xcconfig)
#   BUILD_NUMBER        Override CFBundleVersion (default: 100 + git rev-list --count HEAD)
#   DERIVED_DATA_PATH   Xcode DerivedData location (default: .build/ios-derived-data)
#   OUTPUT_DIR          Output directory for the IPA (default: dist)
#   OUTPUT_NAME         Override output filename (default: <APP_NAME>-iOS-<VERSION>.ipa)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

CONFIGURATION="${1:-Release}"
case "$CONFIGURATION" in
  Release|Debug) ;;
  *)
    echo "ERROR: configuration must be 'Release' or 'Debug' (got '$CONFIGURATION')" >&2
    exit 2
    ;;
esac

source "$ROOT/Scripts/app-identity.sh"
SHARED_XCCONFIG="$ROOT/Sources/iOS&iPadOS/Config/Shared.xcconfig"
xcconfig_value() {
  awk -v key="$1" '$1 == key && $2 == "=" { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); print; exit }' "$SHARED_XCCONFIG"
}

VERSION="${MARKETING_VERSION:-$(xcconfig_value MARKETING_VERSION)}"
if [ -z "$VERSION" ]; then
  echo "ERROR: could not determine MARKETING_VERSION from $SHARED_XCCONFIG" >&2
  exit 1
fi

if [ -n "${BUILD_NUMBER:-}" ]; then
  BUILD="$BUILD_NUMBER"
elif git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  BUILD="$((100 + $(git rev-list --count HEAD)))"
else
  BUILD="1"
fi

DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$ROOT/.build/ios-derived-data}"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT/dist}"
IPA_NAME="${OUTPUT_NAME:-${APP_NAME}-iOS-${VERSION}.ipa}"
IPA_PATH="$OUTPUT_DIR/$IPA_NAME"

# Guard against relative paths breaking after `cd "$PAYLOAD_DIR"`.
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
IPA_PATH="$OUTPUT_DIR/$IPA_NAME"

echo "Building unsigned iOS IPA:"
echo "  App:           $APP_NAME"
echo "  Configuration: $CONFIGURATION"
echo "  Version:       $VERSION ($BUILD)"
echo "  DerivedData:   $DERIVED_DATA_PATH"
echo "  Output:        $IPA_PATH"

xcodebuild \
  -workspace "$ROOT/ios/CodaIOS.xcworkspace" \
  -scheme CodaIOS \
  -configuration "$CONFIGURATION" \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD" \
  build

APP_PATH="$DERIVED_DATA_PATH/Build/Products/${CONFIGURATION}-iphoneos/CodaIOS.app"
if [ ! -d "$APP_PATH" ]; then
  echo "ERROR: built app bundle not found at $APP_PATH" >&2
  exit 1
fi

PAYLOAD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/coda-ipa.XXXXXX")"
trap 'rm -rf "$PAYLOAD_DIR"' EXIT

mkdir -p "$PAYLOAD_DIR/Payload"
cp -R "$APP_PATH" "$PAYLOAD_DIR/Payload/"
rm -f "$IPA_PATH"
(cd "$PAYLOAD_DIR" && zip -qry "$IPA_PATH" Payload)

SIZE_BYTES="$(wc -c < "$IPA_PATH" | tr -d '[:space:]')"
echo "Packaged $IPA_PATH ($SIZE_BYTES bytes)"

if [ -x /usr/libexec/PlistBuddy ]; then
  INFO_PLIST="$APP_PATH/Info.plist"
  echo "Bundle metadata:"
  for key in CFBundleDisplayName CFBundleIdentifier CFBundleShortVersionString CFBundleVersion MinimumOSVersion CodaReleaseRepository CodaDeveloperName; do
    val="$(/usr/libexec/PlistBuddy -c "Print :$key" "$INFO_PLIST" 2>/dev/null || echo "<unset>")"
    echo "  $key = $val"
  done
fi
