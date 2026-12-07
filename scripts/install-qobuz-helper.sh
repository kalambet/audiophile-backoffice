#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="$root/scripts/qobuz-login"
node_path=${QOBUZ_NODE_PATH:-$(command -v node || true)}
case "$node_path" in
    /*) ;;
    *) printf '%s\n' "Set QOBUZ_NODE_PATH to the absolute path of a Node.js installation with npm." >&2; exit 1 ;;
esac
test -x "$node_path"
export PATH="$(dirname "$node_path"):/usr/bin:/bin"
if ! command -v npm >/dev/null; then
    printf '%s\n' "The selected Node.js installation needs npm." >&2
    exit 1
fi

version=$("$node_path" -p 'require(process.argv[1]).dependencies["playwright-core"]' "$source_dir/package.json")
install_root="$HOME/Library/Application Support/Music Import/Qobuz Browser Helper"
destination="$install_root/playwright-$version"
module="$destination/node_modules/playwright-core/index.mjs"

umask 077
mkdir -p "$install_root"
if [[ ! -e "$destination" ]]; then
    staging="$(mktemp -d "$install_root/.stage.XXXXXX")"
    trap 'rm -rf -- "$staging"' EXIT
    cp "$source_dir/package.json" "$source_dir/package-lock.json" "$staging/"
    npm ci --prefix "$staging" --omit=dev --ignore-scripts --no-audit --no-fund --prefer-offline
    mv "$staging" "$destination"
    trap - EXIT
fi

test -r "$module"
"$node_path" --input-type=module -e '
    import { pathToFileURL } from "node:url";
    const playwright = await import(pathToFileURL(process.argv[1]));
    if (!playwright.chromium) process.exit(1);
' "$module"

defaults write dev.kalambet.apps.musicimports QobuzNodePath -string "$node_path"
defaults write dev.kalambet.apps.musicimports QobuzPlaywrightPath -string "$module"
printf 'Qobuz browser helper is ready in %s\n' "$destination"
