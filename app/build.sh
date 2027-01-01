#!/bin/sh
# Builds "Samsung Calls.app" in this folder.
set -e
cd "$(dirname "$0")"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
# The newest installed versions.
JAR=$(ls -d "$SDK"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -1)
TOOLS=$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)
[ -n "$JAR" ] && [ -n "$TOOLS" ] || { echo "Install an Android SDK platform and build-tools first. See the README." >&2; exit 1; }
# Put your own 512x512 icon in my-logo.png to use it instead. Git ignores that file.
LOGO=logo.png; [ -f my-logo.png ] && LOGO=my-logo.png
APP="build/Samsung Calls.app/Contents"
rm -rf build && mkdir -p build/server "$APP/MacOS" "$APP/Resources"
javac -nowarn -source 8 -target 8 -bootclasspath "$JAR:$TOOLS/core-lambda-stubs.jar" -d build/server CallServer.java PrivateLink.java
"$TOOLS/d8" --min-api 31 --lib "$JAR" --output "$APP/Resources/server.jar" build/server/*.class
swiftc -swift-version 5 -O -target "$(uname -m)-apple-macos15.0" main.swift Phone.swift Finder.swift Watcher.swift Link.swift Pairing.swift Audio.swift CallModel.swift CallView.swift CallScreen.swift PhoneWindow.swift -o "$APP/MacOS/SamsungCalls"
mkdir -p build/AppIcon.iconset
swift Icon.swift "$LOGO" build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Resources/AppIcon.icns"
cp Info.plist "$APP/Info.plist"
codesign --force --sign - "build/Samsung Calls.app"
