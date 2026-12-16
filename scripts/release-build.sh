#!/bin/bash
# Build Kelpie for TestFlight from one exact commit, on a clean release branch at its pushed
# head. Builds only; never tags or uploads.
#   release-build.sh <repo worktree on release/x.y.z> <out dir>
set -euo pipefail
REPO=$1
OUT=$2
TEAM_ID=98HL9432XR
SYS_PATH=/usr/bin:/bin:/usr/sbin:/sbin

branch=$(git -C "$REPO" rev-parse --abbrev-ref HEAD)
[[ $branch =~ ^release/[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not on a release/x.y.z branch: $branch" >&2; exit 1; }
[[ -z $(git -C "$REPO" status --porcelain) ]] || { echo "working tree not clean" >&2; exit 1; }
git -C "$REPO" fetch -q origin "$branch"
head=$(git -C "$REPO" rev-parse HEAD)
[[ $head == "$(git -C "$REPO" rev-parse "origin/$branch")" ]] || { echo "HEAD is not origin/$branch" >&2; exit 1; }

. "$(dirname "$0")/asc-key.sh"
auth=(-allowProvisioningUpdates -authenticationKeyPath "$KEY_FILE" -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$ISSUER")

# Only ever delete an output folder this script made (it holds build-info), or an empty or new one.
OUT=$(cd "$(dirname "$OUT")" 2>/dev/null && pwd)/$(basename "$OUT")
repo_abs=$(cd "$REPO" && pwd)
case "$OUT/" in "$HOME/" | "/" | "$repo_abs/"* ) echo "refusing output folder $OUT" >&2; exit 1 ;; esac
case "$repo_abs/" in "$OUT/"* ) echo "refusing output folder $OUT: it contains the repo" >&2; exit 1 ;; esac
if [[ -e $OUT ]]; then
  if [[ -f $OUT/build-info ]] || [[ -z $(ls -A "$OUT") ]]; then rm -rf "$OUT"
  else echo "refusing to delete $OUT: not empty and not a previous build" >&2; exit 1; fi
fi
mkdir -p "$OUT/src"
# Build the commit itself, not the working copy.
git -C "$REPO" archive "$head" | tar -x -C "$OUT/src"
(cd "$OUT/src" && nix shell nixpkgs#xcodegen --command xcodegen generate --quiet)

xcodebuild -project "$OUT/src/Kelpie.xcodeproj" -scheme Kelpie -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$OUT/Kelpie.xcarchive" \
  -skipPackagePluginValidation DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic "${auth[@]}" archive -quiet

cat >"$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>destination</key><string>export</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
env PATH="$SYS_PATH" xcodebuild -exportArchive -archivePath "$OUT/Kelpie.xcarchive" \
  -exportPath "$OUT/export" -exportOptionsPlist "$OUT/ExportOptions.plist" "${auth[@]}" -quiet

ipa="$OUT/export/Kelpie.ipa"
[[ -f $ipa ]] || { echo "no IPA produced" >&2; exit 1; }
mkdir -p "$OUT/check"
unzip -q -o "$ipa" -d "$OUT/check"
plist="$OUT/check/Payload/Kelpie.app/Info.plist"
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
encryption=$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$plist")
ents=$(codesign -d --entitlements - --xml "$OUT/check/Payload/Kelpie.app" 2>/dev/null | plutil -convert json -o - -)
echo "bundle=$bundle version=$version build=$build encryption=$encryption"
# App Attest: TestFlight and App Store builds use production whatever this says (Apple's docs), so
# it's printed, not checked; the capability must be on the App ID or signing fails before here.
echo "$ents" | jq -c '{"application-identifier", "beta-reports-active", "get-task-allow", "aps-environment", "com.apple.developer.devicecheck.appattest-environment"}'
# Fail rather than print: a wrong IPA must never reach the upload.
[[ $bundle == com.kfiducia.kelpie ]] || { echo "wrong bundle id $bundle" >&2; exit 1; }
[[ $version == "${branch#release/}" ]] || { echo "version $version doesn't match $branch" >&2; exit 1; }
[[ $encryption == false ]] || { echo "ITSAppUsesNonExemptEncryption is $encryption" >&2; exit 1; }
[[ $(echo "$ents" | jq -r '."get-task-allow" // false') == false ]] || { echo "get-task-allow is set: not a distribution build" >&2; exit 1; }
[[ $(echo "$ents" | jq -r '."beta-reports-active" // false') == true ]] || { echo "not signed for TestFlight" >&2; exit 1; }
# TestFlight/App Store device tokens are production tokens: a development push entitlement
# would register tokens no Mac can push to.
[[ $(echo "$ents" | jq -r '."aps-environment" // ""') == production ]] || { echo "push is not signed for production" >&2; exit 1; }
notify=$(codesign -d --entitlements - --xml "$OUT/check/Payload/Kelpie.app/PlugIns/KelpieNotify.appex" 2>/dev/null | plutil -convert json -o - - | jq -r '."keychain-access-groups"[0] // ""')
[[ $notify == *com.kfiducia.kelpie.shared ]] || { echo "the notification extension can't reach the shared keychain group" >&2; exit 1; }
# The widgets read the snapshot the app and the notification extension write to the App Group.
group=group.com.kfiducia.kelpie
for part in Kelpie.app Kelpie.app/PlugIns/KelpieNotify.appex Kelpie.app/PlugIns/KelpieWidgets.appex; do
  groups=$(codesign -d --entitlements - --xml "$OUT/check/Payload/$part" 2>/dev/null | plutil -convert json -o - - | jq -r '."com.apple.security.application-groups" // [] | join(" ")')
  [[ " $groups " == *" $group "* ]] || { echo "$part isn't in the App Group $group" >&2; exit 1; }
done
printf 'commit=%s\nipa_sha256=%s\n' "$head" "$(shasum -a 256 "$ipa" | awk '{print $1}')" | tee "$OUT/build-info"
