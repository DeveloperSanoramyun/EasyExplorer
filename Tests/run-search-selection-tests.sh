#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TASK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/FileExplorerSelectionTests.XXXXXX")
trap 'rm -rf "$TASK_TMP"' EXIT
sources=()
while IFS= read -r -d '' source; do sources+=("$source"); done < <(/usr/bin/find FileExplorer -name '*.swift' ! -name 'FileExplorerApp.swift' -print0)
xcrun swiftc -module-name FileExplorerSelectionRegression \
  -import-objc-header FileExplorer/ArchiveBridge.h \
  -module-cache-path "$TASK_TMP/modules" -larchive \
  "${sources[@]}" Tests/SearchSelectionTests.swift -o "$TASK_TMP/search-selection-tests"
# Run from a normal macOS Terminal session: Launch Services metadata must be
# available for FileItem's file-type/tag reads (a restricted tool sandbox may
# return kLSDataUnavailableErr instead).
"$TASK_TMP/search-selection-tests"
