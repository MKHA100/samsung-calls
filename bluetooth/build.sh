#!/bin/sh
set -e
cd "$(dirname "$0")"
swiftc -swift-version 5 main.swift -o samsung-calls \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
