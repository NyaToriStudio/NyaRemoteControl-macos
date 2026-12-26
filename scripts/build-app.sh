#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(tr -d '[:space:]' < VERSION)"
APP_DIR="$ROOT/dist/NyaRemoteControl.app"

echo "==> 1. Building common/web frontend..."
(cd "$ROOT/../common/web" && npm run build)

echo "==> 2. Building Rust core static library, host daemon & nya-server CLI..."
MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --release -p nya-macos-core -p nya-host-daemon -p nya-server

echo "==> 3. Building Swift app & host agent..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"

echo "==> 4. Assembling $APP_DIR ..."
rm -rf "$APP_DIR"
AGENT_APP_DIR="$APP_DIR/Contents/Helpers/NyaHostAgent.app"
mkdir -p "$APP_DIR/Contents/MacOS" \
         "$APP_DIR/Contents/Helpers" \
         "$AGENT_APP_DIR/Contents/MacOS" \
         "$AGENT_APP_DIR/Contents/Resources" \
         "$APP_DIR/Contents/Resources/web" \
         "$APP_DIR/Contents/Resources/Launchd" \
         "$APP_DIR/Contents/Resources/CupsBackend"

cp "$BIN_DIR/NyaRemoteControl" "$APP_DIR/Contents/MacOS/NyaRemoteControl"
cp "$BIN_DIR/nya-host-agent" "$AGENT_APP_DIR/Contents/MacOS/nya-host-agent"
ln -sf "NyaHostAgent.app/Contents/MacOS/nya-host-agent" "$APP_DIR/Contents/Helpers/nya-host-agent"
cp "$ROOT/target/release/nya-host-daemon" "$APP_DIR/Contents/Helpers/nya-host-daemon"
cp "$ROOT/target/release/nya-server" "$APP_DIR/Contents/Helpers/nya-server"
cp -R "$ROOT/../common/web/dist/"* "$APP_DIR/Contents/Resources/web/"
cp "$ROOT/macos/Launchd/"*.plist "$APP_DIR/Contents/Resources/Launchd/"
cp "$ROOT/macos/CupsBackend/nyaremote-pdf" "$APP_DIR/Contents/Resources/CupsBackend/"
chmod +x "$APP_DIR/Contents/Resources/CupsBackend/nyaremote-pdf"
if [ -f "$ROOT/macos/Resources/AppIcon.icns" ]; then
    cp "$ROOT/macos/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
    cp "$ROOT/macos/Resources/AppIcon.icns" "$AGENT_APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$AGENT_APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>NyaRemoteControl Host Agent</string>
    <key>CFBundleDisplayName</key>
    <string>NyaRemoteControl 被控端采集服务</string>
    <key>CFBundleIdentifier</key>
    <string>com.nyaremote.host.agent</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleExecutable</key>
    <string>nya-host-agent</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>允许远程控制端查看此 Mac 的屏幕画面与系统声音</string>
</dict>
</plist>
EOF

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>NyaRemoteControl</string>
    <key>CFBundleDisplayName</key>
    <string>NyaRemoteControl</string>
    <key>CFBundleIdentifier</key>
    <string>com.nyaremote.client</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleExecutable</key>
    <string>NyaRemoteControl</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.nyaremote.pair</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>nyaremote</string>
            </array>
        </dict>
    </array>
    <key>NSMicrophoneUsageDescription</key>
    <string>将本机麦克风声音传送到远程被控电脑</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>允许远程控制端查看此 Mac 的屏幕画面与系统声音</string>
</dict>
</plist>
EOF

KEYCHAIN_ARGS=()
FIND_ID_ARGS=()
if [ -n "${CODESIGN_KEYCHAIN:-}" ]; then
    KEYCHAIN_ARGS=(--keychain "$CODESIGN_KEYCHAIN")
    FIND_ID_ARGS=("$CODESIGN_KEYCHAIN")
fi

SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
    # Prefer Developer ID Application for distribution + notarization, then fall back to local dev certs
    # so macOS TCC (Screen Recording / Accessibility) permissions survive app updates.
    SIGN_ID="$(security find-identity -v -p codesigning "${FIND_ID_ARGS[@]}" 2>/dev/null \
        | awk -F'"' '/Developer ID Application/ { print $2; exit }' || true)"
fi
if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(security find-identity -v -p codesigning "${FIND_ID_ARGS[@]}" 2>/dev/null \
        | awk -F'"' '/Apple Development|NyaRemoteControl/ { print $2; exit }' || true)"
fi

APP_ENTITLEMENTS="$ROOT/macos/Entitlements/NyaRemoteControl.entitlements"
AGENT_ENTITLEMENTS="$ROOT/macos/Entitlements/NyaHostAgent.entitlements"

if [ -z "$SIGN_ID" ]; then
    SIGN_ID="-"
    echo "==> 5. Ad-hoc codesigning bundle (tip: install a 'Developer ID Application' cert or set CODESIGN_IDENTITY)..."
    SIGN_ARGS=(--force --sign "$SIGN_ID")
else
    echo "==> 5. Codesigning bundle with identity: $SIGN_ID (Hardened Runtime + timestamp)..."
    SIGN_ARGS=(--force --options runtime --timestamp "${KEYCHAIN_ARGS[@]}" --sign "$SIGN_ID")
fi

# Sign strictly inside-out so nested binaries and helper bundles seal properly.
codesign "${SIGN_ARGS[@]}" "$APP_DIR/Contents/Helpers/nya-host-daemon"
codesign "${SIGN_ARGS[@]}" "$APP_DIR/Contents/Helpers/nya-server"
codesign "${SIGN_ARGS[@]}" --entitlements "$AGENT_ENTITLEMENTS" "$AGENT_APP_DIR"
codesign "${SIGN_ARGS[@]}" --entitlements "$APP_ENTITLEMENTS" "$APP_DIR"

echo "==> 6. Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "==> Done: $APP_DIR"
