---
name: build-ios-ipa
description: >-
  Build a universal / TrollStore iOS Release .ipa for CodaIOS (never
  certificate-signed; always ad-hoc / ldid pseudo-signed with Keychain + Siri
  entitlements and no embedded.mobileprovision) and sync it to iCloud Drive by
  default unless the user asks not to sync. Use only when the user explicitly
  asks to compile or package an IPA (e.g. "编译 ipa" or "编译 ipa，不同步").
---

# Build iOS Release IPA

## Rules

- **Never certificate-sign the IPA** (do not use `Scripts/sign-ios-ipa.sh` or `cert.zip`; never embed `embedded.mobileprovision`).
- **Always run `Scripts/prepare-trollstore-ipa.sh`** to apply ad-hoc / ldid pseudo-signing with the minimal universal entitlements (for TrollStore direct install and resigning tools like Feather / ESign / AltStore / Sideloadly). Never skip it, otherwise TrollStore installs will miss `com.apple.developer.siri` ("当前证书受限").
- The embedded entitlements **must always include all three** entries matching the app's `CFBundleIdentifier`:
  1. `application-identifier` (`<bundle-id>`)
  2. `keychain-access-groups` (`["<bundle-id>"]`) — omitting this causes iOS Keychain `-34018` (`errSecMissingEntitlement`), logging out all accounts and failing to save credentials.
  3. `com.apple.developer.siri` (`true`) — required for Control Center media suggestions / Siri on TrollStore.
- Always verify the embedded entitlements with `codesign -d --entitlements -` before zipping the IPA.
- **Only option is sync vs. no-sync**: sync to iCloud Drive by default; skip step 5 when the user asks not to sync (e.g. "不同步").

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

3. Apply universal / TrollStore pseudo-signing (Keychain + Siri entitlements, no `embedded.mobileprovision`) and verify entitlements on `Payload/CodaIOS.app`:
   ```sh
   bash Scripts/prepare-trollstore-ipa.sh /tmp/coda-ios-ipa-payload/Payload/CodaIOS.app
   codesign -d --entitlements - /tmp/coda-ios-ipa-payload/Payload/CodaIOS.app
   ```
   Confirm output contains `application-identifier`, `keychain-access-groups` (both matching `CFBundleIdentifier`), and `com.apple.developer.siri = true`.

4. Package `dist/Coda-iOS-<version>.ipa` inside the sandbox (read `<version>` from `MARKETING_VERSION` in `Sources/iOS&iPadOS/Config/Shared.xcconfig`, e.g. `0.1.705`):
   ```sh
   rm -f dist/Coda-iOS-0.1.705.ipa
   (cd /tmp/coda-ios-ipa-payload && zip -qry /Users/zhay/Desktop/coda/dist/Coda-iOS-0.1.705.ipa Payload)
   ls -lh dist/Coda-iOS-0.1.705.ipa
   ```

5. Sync (overwrite) the generated `.ipa` to iCloud Drive root (`/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/Coda-iOS-<version>.ipa`) unless the user asked not to sync (try sandbox first; if blocked by `Operation not permitted`, retry only this copy step with `BypassSandbox: true` keeping the same `toolSummary`):
   ```sh
   cp -f /Users/zhay/Desktop/coda/dist/Coda-iOS-0.1.705.ipa "/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/Coda-iOS-0.1.705.ipa"
   ls -lh "/Users/zhay/Library/Mobile Documents/com~apple~CloudDocs/Coda-iOS-0.1.705.ipa"
   ```

6. Report the local `dist/` `.ipa` path (and the iCloud Drive `.ipa` path when synced) as clickable `file://` links (URL-encoding spaces as `%20`), bundle identifier, verified entitlements summary, and file size.
