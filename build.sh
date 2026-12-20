#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Battleship Radar.app"
rm -rf build build-obj
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build-obj
cp battleship_radar.mp4 hit.png miss.png fire.gif rocket.wav cannon.wav explosion.wav splash.wav ship_*.png "$APP/Contents/Resources/"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cc -I shortmessage/include -I shortmessage/third_party -c shortmessage/src/shortmessage.c -o build-obj/shortmessage.o
cc -I shortmessage/include -I shortmessage/third_party -c shortmessage/third_party/qrcodegen.c -o build-obj/qrcodegen.o
swiftc -O \
  -import-objc-header BridgingHeader.h \
  -Xcc -I -Xcc "$PWD/shortmessage/include" \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework Vision \
  -framework Security -framework CoreFoundation -framework Network \
  BattleshipRadarApp.swift ShortMessageLink.swift NearbyLink.swift \
  build-obj/shortmessage.o build-obj/qrcodegen.o \
  -o "$APP/Contents/MacOS/BattleshipRadar"
codesign --force --sign - "$APP"
echo "built $APP"
