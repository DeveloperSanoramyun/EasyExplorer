#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TASK_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/FileExplorerRenderTests.XXXXXX")
trap 'rm -rf "$TASK_ROOT"' EXIT
sources=()
while IFS= read -r -d '' source; do sources+=("$source"); done < <(/usr/bin/find FileExplorer -name '*.swift' ! -name 'FileExplorerApp.swift' -print0)
xcrun swiftc -module-name FileExplorerRenderRegression -import-objc-header FileExplorer/ArchiveBridge.h \
 -module-cache-path "$TASK_ROOT/modules" -larchive "${sources[@]}" Tests/RenderPerformanceTests.swift -o "$TASK_ROOT/render-tests"
# Run from a normal macOS Terminal session so Launch Services is available.
"$TASK_ROOT/render-tests"
