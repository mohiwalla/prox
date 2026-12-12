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
swiftc -swift-version 6 -target "$(uname -m)-apple-macos14.0" -O Accounts.swift Popover.swift main.swift -o "$bundle/Contents/MacOS/prox"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>prox</string>
<key>CFBundleIconFile</key><string>Prox.icns</string>
<key>CFBundleDisplayName</key><string>prox</string>
<key>CFBundleName</key><string>prox</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>3</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign "${SIGN_IDENTITY:--}" "$bundle"
codesign --verify --strict "$bundle"
if [[ -d "$previous" ]]; then
    pkill -if "^$previous/Contents/MacOS/prox$" || true
    mv "$previous" "$build/previous.app"
fi
mv "$bundle" "$app" || { mv "$build/previous.app" "$previous"; exit 1; }
if [[ -n "${1:-}" ]]; then
    defaults write "$id" DashboardURL -string "$1"
fi
open "$app"
