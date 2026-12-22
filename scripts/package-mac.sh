#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
build_dir="${BATTERYBRIDGE_BUILD_DIR:-build/release-mac}"
xcodebuild -project BatteryBridgeMac.xcodeproj -scheme BatteryBridgeMac \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$build_dir" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
# Personal release candidate, signed ad hoc for local testing.
ditto -c -k --keepParent "$build_dir/Build/Products/Release/BatteryBridgeMac.app" dist/BatteryBridgeMac.zip
shasum -a 256 dist/BatteryBridgeMac.zip > dist/BatteryBridgeMac.zip.sha256
