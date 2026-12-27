#!/bin/sh
# Builds build/MacEQ.app with the Command Line Tools (no Xcode needed).
set -e
cd "$(dirname "$0")"
APP=build/MacEQ.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc Tools/makeicon.swift -o build/makeicon
build/makeicon build/MacEQ.iconset
iconutil -c icns build/MacEQ.iconset -o "$APP/Contents/Resources/MacEQ.icns"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.4" \
    Sources/*.swift -o "$APP/Contents/MacOS/MacEQ"
codesign --force --sign - "$APP"
echo "Built $APP"

# ./build.sh install  -> copy to /Applications (needed for opening at login)
if [ "$1" = "install" ]; then
    rm -rf /Applications/MacEQ.app
    cp -R "$APP" /Applications/MacEQ.app
    echo "Installed /Applications/MacEQ.app"
fi
