#!/bin/zsh
# Regenerates the app icon from make-icon.swift (assets/AppIcon.icns, assets/icon.png), or, from make-visuals.swift:
#   visuals   the README images (assets/*.png)
#   dmg       the installer window: its background, and dmg.DS_Store, which holds its size and icon spots. Finder
#             writes that one, so a window opens briefly and macOS may ask to let the terminal control Finder.
#             release.sh only copies the two files.
set -euo pipefail
cd ${0:A:h}/..
swiftc=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc
[[ -x $swiftc ]] || swiftc=$(xcrun --find swiftc)
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
[[ -d $sdk ]] || sdk=$(xcrun --sdk macosx --show-sdk-path)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
script=make-icon; [[ ${1-} == (visuals|dmg) ]] && script=make-visuals
"$swiftc" -sdk "$sdk" -module-cache-path "$tmp/mc" assets/$script.swift -o "$tmp/draw"
case ${1-} in
visuals) "$tmp/draw" assets ;;
dmg)
  [[ ! -e /Volumes/Huddle ]] || { echo "Eject the Huddle disk first."; exit 1 }
  "$tmp/draw" "$tmp" dmg
  tiffutil -cathidpicheck "$tmp/dmg-background.png" "$tmp/dmg-background@2x.png" -out assets/dmg-background.tiff
  mkdir -p "$tmp/stage/Huddle.app" "$tmp/stage/.background"
  cp assets/dmg-background.tiff "$tmp/stage/.background/background.tiff"
  ln -s /Applications "$tmp/stage/Applications"
  hdiutil create -volname Huddle -srcfolder "$tmp/stage" -fs HFS+ -format UDRW -size 20m -quiet "$tmp/layout.dmg"
  hdiutil attach "$tmp/layout.dmg" -noautoopen -quiet
  trap 'hdiutil detach /Volumes/Huddle -quiet || true; rm -rf "$tmp"' EXIT
  osascript <<'AS'
with timeout of 30 seconds
  tell application "Finder"
    tell disk "Huddle"
      open
      set w to container window
      set current view of w to icon view
      set toolbar visible of w to false
      set statusbar visible of w to false
      set pathbar visible of w to false
      set bounds of w to {300, 200, 940, 632}
      set o to icon view options of w
      set arrangement of o to not arranged
      set icon size of o to 112
      set text size of o to 13
      set background picture of o to file ".background:background.tiff"
      set position of item "Huddle.app" of w to {170, 190}
      set position of item "Applications" of w to {470, 190}
      update without registering applications
      delay 1
      close
      -- Finder only saves the size of a window that has been opened with it.
      open
      set bounds of container window to {300, 200, 940, 632}
      delay 1
      close
    end tell
  end tell
end timeout
AS
  # Finder writes the file in steps, the window's size (bwsp) last.
  saved() { LC_ALL=C grep -aq bwsp /Volumes/Huddle/.DS_Store && LC_ALL=C grep -aq icvp /Volumes/Huddle/.DS_Store }
  for i in {1..40}; do saved && break; sleep 0.5; done
  saved || { echo "Finder didn't save the window's size."; exit 1 }
  cp /Volumes/Huddle/.DS_Store assets/dmg.DS_Store ;;
*) "$tmp/draw" ;;
esac
