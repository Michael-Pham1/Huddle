#!/bin/zsh
# Runs the layout tests (Tests/main.swift against Sources/Layout.swift and the constants it uses).
set -euo pipefail
src=${0:A:h}
swiftc=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc
[[ -x $swiftc ]] || swiftc=$(xcrun --find swiftc)
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
[[ -d $sdk ]] || sdk=$(xcrun --sdk macosx --show-sdk-path)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
"$swiftc" -swift-version 5 -sdk "$sdk" -module-cache-path "$tmp/mc" -target arm64-apple-macos14.0 \
  "$src/Sources/Prefs.swift" "$src/Sources/Layout.swift" "$src/Tests/main.swift" -o "$tmp/tests"
"$tmp/tests"
