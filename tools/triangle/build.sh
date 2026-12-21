#!/bin/bash
set -eu
out=${1:?usage: bash build.sh NEW_BUILD_DIRECTORY}
mkdir "$out"
out=$(cd "$out" && pwd -P)
cd "$(dirname "$0")"
mkdir -p "$out/control" "$out/triangle.app/Contents/MacOS"
flags=(-arch x86_64 -mmacosx-version-min=10.14 -fobjc-arc -framework Metal)
xcrun clang "${flags[@]}" -framework Foundation triangle.m -o "$out/control/triangle"
xcrun clang "${flags[@]}" -framework Cocoa paired.m -o "$out/triangle.app/Contents/MacOS/triangle"
plutil -lint Info.plist
cp Info.plist "$out/triangle.app/Contents/"
cp run.sh "$out/"
codesign -f -s - "$out/control/triangle"
codesign -f -s - "$out/triangle.app"
# Keep the signature and executable identical. Only the .app path enters AppKit.
cp -R "$out/triangle.app" "$out/cli.bundle"
codesign --verify --strict "$out/triangle.app"
codesign --verify --strict "$out/cli.bundle"
cmp "$out/triangle.app/Contents/MacOS/triangle" "$out/cli.bundle/Contents/MacOS/triangle"
{
    sw_vers
    xcrun clang --version
    xcrun --show-sdk-version
    shasum -a 256 triangle.m paired.m Info.plist
    cd "$out"
    shasum -a 256 control/triangle {cli.bundle,triangle.app}/Contents/{Info.plist,MacOS/triangle}
    otool -L control/triangle triangle.app/Contents/MacOS/triangle
} > "$out/build.txt"
