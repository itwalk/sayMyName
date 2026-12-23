#!/bin/zsh
# For local testing only. This ad hoc image is not notarized.
set -euo pipefail
cd "${0:A:h:h}"
if [[ $# -ne 1 || ! -x "$1/Contents/MacOS/SayMyName" ]]; then
  echo "Usage: scripts/build-local-dmg.sh /absolute/path/to/Release/SayMyName.app" >&2
  exit 2
fi
work="$(mktemp -d /private/tmp/saymyname-image.XXXXXX)"
trap '/bin/rm -rf "${work}"' EXIT
mkdir -p "$work/image" dist
app="$work/image/SayMyName.app"
ditto "$1" "$app"
for framework in "$app"/Contents/Frameworks/*.framework(N); do
  codesign --force --sign - "$framework"
done
codesign --force --sign - --options runtime --entitlements SayMyName/SayMyName.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ln -s /Applications "$work/image/Applications"
cp LICENSE THIRD_PARTY_NOTICES.md "$work/image/"
echo 'Local testing only. Do not redistribute. 仅供本机测试，请勿分发。' > "$work/image/LOCAL-TEST.txt"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
name="SayMyName-${version}-alpha-local-test.dmg"
hdiutil create -quiet -volname "SayMyName Local Test" -srcfolder "$work/image" -format UDZO "$work/$name"
hdiutil verify "$work/$name"
mv "$work/$name" "dist/$name"
cd dist
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
