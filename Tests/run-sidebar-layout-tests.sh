#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TASK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/FileExplorerSidebarTests.XXXXXX")
trap 'rm -rf "$TASK_TMP"' EXIT
xcrun swiftc -module-cache-path "$TASK_TMP/modules" \
  FileExplorer/Services/SidebarLayoutService.swift Tests/SidebarLayoutTests.swift \
  -o "$TASK_TMP/sidebar-layout-tests"
"$TASK_TMP/sidebar-layout-tests"
