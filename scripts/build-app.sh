#!/usr/bin/env bash
#
# Builds dist/JiraMCP.app (and a zip of it) from source.
#
# Environment (all optional):
#   CODESIGN_IDENTITY  Name of a code-signing certificate in your keychain:
#                      - "Developer ID Application: Name (TEAMID)" for a release
#                        that Gatekeeper accepts (paid Apple Developer Program);
#                      - or a free self-signed certificate (e.g. "Jira MCP Local"),
#                        which keeps the app's identity stable between builds so
#                        Keychain "Always Allow" survives updates.
#                      Without it the app is ad-hoc signed, which is fine for
#                      apps you build yourself.
#   NOTARY_PROFILE     notarytool keychain profile; if set (with a Developer ID
#                      identity) the app is notarized and stapled.
#   UNIVERSAL          1 = build for Apple silicon + Intel (needs full Xcode),
#                      0 = this Mac's architecture only. Default: auto.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

APP_NAME="JiraMCP"
DISPLAY_NAME="Jira MCP"
BUNDLE_ID="local.jiramcp.JiraMCP"
VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
DIST="$ROOT/dist"
APP="$DIST/$APP_NAME.app"

if [[ "$(uname)" != "Darwin" ]]; then
  echo "error: the app can only be built on macOS." >&2
  exit 1
fi

# Keep Version.swift in sync with VERSION.
if ! grep -q "\"$VERSION\"" Sources/JiraMCPCore/Support/Version.swift; then
  echo "error: VERSION ($VERSION) does not match Sources/JiraMCPCore/Support/Version.swift" >&2
  exit 1
fi

# --- Compile ---------------------------------------------------------------
if [[ -z "${UNIVERSAL:-}" ]]; then
  if xcode-select -p 2>/dev/null | grep -q "Xcode"; then UNIVERSAL=1; else UNIVERSAL=0; fi
fi
BUILD_ARGS=(-c release --product "$APP_NAME")
if [[ "$UNIVERSAL" == "1" ]]; then
  BUILD_ARGS+=(--arch arm64 --arch x86_64)
  echo "==> Building universal binary (Apple silicon + Intel)…"
else
  echo "==> Building for $(uname -m)…"
fi
swift build "${BUILD_ARGS[@]}"
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"

# --- Assemble the bundle ----------------------------------------------------
echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# NSAppTransportSecurity / NSAllowsArbitraryLoads: macOS App Transport Security
# blocks plain http:// connections from app bundles. This exception exists only
# so that a self-hosted Jira the user has explicitly entered as http:// keeps
# working (the app warns and asks for confirmation before saving such an
# address). The MCP server only ever connects to the one Jira address
# configured in settings, and tool calls cannot send requests elsewhere. The
# menu bar app additionally contacts GitHub, over HTTPS only, to update itself.
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key><true/>
  </dict>
  <key>NSHumanReadableCopyright</key><string>Jira MCP. Not affiliated with Atlassian or Anthropic.</string>
</dict>
</plist>
PLIST

# App icon (cosmetic; never fails the build).
ICON_WORK="$(mktemp -d)"
if swift scripts/make-icon.swift "$ICON_WORK/AppIcon.iconset" >/dev/null 2>&1 \
   && iconutil -c icns "$ICON_WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null; then
  echo "==> Added app icon"
else
  echo "    (skipped app icon)"
fi
rm -rf "$ICON_WORK"

# --- Sign ---------------------------------------------------------------------
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  # No -v: self-signed certificates are listed as "not trusted" but sign fine.
  if ! security find-identity -p codesigning | grep -qF "\"$CODESIGN_IDENTITY\""; then
    echo "error: no code-signing certificate named \"$CODESIGN_IDENTITY\" in your keychain." >&2
    echo "       Check the name with: security find-identity -p codesigning" >&2
    exit 1
  fi
  if [[ "$CODESIGN_IDENTITY" == "Developer ID Application:"* ]]; then
    echo "==> Signing with $CODESIGN_IDENTITY (hardened runtime, secure timestamp)"
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP"
  else
    # Apple's timestamp service only accepts Apple-issued certificates.
    echo "==> Signing with self-signed certificate \"$CODESIGN_IDENTITY\""
    codesign --force --options runtime --timestamp=none --sign "$CODESIGN_IDENTITY" "$APP"
  fi
else
  echo "==> Ad-hoc signing (set CODESIGN_IDENTITY for Developer ID signing)"
  codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"

# --- Notarize (optional) --------------------------------------------------------
ZIP="$DIST/$APP_NAME-$VERSION.zip"
rm -f "$ZIP"
if [[ -n "${NOTARY_PROFILE:-}" && "${CODESIGN_IDENTITY:-}" == "Developer ID Application:"* ]]; then
  echo "==> Notarizing"
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  rm -f "$ZIP"
fi
ditto -c -k --keepParent "$APP" "$ZIP"

echo
echo "Built: $APP"
echo "Zip:   $ZIP"
