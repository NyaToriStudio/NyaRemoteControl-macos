#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(tr -d '[:space:]' < VERSION)"
ARCH="$(uname -m)"
APP_DIR="$ROOT/dist/NyaRemoteControl.app"
OUT_DIR="$ROOT/release"
DMG_NAME="NyaRemoteControl_${VERSION}_macos-${ARCH}.dmg"

if [ ! -d "$APP_DIR" ]; then
    "$ROOT/scripts/build-app.sh"
fi

mkdir -p "$OUT_DIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R "$APP_DIR" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT_DIR/$DMG_NAME" "$OUT_DIR/$DMG_NAME.sha256"
hdiutil create -volname "NyaRemoteControl" -srcfolder "$STAGE" -ov -format UDZO "$OUT_DIR/$DMG_NAME"

KEYCHAIN_ARGS=()
FIND_ID_ARGS=()
if [ -n "${CODESIGN_KEYCHAIN:-}" ]; then
    KEYCHAIN_ARGS=(--keychain "$CODESIGN_KEYCHAIN")
    FIND_ID_ARGS=("$CODESIGN_KEYCHAIN")
fi

SIGN_ID="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(security find-identity -v -p codesigning "${FIND_ID_ARGS[@]}" 2>/dev/null \
        | awk -F'"' '/Developer ID Application/ { print $2; exit }' || true)"
fi

NOTARY_PROFILE="${NOTARY_PROFILE:-nya-notary}"

if [ -n "$SIGN_ID" ]; then
    echo "==> Signing DMG with identity: $SIGN_ID ..."
    codesign --force --timestamp "${KEYCHAIN_ARGS[@]}" --sign "$SIGN_ID" "$OUT_DIR/$DMG_NAME"

    if [ "${SKIP_NOTARIZE:-0}" != "1" ]; then
        echo "==> Submitting DMG for Apple notarization (profile: $NOTARY_PROFILE)..."
        NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE" --wait)
        if [ -n "${NOTARY_KEYCHAIN:-}" ]; then
            NOTARY_ARGS+=(--keychain "$NOTARY_KEYCHAIN")
        fi
        xcrun notarytool submit "$OUT_DIR/$DMG_NAME" "${NOTARY_ARGS[@]}"

        echo "==> Stapling notarization ticket to DMG (and local .app)..."
        xcrun stapler staple "$OUT_DIR/$DMG_NAME"
        xcrun stapler staple "$APP_DIR" || true

        echo "==> Verifying Gatekeeper assessment..."
        spctl -a -vvv -t open --context context:primary-signature "$OUT_DIR/$DMG_NAME"
    else
        echo "==> Skipping notarization because SKIP_NOTARIZE=1"
    fi
else
    echo "==> No 'Developer ID Application' certificate found; skipping DMG signing & notarization."
fi

(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256")
echo "==> Packaged: $OUT_DIR/$DMG_NAME"
