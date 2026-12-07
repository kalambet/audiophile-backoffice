#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
swift build --jobs 4 --scratch-path .build
product_dir=$(swift build --show-bin-path --scratch-path .build)
app="$(pwd)/.build/Music Import.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$product_dir/MusicImport" "$app/Contents/MacOS/MusicImport"
cp scripts/qobuz-login/qobuz-login.mjs "$app/Contents/Resources/"
cp MusicImport/Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleExecutable -string MusicImport "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string bet.kalam.MusicImport.Local "$app/Contents/Info.plist"
plutil -replace CFBundleURLTypes.0.CFBundleURLSchemes.0 -string bet.kalam.musicimport.local "$app/Contents/Info.plist"
qobuz_node_path=${QOBUZ_NODE_PATH:-$(command -v node || true)}
qobuz_playwright_path=${QOBUZ_PLAYWRIGHT_PATH:-$(pwd)/scripts/qobuz-login/node_modules/playwright-core/index.mjs}
if [ -n "$qobuz_node_path" ]; then
    plutil -insert QobuzNodePath -string "$qobuz_node_path" "$app/Contents/Info.plist"
fi
plutil -insert QobuzPlaywrightPath -string "$qobuz_playwright_path" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
