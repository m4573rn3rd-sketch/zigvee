#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/.build/linux-app}"
mkdir -p "$OUT_DIR"

WEBKIT_PKG="webkit2gtk-4.1"
if ! pkg-config --exists "$WEBKIT_PKG"; then
  WEBKIT_PKG="webkit2gtk-4.0"
fi

echo "Building native ZigveeApp (GTK3 + $WEBKIT_PKG)..."
gcc -O2 -Wall -Wextra \
  "$ROOT_DIR/linux/app/zigvee_app.c" \
  -o "$OUT_DIR/ZigveeApp" \
  $(pkg-config --cflags --libs gtk+-3.0 "$WEBKIT_PKG")

chmod 755 "$OUT_DIR/ZigveeApp"
echo "Built: $OUT_DIR/ZigveeApp"
file "$OUT_DIR/ZigveeApp"
