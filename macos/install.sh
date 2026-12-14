#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="$HOME/Applications/prox.app"
id=com.mohiwalla.prox.accounts
previous="$app"
if [[ ! -e "$app" && -d "$HOME/Applications/Prox.app" ]]; then
    previous="$HOME/Applications/Prox.app"
fi
if [[ -e "$previous" && "$(plutil -extract CFBundleIdentifier raw "$previous/Contents/Info.plist")" != "$id" ]]; then
    echo "Another app is using $previous" >&2
    exit 1
fi
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
bundle="$build/prox.app"
mkdir -p "$bundle/Contents/MacOS" "$HOME/Applications"
cp -R Resources "$bundle/Contents/"
target="$(uname -m)-apple-macos14.0"
swiftc -swift-version 6 -target "$target" -O Accounts.swift Brand.swift Popover.swift main.swift -o "$bundle/Contents/MacOS/prox"

# The sandboxed extension cannot read the containing app's preferences.
dashboard=${1:-$(defaults read "$id" DashboardURL 2>/dev/null || echo http://127.0.0.1:8318/dashboard)}
if [[ "$dashboard" == *[@?#]* ]]; then
    echo "Use the dashboard root URL without credentials, query or fragment." >&2
    exit 1
fi
widget="$bundle/Contents/PlugIns/QuotaWidget.appex/Contents"
mkdir -p "$widget/MacOS" "$widget/Resources"
cp Resources/{prox.svg,claude.svg,codex.png,antigravity.png,svgl-license.txt} "$widget/Resources/"
cp WidgetInfo.plist "$widget/Info.plist"
plutil -insert DashboardURL -string "$dashboard" "$widget/Info.plist"
# macOS must bootstrap the extension before calling the Swift Widget entry point.
swiftc -swift-version 6 -target "$target" -application-extension -parse-as-library -O \
    -Xlinker -e -Xlinker _NSExtensionMain \
    Accounts.swift Brand.swift WidgetData.swift Widget.swift -o "$widget/MacOS/QuotaWidget"
codesign --force --sign "${SIGN_IDENTITY:--}" --entitlements Widget.entitlements "${widget%/Contents}"

cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>prox</string>
<key>CFBundleIconFile</key><string>Prox.icns</string>
<key>CFBundleDisplayName</key><string>prox</string>
<key>CFBundleName</key><string>prox</string>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>$id</string>
<key>CFBundleURLSchemes</key><array><string>prox-accounts</string></array>
</dict></array>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.1</string>
<key>CFBundleVersion</key><string>4</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign "${SIGN_IDENTITY:--}" "$bundle"
codesign --verify --deep --strict "$bundle"
if [[ -n "${BUILD_ONLY_DIR:-}" ]]; then
    mkdir -p "$BUILD_ONLY_DIR"
    ditto "$bundle" "$BUILD_ONLY_DIR/prox.app"
    exit 0
fi
if [[ -d "$previous" ]]; then
    # WidgetKit can keep serving the previous executable after the app is replaced.
    # Its command line includes launch arguments supplied by macOS.
    pkill -if "^$previous/Contents/PlugIns/QuotaWidget.appex/Contents/MacOS/QuotaWidget([[:space:]]|$)" || true
    pkill -if "^$previous/Contents/MacOS/prox$" || true
    mv "$previous" "$build/previous.app"
fi
mv "$bundle" "$app" || { mv "$build/previous.app" "$previous"; exit 1; }
if [[ -n "${1:-}" ]]; then
    defaults write "$id" DashboardURL -string "$1"
fi
open "$app"
pluginkit -a "$app/Contents/PlugIns/QuotaWidget.appex"
