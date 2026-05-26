#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INTERVAL="${1:-2}"

WATCH_DIRS=(
  "$ROOT_DIR/Sources"
  "$ROOT_DIR/Resources"
  "$ROOT_DIR/Scripts"
)

WATCH_FILES=(
  "$ROOT_DIR/Package.swift"
  "$ROOT_DIR/Package.resolved"
  "$ROOT_DIR/build.sh"
)

snapshot_state() {
  {
    for dir in "${WATCH_DIRS[@]}"; do
      if [ -d "$dir" ]; then
        find "$dir" -type f -print0
      fi
    done
    for file in "${WATCH_FILES[@]}"; do
      if [ -f "$file" ]; then
        printf '%s\0' "$file"
      fi
    done
  } | while IFS= read -r -d '' path; do
    printf '%s %s\n' "$(stat -f '%m' "$path")" "$path"
  done | shasum | awk '{print $1}'
}

echo "Watching for changes in:"
for dir in "${WATCH_DIRS[@]}"; do
  echo "  $dir"
done
for file in "${WATCH_FILES[@]}"; do
  echo "  $file"
done
echo ""
echo "Initial build..."
"$ROOT_DIR/build.sh"

LAST_STATE="$(snapshot_state)"

trap 'echo ""; echo "Stopped app watcher."; exit 0' INT TERM

while true; do
  sleep "$INTERVAL"
  CURRENT_STATE="$(snapshot_state)"
  if [ "$CURRENT_STATE" != "$LAST_STATE" ]; then
    echo ""
    echo "Change detected at $(date '+%Y-%m-%d %H:%M:%S'). Updating Biscuits.app..."
    "$ROOT_DIR/build.sh"
    LAST_STATE="$CURRENT_STATE"
  fi
done
