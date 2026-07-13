#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP="ClaudeTray.app"
rm -rf "$APP" ClaudeTray

swiftc main.swift -O -o ClaudeTray -framework Cocoa

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
[ -f coffee.JPG ] && cp coffee.JPG "$APP/Contents/Resources/coffee.jpg"
mv ClaudeTray "$APP/Contents/MacOS/ClaudeTray"

echo "Built $(pwd)/$APP"
echo "Run:  open $APP        (or ./$APP/Contents/MacOS/ClaudeTray --selftest)"
