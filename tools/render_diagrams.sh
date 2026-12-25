#!/bin/bash
# Lay out docs/diagrams/*.json and render each in light and dark.
#   tools/render_diagrams.sh [name ...]
# Needs node; the Excalidraw CLI runs locally and needs no account.
set -euo pipefail
cd "$(dirname "$0")/../docs/diagrams"
excalidraw() { npx -y @excalidraw/cli@latest "$@"; }
if [ $# -eq 0 ]; then set -- *.json; fi
for f in "$@"; do
  name=$(basename "$f" .json)
  (
    excalidraw diagram "$name.json" --out "$name.excalidraw" >/dev/null
    excalidraw check "$name.excalidraw" --strict || echo "layout problems in $name"
    excalidraw render "$name.excalidraw" --theme light --padding 24 --out "$name.excalidraw.svg" >/dev/null
    excalidraw render "$name.excalidraw" --theme dark --padding 24 --out "$name.dark.excalidraw.svg" >/dev/null
    if [ -n "${PREVIEW:-}" ]; then
      excalidraw render "$name.excalidraw" --theme light --padding 24 --out "$PREVIEW/$name.png" >/dev/null
      excalidraw render "$name.excalidraw" --theme dark --padding 24 --out "$PREVIEW/$name.dark.png" >/dev/null
    fi
  ) &
done
wait
