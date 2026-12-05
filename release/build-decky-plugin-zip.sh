#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$ROOT_DIR/decky-hiddify"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

VERSION="$(ROOT_DIR="$ROOT_DIR" python3 - <<'PY'
import json
import os
import sys
from pathlib import Path
root = Path(os.environ["ROOT_DIR"])
plugin = json.loads((root / "decky-hiddify/plugin.json").read_text())
pkg = json.loads((root / "decky-hiddify/package.json").read_text())
plugin_ver = plugin.get("version")
pkg_ver = pkg.get("version")
if not plugin_ver or plugin_ver != pkg_ver:
    sys.exit(f"Version mismatch: plugin.json={plugin_ver!r} != package.json={pkg_ver!r}")
repo = pkg.get("repository")
repo_url = repo.get("url") if isinstance(repo, dict) else repo
if not repo_url or "b-ostrov/hiddify-steam-deck-vpn" not in str(repo_url):
    sys.exit(f"package.json missing valid repository field: {repo!r}")
print(plugin_ver)
PY
)"

mkdir -p "$TMP_DIR/decky-hiddify"

for required in bin dist main.py package.json plugin.json; do
    if [ ! -e "$PLUGIN_DIR/$required" ]; then
        echo "Missing required plugin artifact: $PLUGIN_DIR/$required" >&2
        exit 1
    fi
done

cp -r \
    "$PLUGIN_DIR/bin" \
    "$PLUGIN_DIR/dist" \
    "$PLUGIN_DIR/main.py" \
    "$PLUGIN_DIR/package.json" \
    "$PLUGIN_DIR/plugin.json" \
    "$TMP_DIR/decky-hiddify/"

(
    cd "$TMP_DIR"
    zip -qr decky-hiddify.zip decky-hiddify
)

cp "$TMP_DIR/decky-hiddify.zip" "$PLUGIN_DIR/decky-hiddify.zip"
cp "$TMP_DIR/decky-hiddify.zip" "$ROOT_DIR/release/installer-src/decky-hiddify.zip"
cp "$TMP_DIR/decky-hiddify.zip" "$ROOT_DIR/release/decky-hiddify-v${VERSION}.zip"

for archive in \
    "$PLUGIN_DIR/decky-hiddify.zip" \
    "$ROOT_DIR/release/installer-src/decky-hiddify.zip" \
    "$ROOT_DIR/release/decky-hiddify-v${VERSION}.zip"
do
    entries="$(unzip -Z1 "$archive")"
    if ! grep -qx 'decky-hiddify/package.json' <<< "$entries"; then
        echo "package.json missing in $archive" >&2
        exit 1
    fi
    if unzip -p "$archive" decky-hiddify/main.py | grep -qE '/usr/bin/ip \*|/usr/bin/fuser \*'; then
        echo "Unsafe wildcard sudoers rule detected in $archive" >&2
        exit 1
    fi
done

echo "Built decky-hiddify-v${VERSION}.zip with package.json, repository identity, and restricted sudoers verified"
