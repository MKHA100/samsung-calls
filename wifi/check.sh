#!/bin/sh
# Builds the read-only call audio check and runs it on the connected phone.
set -e
cd "$(dirname "$0")"
SDK="$HOME/Library/Android/sdk"
ADB="$SDK/platform-tools/adb"
JAR="$SDK/platforms/android-37.0/android.jar"
mkdir -p build
javac -nowarn -source 8 -target 8 -bootclasspath "$JAR" -d build Probe.java 2>/dev/null
"$SDK/build-tools/36.0.0/d8" --min-api 30 --lib "$JAR" --output build/probe.jar build/Probe.class
[ "$1" = "--build-only" ] && exit 0
"$ADB" get-state >/dev/null
"$ADB" push build/probe.jar /data/local/tmp/callprobe.jar >/dev/null
"$ADB" shell CLASSPATH=/data/local/tmp/callprobe.jar app_process / Probe
"$ADB" shell rm /data/local/tmp/callprobe.jar
echo "shell permissions:"
"$ADB" shell dumpsys package com.android.shell | grep -E "(CALL_AUDIO_INTERCEPTION|CAPTURE_AUDIO_OUTPUT|MODIFY_PHONE_STATE|ANSWER_PHONE_CALLS): granted" | sort -u
