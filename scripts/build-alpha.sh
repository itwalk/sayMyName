#!/bin/zsh
# Build the Apple Silicon, ad hoc signed community image from pinned dependencies.
set -euo pipefail
cd "${0:A:h:h}"
derived=${1:-"$PWD/.build/alpha"}
derived=${derived:A}
products="$derived/Build/Products/Release"
app="$products/SayMyName.app"
checkout="$derived/SourcePackages/checkouts"
linkmap="$derived/Build/Intermediates.noindex/SayMyName.build/Release/SayMyName.build/SayMyName-LinkMap-normal-arm64.txt"
cache="$PWD/.build/asr-headers"
work=$(mktemp -d /private/tmp/saymyname-alpha.XXXXXXXX)
trap '/bin/rm -rf "$work"' EXIT
mkdir -p "$cache" "$work/nlohmann" dist
build=(xcodebuild -scheme SayMyName -configuration Release -destination 'platform=macOS'
  -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile
  CODE_SIGNING_ALLOWED=NO DEAD_CODE_STRIPPING=YES ARCHS=arm64 ONLY_ACTIVE_ARCH=YES LD_GENERATE_MAP_FILE=YES)
# Stage the SwiftPM headers first. Never distribute this intermediate build.
"${build[@]}" build
for pin in sherpa-onnx:1cb484af5e69d3c7803c1eb0b3b5ab8041e0e911 onnxruntime-libs:1fbef5f2a1b5c2691fe9411243f3a8afe9a0b169 argmax-oss-swift:1e2a163736dfa5a198e637ae44c114e1c6d5cc2d swift-argument-parser:6a52f3251125d74daf04fcbd5e6f08a75d074382; do
  repo="$checkout/${pin%%:*}"
  [[ $(git -C "$repo" rev-parse HEAD) == "${pin#*:}" && -z $(git -C "$repo" status --porcelain) ]] || {
    echo "Review dependency and licenses before updating $repo" >&2
    exit 1
  }
done
fetch_header() {
  local file="$cache/$1"
  if [[ ! -f "$file" ]]; then
    curl --disable --proto '=https' --proto-redir '=https' --fail --location --retry 2 "$2" -o "$work/$1"
    mv "$work/$1" "$file"
  fi
  [[ $(shasum -a 256 "$file" | awk '{print $1}') == "$3" ]] || {
    echo "Unexpected SHA-256 for $file" >&2
    exit 1
  }
  if [[ "$1" == *.tar.gz ]]; then
    tar -xzf "$file" -C "$work"
  else
    cp "$file" "$work/nlohmann/json.hpp"
  fi
}
fetch_header json.hpp https://raw.githubusercontent.com/nlohmann/json/v3.12.0/single_include/nlohmann/json.hpp aaf127c04cb31c406e5b04a63f1ae89369fccde6d8fa7cdda1ed4f32dfc5de63
fetch_header kaldi-decoder.tar.gz https://codeload.github.com/k2-fsa/kaldi-decoder/tar.gz/refs/tags/v0.3.0 b9f34cfb4fd3b1344100eead79ef4d37aa15962274b9e3056de345021f76a1b0
fetch_header kaldifst.tar.gz https://codeload.github.com/k2-fsa/kaldifst/tar.gz/refs/tags/v1.8.0 3f247b7e5a2409071202f5e2bc6200060f66728c0a3443c03923ad2723e040b3
fetch_header openfst.tar.gz https://codeload.github.com/csukuangfj/openfst/tar.gz/refs/tags/v1.8.5-2026-07-09 2ff712a32952fcb01d351121a6bc8ccf4fdc6b2aa06ce8df2b3095dedd518c0e
fetch_header eigen.tar.gz https://gitlab.com/libeigen/eigen/-/archive/5.0.1/eigen-5.0.1.tar.gz e9c326dc8c05cd1e044c71f30f1b2e34a6161a3b6ecf445d56b53ff1669e3dec
# Use the unmodified upstream C interface with speech synthesis disabled.
xcrun --sdk macosx clang++ -arch arm64 -c -std=c++17 -O2 -mmacosx-version-min=14.0 \
  -DSHERPA_ONNX_ENABLE_TTS=0 -DSHERPA_ONNX_ENABLE_SPEAKER_DIARIZATION=0 \
  -I "$checkout/sherpa-onnx" -I "$work" -I "$work/kaldifst-1.8.0" -I "$work/eigen-5.0.1" \
  -I "$work/kaldi-decoder-0.3.0" -I "$work/openfst-1.8.5-2026-07-09/src/include" \
  -I "$products/onnxruntime.framework/Headers" "$checkout/sherpa-onnx/sherpa-onnx/c-api/c-api.cc" -o "$work/speech.o"
"${build[@]}" "OTHER_LDFLAGS=\$(inherited) $work/speech.o" build
exe="$app/Contents/MacOS/SayMyName"
[[ $(lipo -archs "$exe") == arm64 ]]
nm "$exe" > "$work/symbols"
grep -q ' _OrtGetApiBase$' "$work/symbols"
grep -q ' _SherpaOnnxCreateOfflineRecognizer$' "$work/symbols"
grep -Fq "$work/speech.o" "$linkmap"
if grep -Ei '(_espeak_|5piper|phonemize|SherpaOnnxC\((c-api\.cc|offline-tts|ucd))' "$linkmap" "$work/symbols" > "$work/unexpected"; then
  echo "Unexpected speech synthesis code in release. Inspect the link map." >&2
  exit 1
fi
mkdir -p "$work/image"
ditto "$app" "$work/image/SayMyName.app"
app="$work/image/SayMyName.app"
res="$app/Contents/Resources"
(cd licenses && shasum -a 256 -c SHA256SUMS)
cp -R licenses LICENSE THIRD_PARTY_NOTICES.md "$res/"
for framework in "$app"/Contents/Frameworks/*.framework(N); do
  codesign --force --sign - "$framework"
done
codesign --force --sign - --options runtime --entitlements SayMyName/SayMyName.entitlements "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$work/image/Applications"
cp docs/install/START-HERE.html "$work/image/START-HERE.html"
cp LICENSE THIRD_PARTY_NOTICES.md "$work/image/"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
name="SayMyName-$version-alpha-arm64.dmg"
hdiutil create -quiet -volname "SayMyName $version Alpha" -srcfolder "$work/image" -format UDZO "$work/$name"
hdiutil verify "$work/$name"
mv "$work/$name" "dist/$name"
cd dist
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
