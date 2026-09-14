#!/bin/zsh
# Build & run KingAgent with the full Xcode toolchain.
# CommandLineTools lacks SwiftUIMacros and will fail on @State/@Observable SwiftUI.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
else
  echo "warning: /Applications/Xcode.app not found; using default toolchain" >&2
fi

exec swift run "$@"
