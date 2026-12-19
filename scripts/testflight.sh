#!/bin/bash
# Build, export and upload a personal-account TestFlight build of Blink
# (bash + geo combo branch). Runs on macOS with Xcode + rustup installed.
#
# Required env:
#   TEAM_ID            Apple Developer Team ID (10 chars)
# Optional env (defaults derive from BUNDLE_ID or template):
#   BUNDLE_ID          default: net.tharant.blink
#   GROUP_ID           default: $BUNDLE_ID
#   CLOUD_ID           default: $BUNDLE_ID
#   KEYCHAIN_ID1       default: $BUNDLE_ID
#   BUILD_NUMBER       default: UTC timestamp YYYYmmddHHMM
#   SKIP_UPLOAD=1      export .ipa only (no App Store Connect upload)
#   KEEP_WEB_BROWSER=1 keep com.apple.developer.web-browser (normally
#                      requires Apple approval; stripped by default)
#   STRIP_ICLOUD=1     drop iCloud/ubiquity keys (fallback if CloudKit
#                      container provisioning blocks the build)
#   STRIP_PUSH=1       drop aps-environment (fallback if push entitlement
#                      mismatches the distribution profile)
#   ASC_KEY_PATH / ASC_KEY_ID / ASC_ISSUER_ID   App Store Connect API key
#                      (needed for headless automatic signing + upload).
#                      Without them, -allowProvisioningUpdates relies on an
#                      Xcode account already signed in on this Mac.
#
# Nothing here is a secret in the repo: ids come from env at run time and
# developer_setup.xcconfig is git-ignored.
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
  echo "error: testflight.sh must run on macOS with Xcode" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

: "${TEAM_ID:?set TEAM_ID (Apple Developer Team ID)}"
BUNDLE_ID="${BUNDLE_ID:-net.tharant.blink}"
GROUP_ID="${GROUP_ID:-$BUNDLE_ID}"
CLOUD_ID="${CLOUD_ID:-$BUNDLE_ID}"
KEYCHAIN_ID1="${KEYCHAIN_ID1:-$BUNDLE_ID}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
ARCHIVE="$ROOT/build/Blink-testflight.xcarchive"
EXPORT_DIR="$ROOT/build/testflight-export"

for tool in xcodebuild xcrun cargo rustup; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    export PATH="$HOME/.cargo/bin:$PATH"
    command -v "$tool" >/dev/null 2>&1 || { echo "error: required tool '$tool' not found in PATH" >&2; exit 1; }
  fi
done

echo "==> developer_setup.xcconfig (TEAM_ID=$TEAM_ID BUNDLE_ID=$BUNDLE_ID)"
sed -e "s/^TEAM_ID = .*/TEAM_ID = $TEAM_ID/" \
    -e "s/^BUNDLE_ID = .*/BUNDLE_ID = $BUNDLE_ID/" \
    -e "s/^GROUP_ID  = .*/GROUP_ID  = $GROUP_ID/" \
    -e "s/^CLOUD_ID = .*/CLOUD_ID = $CLOUD_ID/" \
    -e "s/^KEYCHAIN_ID1 = .*/KEYCHAIN_ID1 = $KEYCHAIN_ID1/" \
    template_setup.xcconfig > developer_setup.xcconfig

if [ ! -d xcfs/.build ]; then
  echo "==> resolving frameworks"
  ./get_frameworks.sh
fi
if [ ! -d Resources/vim/runtime ]; then
  echo "==> fetching resources"
  ./get_resources.sh
fi
if [ ! -d BashShell/build/blink-bashkit.xcframework ] || [ "${REBUILD_SHELL:-0}" = "1" ]; then
  echo "==> building blink-bashkit xcframework"
  ./scripts/build-bashkit.sh
fi

# Personal-team capability fallback: a patched copy of the app entitlements
# replaces the tracked file for the duration of the build and is restored on
# exit. The extension targets keep their own entitlements (they contain no
# restricted keys).
ENTITLEMENTS="$ROOT/Blink/Blink.entitlements"
ENT_BACKUP="$(mktemp "${TMPDIR:-/tmp}/Blink.entitlements.backup.XXXXXX")"
cp "$ENTITLEMENTS" "$ENT_BACKUP"
restore_entitlements() { cp "$ENT_BACKUP" "$ENTITLEMENTS"; rm -f "$ENT_BACKUP"; }
trap restore_entitlements EXIT

PB=/usr/libexec/PlistBuddy
if [ "${KEEP_WEB_BROWSER:-0}" != "1" ]; then
  echo "==> stripping com.apple.developer.web-browser (personal team has no approval)"
  "$PB" -c "Delete :com.apple.developer.web-browser" "$ENTITLEMENTS" >/dev/null 2>&1 || true
fi
if [ "${STRIP_ICLOUD:-0}" = "1" ]; then
  echo "==> stripping iCloud/ubiquity entitlements (STRIP_ICLOUD=1)"
  for key in com.apple.developer.icloud-container-identifiers \
             com.apple.developer.icloud-services \
             com.apple.developer.ubiquity-container-identifiers \
             com.apple.developer.ubiquity-kvstore-identifier; do
    "$PB" -c "Delete :$key" "$ENTITLEMENTS" >/dev/null 2>&1 || true
  done
fi
if [ "${STRIP_PUSH:-0}" = "1" ]; then
  echo "==> stripping aps-environment (STRIP_PUSH=1)"
  "$PB" -c "Delete :aps-environment" "$ENTITLEMENTS" >/dev/null 2>&1 || true
fi

AUTH_ARGS=()
if [ -n "${ASC_KEY_PATH:-}" ] && [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
  AUTH_ARGS=(-authenticationKeyPath "$ASC_KEY_PATH"
             -authenticationKeyID "$ASC_KEY_ID"
             -authenticationKeyIssuerID "$ASC_ISSUER_ID")
else
  echo "note: ASC key env not set; relying on Xcode account auth for provisioning/upload" >&2
fi

mkdir -p "$ROOT/build"
rm -rf "$ARCHIVE" "$EXPORT_DIR"

echo "==> archiving (Release, build $BUILD_NUMBER)"
xcodebuild -project Blink.xcodeproj -scheme Blink -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  BUNDLE_ID="$BUNDLE_ID" GROUP_ID="$GROUP_ID" CLOUD_ID="$CLOUD_ID" \
  KEYCHAIN_ID1="$KEYCHAIN_ID1" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  -allowProvisioningUpdates "${AUTH_ARGS[@]}" \
  archive

DEST="upload"
if [ "${SKIP_UPLOAD:-0}" = "1" ]; then DEST="export"; fi

EXPORT_PLIST="$ROOT/build/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$DEST</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST

echo "==> exporting (destination=$DEST)"
xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$EXPORT_PLIST" -exportPath "$EXPORT_DIR" \
  -allowProvisioningUpdates "${AUTH_ARGS[@]}"

if [ "$DEST" = "upload" ]; then
  echo "==> uploaded build $BUILD_NUMBER to App Store Connect"
  echo "    Processing takes a few minutes; then add build to TestFlight and assign testers."
else
  echo "==> exported ipa under $EXPORT_DIR (upload manually via Transporter / Xcode Organizer)"
fi
