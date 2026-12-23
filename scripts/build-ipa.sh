#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
xcrun --sdk iphoneos --show-sdk-path >/dev/null
out="$PWD/build"
mkdir -p "$out"
xcodebuild -project RideCurrent.xcodeproj -scheme RideCurrent \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$out/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Payload/RideCurrent.app"
mkdir "$stage/Payload"
ditto "$out/DerivedData/Build/Products/Release-iphoneos/RideCurrent.app" "$app"
test -x "$app/RideCurrent"
lipo -verify_arch arm64 "$app/RideCurrent"
plutil -extract NSBluetoothAlwaysUsageDescription raw "$app/Info.plist" >/dev/null
if [[ -e "$app/embedded.mobileprovision" || -e "$app/_CodeSignature" ]] || codesign -d "$app" 2>/dev/null; then
  echo '检测到签名或描述文件，终止打包。' >&2
  exit 1
fi
ipa=RideCurrent-unsigned.ipa
ditto -c -k --norsrc --keepParent "$stage/Payload" "$stage/$ipa"
unzip -tq "$stage/$ipa"
mv "$stage/$ipa" "$out/$ipa"
cd "$out"
shasum -a 256 "$ipa" | tee "$ipa.sha256"
echo "已生成 $PWD/$ipa"
