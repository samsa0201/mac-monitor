#!/bin/zsh
# ./build.sh        tạo build/Dọn Mac.app
# ./build.sh install  build rồi thay bản trong /Applications
# ./build.sh dmg  build rồi đóng gói build/Don-Mac-<phiên bản>.dmg
# ./build.sh test   chạy kiểm thử trong thư mục tạm
set -e
cd "${0:A:h}"
mkdir -p build
if [[ "$1" == test ]]; then
  swiftc -swift-version 5 Sources/Core.swift Sources/Startup.swift Sources/Processes.swift Sources/Power.swift Sources/ChipPower.swift Tests/main.swift -o build/tests
  exec ./build/tests
fi
APP="build/Dọn Mac.app"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DonMac</string>
<key>CFBundleIdentifier</key><string>local.donmac</string>
<key>CFBundleName</key><string>Dọn Mac</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>To read and change the list of apps that open at login.</string>
<key>NSDownloadsFolderUsageDescription</key><string>To find old .dmg and .pkg installers.</string>
</dict></plist>
P
swiftc -swift-version 5 -O -parse-as-library -target "$(uname -m)-apple-macos14.0" Sources/*.swift -o "$APP/Contents/MacOS/DonMac"
codesign --force --sign - "$APP"
echo "Xong: $PWD/$APP"
if [[ "$1" == install ]]; then
  DEST="/Applications/Dọn Mac.app"
  pkill -x DonMac || true
  sleep 1
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  open -g "$DEST"   # không giành màn hình
  echo "Đã cài: $DEST"
fi
if [[ "$1" == dmg ]]; then
  VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
  STAGE=$(mktemp -d)
  ditto "$APP" "$STAGE/Dọn Mac.app"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -quiet -ov -volname "Dọn Mac" -srcfolder "$STAGE" -format UDZO "build/Don-Mac-$VERSION.dmg"
  rm -rf "$STAGE"
  echo "Xong: $PWD/build/Don-Mac-$VERSION.dmg"
fi
