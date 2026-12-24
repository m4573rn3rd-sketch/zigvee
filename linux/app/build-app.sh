#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_DIR="${1:-$APP_DIR/../../.build/linux-app}"
mkdir -p "$OUT_DIR"

echo "Building 100% Swift native ZigveeApp (SwiftPM + GTK3 + WebKit2GTK)..."
(cd "$APP_DIR" && swift build -c release)

BIN="$APP_DIR/.build/release/ZigveeApp"
cp "$BIN" "$OUT_DIR/ZigveeApp"
chmod 755 "$OUT_DIR/ZigveeApp"
echo "Built: $OUT_DIR/ZigveeApp"
file "$OUT_DIR/ZigveeApp"
