#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP="ClaudeTray.app"
rm -rf "$APP" ClaudeTray

swiftc main.swift -O -o ClaudeTray -framework Cocoa

mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
mv ClaudeTray "$APP/Contents/MacOS/ClaudeTray"

echo "Built $(pwd)/$APP"
echo "Run:  open $APP        (or ./$APP/Contents/MacOS/ClaudeTray --selftest)"
