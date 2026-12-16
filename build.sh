#!/bin/zsh
# Builds Huddle.app next to this script (or at the path given as $1).
set -euo pipefail
src=${0:A:h}
app=${1:-"$src/Huddle.app"}
swiftc=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc
[[ -x $swiftc ]] || swiftc=$(xcrun --find swiftc)
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
[[ -d $sdk ]] || sdk=$(xcrun --sdk macosx --show-sdk-path)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$src/Info.plist" "$app/Contents/Info.plist"
cp "$src/assets/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
"$swiftc" -swift-version 5 -parse-as-library -O -sdk "$sdk" -module-cache-path "$tmp/mc" \
  -target arm64-apple-macos14.0 -framework Carbon "$src"/Sources/*.swift -o "$app/Contents/MacOS/Huddle"
# Identify the app by bundle ID (not by file hash) so Accessibility permission survives rebuilds.
codesign --force --sign - -r='designated => identifier "com.local.huddle"' "$app"
echo "Built $app"
