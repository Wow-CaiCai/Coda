#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-CodaIOS.app> [path-to-cert.zip]" >&2
  exit 1
fi

APP_PATH="$1"
CERT_ZIP="${2:-/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/cert.zip}"

if [[ ! -d "$APP_PATH" ]]; then
  echo "App bundle not found: $APP_PATH" >&2
  exit 1
fi

if [[ ! -f "$CERT_ZIP" ]]; then
  echo "Certificate archive not found: $CERT_ZIP" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d /tmp/coda-ios-sign.XXXXXX)"
TEMP_KEYCHAIN="$WORK_DIR/signing.keychain-db"
KEYCHAIN_PASS="$(uuidgen)"

ORIG_KEYCHAINS=()
while IFS= read -r line; do
  [[ -n "$line" ]] && ORIG_KEYCHAINS+=("$line")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/')

cleanup() {
  if [[ ${#ORIG_KEYCHAINS[@]} -gt 0 ]]; then
    security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" >/dev/null 2>&1 || true
  fi
  security delete-keychain "$TEMP_KEYCHAIN" >/dev/null 2>&1 || true
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

unzip -oq "$CERT_ZIP" -d "$WORK_DIR/cert"

CERT_P12="$(find "$WORK_DIR/cert" -maxdepth 2 -name '*.p12' | head -n 1)"
CERT_PROV="$(find "$WORK_DIR/cert" -maxdepth 2 -name '*.mobileprovision' | head -n 1)"
PASS_FILE="$(find "$WORK_DIR/cert" -maxdepth 2 -name '*.txt' | head -n 1)"

if [[ -z "$CERT_P12" || -z "$CERT_PROV" || -z "$PASS_FILE" ]]; then
  echo "cert.zip must contain .p12, .mobileprovision, and a password .txt file" >&2
  exit 1
fi

P12_PASS="$(tr -d '\r\n' < "$PASS_FILE")"

security create-keychain -p "$KEYCHAIN_PASS" "$TEMP_KEYCHAIN"
security set-keychain-settings -lut 3600 "$TEMP_KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASS" "$TEMP_KEYCHAIN"

if [[ ${#ORIG_KEYCHAINS[@]} -gt 0 ]]; then
  security list-keychains -d user -s "$TEMP_KEYCHAIN" "${ORIG_KEYCHAINS[@]}"
else
  security list-keychains -d user -s "$TEMP_KEYCHAIN"
fi

security import "$CERT_P12" -k "$TEMP_KEYCHAIN" -P "$P12_PASS" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASS" "$TEMP_KEYCHAIN" >/dev/null

SIGN_ID="$(security find-identity -v -p codesigning "$TEMP_KEYCHAIN" | awk '/1\)/ {print $2; exit}' || true)"
if [[ -z "$SIGN_ID" ]]; then
  WWDR_CACHE="/tmp/coda-apple-wwdrg3.cer"
  if [[ ! -s "$WWDR_CACHE" ]]; then
    curl -fsSL "http://certs.apple.com/wwdrg3.der" -o "$WWDR_CACHE" \
      || curl -fsSL "https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer" -o "$WWDR_CACHE"
  fi
  security import "$WWDR_CACHE" -k "$TEMP_KEYCHAIN" -T /usr/bin/codesign >/dev/null 2>&1 || true
  SIGN_ID="$(security find-identity -v -p codesigning "$TEMP_KEYCHAIN" | awk '/1\)/ {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_ID" ]]; then
  echo "No valid code signing identity found in $CERT_P12" >&2
  exit 1
fi

cp -f "$CERT_PROV" "$APP_PATH/embedded.mobileprovision"
security cms -D -i "$CERT_PROV" > "$WORK_DIR/profile.plist"
/usr/libexec/PlistBuddy -x -c 'Print :Entitlements' "$WORK_DIR/profile.plist" > "$WORK_DIR/entitlements.plist"

if [[ -d "$APP_PATH/Frameworks" ]]; then
  shopt -s nullglob
  for item in "$APP_PATH/Frameworks"/*.dylib "$APP_PATH/Frameworks"/*.framework; do
    codesign --force --sign "$SIGN_ID" --keychain "$TEMP_KEYCHAIN" --timestamp=none "$item"
  done
  shopt -u nullglob
fi

codesign --force --sign "$SIGN_ID" --keychain "$TEMP_KEYCHAIN" --entitlements "$WORK_DIR/entitlements.plist" --timestamp=none "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign -dvv "$APP_PATH" 2>&1 | grep -E "Identifier=|Authority=|TeamIdentifier="
