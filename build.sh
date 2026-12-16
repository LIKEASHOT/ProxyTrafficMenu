#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=12.0
app="build/ProxyTrafficMenu.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
cp Resources/audit.py "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
xcrun swiftc -swift-version 5 -O -module-cache-path "$PWD/build/ModuleCache" Sources/Traffic.swift -o "$app/Contents/MacOS/ProxyTrafficMenu"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/ProxyTrafficMenu" --self-test
echo "Built $app"
