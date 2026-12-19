#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -f Config/AdvPilot.local.xcconfig ]]; then
  echo "Use a clean checkout without local bridge configuration." >&2
  exit 1
fi
for developer in "${DEVELOPER_DIR:-$(xcode-select -p)}" /Applications/Xcode*.app/Contents/Developer; do
  sdk=$(DEVELOPER_DIR="$developer" xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || true)
  if [[ ${sdk%%.*} =~ ^[0-9]+$ ]] && (( ${sdk%%.*} >= 27 )); then
    export DEVELOPER_DIR="$developer"
    break
  fi
done
if [[ ! ${sdk%%.*} =~ ^[0-9]+$ ]] || (( ${sdk%%.*} < 27 )); then
  echo "This runner needs Xcode with iPhoneOS SDK 27 or newer." >&2
  exit 1
fi
xcodebuild -version
bash Scripts/fetch-muse-pixel.sh
mkdir -p build
stage=$(mktemp -d "$PWD/build/ipa.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
xcodebuild -quiet -project AdvPilot.xcodeproj -scheme AdvPilot -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$stage/DerivedData" CODE_SIGNING_ALLOWED=NO build
mkdir "$stage/Payload"
app="$stage/Payload/AdvPilot.app"
ditto "$stage/DerivedData/Build/Products/Release-iphoneos/AdvPilot.app" "$app"
for bundle in "$app" "$app/PlugIns/AdvPilotWidgets.appex" "$app/PlugIns/AgentFlickKeyboard.appex"; do
  executable=$(plutil -extract CFBundleExecutable raw "$bundle/Info.plist")
  lipo -verify_arch arm64 "$bundle/$executable"
done
cp LICENSE NOTICE THIRD_PARTY_NOTICES.md "$app/"
(cd "$stage" && zip -qry MuseDive-unsigned.ipa Payload)
python3 Scripts/check-ipa.py "$stage/MuseDive-unsigned.ipa"
mv "$stage/MuseDive-unsigned.ipa" build/
(cd build && shasum -a 256 MuseDive-unsigned.ipa | tee MuseDive-unsigned.ipa.sha256)
