#!/bin/bash
# Build a development build and install it on a phone (not a release; see README).
#   scripts/device.sh UDID         build, install, launch
#   HERDR_DEVICE_UDID=<udid> scripts/device.sh
# The phone's UDID: `xcrun xctrace list devices` (the id in parentheses).
# Needs Xcode, xcodegen (nix shell nixpkgs#xcodegen) when project.yml changed, and the App Store
# Connect API key (see scripts/asc-key.sh).
# Xcode signs with the App Store Connect API key (no Apple account in Xcode on this Mac), which
# lets it make development profiles with push notifications for the app and its extensions.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEVICE=${1:-${HERDR_DEVICE_UDID:-}}
if [[ -z $DEVICE ]]; then
  echo "usage: scripts/device.sh UDID (or set HERDR_DEVICE_UDID); list phones with: xcrun xctrace list devices" >&2
  exit 2
fi

if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --spec "$ROOT/project.yml" --project "$ROOT" --quiet
fi

. "$ROOT/scripts/asc-key.sh"

xcodebuild -project "$ROOT/Kelpie.xcodeproj" -scheme Kelpie -configuration Release \
  -destination "id=$DEVICE" -derivedDataPath "$ROOT/build" -skipPackagePluginValidation \
  -allowProvisioningUpdates -authenticationKeyPath "$KEY_FILE" -authenticationKeyID "$KEY_ID" \
  -authenticationKeyIssuerID "$ISSUER" build -quiet
xcrun devicectl device install app --device "$DEVICE" "$ROOT/build/Build/Products/Release-iphoneos/Kelpie.app" >/dev/null
xcrun devicectl device process launch --device "$DEVICE" --terminate-existing com.kfiducia.kelpie
