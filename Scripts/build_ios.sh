#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

EXEC_NAME="HunghohoRecoveryIOS"
IPA_NAME="HunghohoRecoveryIOS-unsigned.ipa"
BUILD_DIR="$ROOT_DIR/build"
OBJ_DIR="$BUILD_DIR/obj"
PAYLOAD_DIR="$BUILD_DIR/Payload"
APP_DIR="$PAYLOAD_DIR/$EXEC_NAME.app"
DIST_DIR="$ROOT_DIR/dist"

echo "=================================================="
echo "  Hunghoho Recovery iOS — Unsigned IPA Builder"
echo "=================================================="

rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$OBJ_DIR" "$APP_DIR" "$DIST_DIR"

echo "[1/6] Running macOS host offline C/Obj-C self-tests..."
clang -O2 -Wall -Wextra -Werror=implicit-function-declaration \
  -c Sources/HHAdvertisement.c \
  -o "$BUILD_DIR/host_adv.o"
clang -fobjc-arc -O2 -Wall -Wextra -Werror=implicit-function-declaration \
  Tests/offline_selftest.m \
  Sources/HHRecoveryEngine.m \
  "$BUILD_DIR/host_adv.o" \
  -framework Foundation -framework CoreFoundation \
  -o "$BUILD_DIR/offline_selftest"
"$BUILD_DIR/offline_selftest"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[2/6] Compiling C & Objective-C modules (arm64 / iOS 16.0+)..."
echo "      iPhoneOS SDK: $SDK"

xcrun --sdk iphoneos clang -arch arm64 \
  -isysroot "$SDK" \
  -mios-version-min=16.0 \
  -O2 -Wall -Wextra -Werror=implicit-function-declaration \
  -c Sources/HHAdvertisement.c \
  -o "$OBJ_DIR/HHAdvertisement.o"

xcrun --sdk iphoneos clang -arch arm64 \
  -isysroot "$SDK" \
  -mios-version-min=16.0 \
  -fobjc-arc -O2 -Wall -Wextra -Werror=implicit-function-declaration \
  -c Sources/HHRecoveryEngine.m \
  -o "$OBJ_DIR/HHRecoveryEngine.o"

echo "[3/6] Compiling & linking SwiftUI app (arm64 / iOS 16.0+)..."
xcrun --sdk iphoneos swiftc \
  -O -swift-version 5 -parse-as-library \
  -target arm64-apple-ios16.0 \
  -sdk "$SDK" \
  -import-objc-header Sources/HHBridge.h \
  -framework SwiftUI \
  -framework CoreBluetooth \
  -framework UIKit \
  -framework Foundation \
  -framework CoreFoundation \
  Sources/App.swift \
  Sources/BLEManager.swift \
  Sources/RootView.swift \
  Sources/SKDiagnostics.swift \
  "$OBJ_DIR/HHAdvertisement.o" \
  "$OBJ_DIR/HHRecoveryEngine.o" \
  -o "$APP_DIR/$EXEC_NAME"

echo "[4/6] Copying Info.plist, PkgInfo, and generating AppIcon sizes..."
cp Resources/Info.plist "$APP_DIR/Info.plist"
printf 'APPL????' > "$APP_DIR/PkgInfo"

if [ -f Resources/AppIcon.png ]; then
  sips -z 120 120 Resources/AppIcon.png --out "$APP_DIR/AppIcon60x60@2x.png" >/dev/null
  sips -z 180 180 Resources/AppIcon.png --out "$APP_DIR/AppIcon60x60@3x.png" >/dev/null
  sips -z 152 152 Resources/AppIcon.png --out "$APP_DIR/AppIcon76x76@2x~ipad.png" >/dev/null
  sips -z 167 167 Resources/AppIcon.png --out "$APP_DIR/AppIcon83.5x83.5@2x~ipad.png" >/dev/null
  sips -z 1024 1024 Resources/AppIcon.png --out "$APP_DIR/AppIcon1024.png" >/dev/null
fi

echo "[5/6] Verifying bundle integrity & linked libraries..."
plutil -lint "$APP_DIR/Info.plist"
file "$APP_DIR/$EXEC_NAME"
otool -L "$APP_DIR/$EXEC_NAME"

if otool -L "$APP_DIR/$EXEC_NAME" | grep -q "PrivateFrameworks"; then
  echo "ERROR: Binary unexpectedly hard-linked a PrivateFramework!" >&2
  exit 1
fi

echo "[6/6] Packaging unsigned IPA..."
(cd "$BUILD_DIR" && zip -qry "$DIST_DIR/$IPA_NAME" Payload)
shasum -a 256 "$DIST_DIR/$IPA_NAME" | tee "$DIST_DIR/$IPA_NAME.sha256"

echo ""
echo "DONE: $DIST_DIR/$IPA_NAME"
echo "Install using Sideloadly, AltStore, ESign, or TrollStore."
