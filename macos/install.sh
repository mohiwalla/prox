#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="$HOME/Applications/Prox.app"
id=com.mohiwalla.prox.accounts
if [[ -e "$app" && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" != "$id" ]]; then
    echo "Another app is using $app" >&2
    exit 1
fi
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
bundle="$build/Prox.app"
mkdir -p "$bundle/Contents/MacOS" "$HOME/Applications"
cp -R Resources "$bundle/Contents/"
swiftc -swift-version 6 -target "$(uname -m)-apple-macos14.0" -O Accounts.swift Popover.swift main.swift -o "$bundle/Contents/MacOS/Prox"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>Prox</string>
<key>CFBundleIconFile</key><string>Prox.icns</string>
<key>CFBundleName</key><string>Prox</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign "${SIGN_IDENTITY:--}" "$bundle"
codesign --verify --strict "$bundle"
if [[ -d "$app" ]]; then
    pkill -f "^$app/Contents/MacOS/Prox$" || true
    mv "$app" "$build/previous.app"
fi
mv "$bundle" "$app" || { mv "$build/previous.app" "$app"; exit 1; }
if [[ -n "${1:-}" ]]; then
    defaults write "$id" DashboardURL -string "$1"
fi
open "$app"
