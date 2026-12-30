#!/bin/sh
# Builds screc for this Mac.
#
#   tools/build-app.sh DERIVED [SETTING=value…]
#
# The app is then at DERIVED/Build/Products/Release/screc.app. screc runs this script of
# the new version when it updates itself (screc/Core/Updater.swift), so that version
# decides how it is built. Where the app ends up must stay as it is: older ones rely on it.
[ -n "$1" ] || { sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 2; }
derived=$1; shift
cd "$(dirname "$0")/.." || exit 1
command -v xcodegen >/dev/null || { echo "error: XcodeGen is missing: brew install xcodegen"; exit 1; }
xcodegen generate --quiet || exit 1
exec xcodebuild -project screc.xcodeproj -scheme screc -configuration Release \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" \
  ONLY_ACTIVE_ARCH=YES CURRENT_PROJECT_VERSION="$(date -u +%Y%m%d%H%M)" "$@" build
