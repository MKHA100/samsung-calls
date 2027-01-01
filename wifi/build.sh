#!/bin/sh
set -e
cd "$(dirname "$0")"
SDK="$HOME/Library/Android/sdk"
JAR="$SDK/platforms/android-37.0/android.jar"
rm -rf build/server && mkdir -p build/server
javac -nowarn -source 8 -target 8 -bootclasspath "$JAR:$SDK/build-tools/36.0.0/core-lambda-stubs.jar" -d build/server CallServer.java
"$SDK/build-tools/36.0.0/d8" --min-api 31 --lib "$JAR" --output build/server.jar build/server/*.class
swiftc -swift-version 5 main.swift -o wifi-calls \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
