#!/bin/bash
# Builds a sandboxed copy of screc with an identity of its own, for
#   node tools/live-e2e/run.mjs --suite app
#
#   tools/live-e2e/testapp.sh <scratch folder>     prints the path of the app
#
# Never launch a test build without the sandbox: at launch screc looks for footage to
# recover, and unsandboxed that is the user's own.
set -euo pipefail
scratch="${1:?scratch folder}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
xcodebuild -project screc.xcodeproj -scheme screc -configuration Debug \
  -derivedDataPath "$scratch/dd" -jobs 2 CODE_SIGN_IDENTITY=- build > "$scratch/testapp.log" 2>&1 \
  || { grep -E "error:|BUILD" "$scratch/testapp.log" >&2; exit 1; }
app="$scratch/livetest.app"
rm -rf "$app"
cp -R "$scratch/dd/Build/Products/Debug/screc.app" "$app"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier app.screc.livetest" "$app/Contents/Info.plist"
codesign -f --deep -s - --entitlements Config/screc-mas.entitlements "$app" 2>> "$scratch/testapp.log"
codesign -d --entitlements - "$app" 2>&1 | grep -q app-sandbox || { echo "not sandboxed" >&2; exit 1; }
echo "$app"
