---
name: build-ios-ipa
description: >-
  Build an unsigned iOS Release .ipa for CodaIOS by default (sign with iCloud
  Drive cert.zip only when explicitly requested) and sync it to iCloud Drive by
  default. Use only when the user explicitly asks to compile or package an IPA
  (e.g. "编译 ipa").
---

# Build iOS Release IPA

## Steps

1. Remove stale `Coda_CodaCore.bundle` caches before building (macOS periodically deletes old files inside `/tmp` while leaving empty directories behind, which can break `BeatNetBDA.mlmodelc` on incremental builds), compute the next auto-incrementing build number via `Scripts/next-ios-build-number.sh` (starts from `max(100 + git rev-list --count HEAD, dist/.ios-build-number) + 1`, so every compile increments by +1), then build `CodaIOS` in Release mode without Xcode signing, overriding the bundle identifier to `com.iwrpu.bssh` by default unless the user specifies another one (do not modify project config files; try sandbox first, and if blocked by `CoreSimulatorService` or workspace error, retry with `BypassSandbox: true` keeping the same `toolSummary`):
   ```sh
   rm -rf /tmp/coda-ios-ipa-dd/Build/Products/Release-iphoneos/Coda_CodaCore.bundle /tmp/coda-ios-ipa-dd/Build/Products/Release-iphoneos/CodaIOS.app/Coda_CodaCore.bundle
   BUILD_NUMBER=$(bash Scripts/next-ios-build-number.sh)
   xcodebuild -workspace ios/CodaIOS.xcworkspace -scheme CodaIOS -configuration Release -destination generic/platform=iOS -derivedDataPath /tmp/coda-ios-ipa-dd PRODUCT_BUNDLE_IDENTIFIER=com.iwrpu.bssh CURRENT_PROJECT_VERSION="$BUILD_NUMBER" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
   ```

2. Stage `Payload/CodaIOS.app` inside the sandbox:
   ```sh
   rm -rf /tmp/coda-ios-ipa-payload && mkdir -p /tmp/coda-ios-ipa-payload/Payload dist
   cp -R /tmp/coda-ios-ipa-dd/Build/Products/Release-iphoneos/CodaIOS.app /tmp/coda-ios-ipa-payload/Payload/CodaIOS.app
   ```

3. (Optional — skip by default) Only if the user explicitly requests a signed IPA, sign `Payload/CodaIOS.app` using `/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/cert.zip` via a temporary keychain (try sandbox first and retry with `BypassSandbox: true` if iCloud Drive read / keychain fails in sandbox):
   ```sh
   bash Scripts/sign-ios-ipa.sh /tmp/coda-ios-ipa-payload/Payload/CodaIOS.app
   ```

4. Package `dist/Coda-iOS-<version>.ipa` inside the sandbox (read `<version>` from `MARKETING_VERSION` in `Sources/iOS&iPadOS/Config/Shared.xcconfig`, e.g. `0.1.701`):
   ```sh
   rm -f dist/Coda-iOS-0.1.701.ipa
   (cd /tmp/coda-ios-ipa-payload && zip -qry /Users/zhay/Desktop/coda/dist/Coda-iOS-0.1.701.ipa Payload)
   ls -lh dist/Coda-iOS-0.1.701.ipa
   ```

5. Sync (overwrite) the generated `.ipa` to iCloud Drive root (`/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/Coda-iOS-<version>.ipa`) by default (try sandbox first; if blocked by `Operation not permitted`, retry only this copy step with `BypassSandbox: true` keeping the same `toolSummary`):
   ```sh
   cp -f /Users/zhay/Desktop/coda/dist/Coda-iOS-0.1.701.ipa "/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/Coda-iOS-0.1.701.ipa"
   ls -lh "/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/Coda-iOS-0.1.701.ipa"
   ```

6. Report both the local `dist/` `.ipa` path and the iCloud Drive `.ipa` path (as clickable `file://` links, URL-encoding spaces as `%20`), bundle identifier, signing summary (if signed), and file size.
