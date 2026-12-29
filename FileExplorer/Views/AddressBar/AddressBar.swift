//
//  AddressBar.swift
//  FileExplorer
//
//  Top breadcrumb + back/forward/up + search. Clicking an empty area of
//  the breadcrumb (or pressing ⌘L) flips it into edit mode — the user
//  types a path directly. Enter navigates, Esc cancels.
//

import SwiftUI

struct AddressBar: View {
    @ObservedObject var tab: TabViewModel
    /// False for the inactive pane in split view. The ⌘L/⌘F/⌘⇧F focus
    /// notifications below are app-wide broadcasts — without this gate
    /// (plus the key-window check) BOTH panes of a split view and every
    /// open window flipped into edit/search mode at once.
    var isActivePane: Bool = true

    /// Host window, resolved by the probe in `body` — used to ignore
    /// focus broadcasts aimed at some other window.
    @State private var hostWindow: NSWindow?

    /// Edit-mode state lives here so toggling between breadcrumb and
    /// TextField is local. The path string is initialised every time we
    /// enter edit mode so the user sees the current location.
    @State private var isEditing: Bool = false
    @State private var editingPath: String = ""
    @FocusState private var editFocused: Bool
    @FocusState private var searchFocused: Bool

    /// Tab-completion cycle state. When the user presses Tab and the
    /// current prefix matches multiple folders, we drop them into the
    /// field one-by-one; another Tab advances to the next match.
    /// `snapshot` is the text we wrote on the last cycle step — if the
    /// user types anything in between, it diverges from `editingPath`
    /// and we reset.
    @State private var cycleMatches: [String] = []
    @State private var cycleIndex: Int = 0
    @State private var cycleParent: String = ""
    @State private var cycleSnapshot: String? = nil

    var body: some View {
        // One row when the path fits, otherwise the path moves to its own
        // row underneath. A custom Layout (not two alternative trees) so
        // the search field keeps its focus while the arrangement changes.
        AddressBarLayout {
            HStack(spacing: 8) {
                navButtons
                Divider().frame(height: 16)
                newFolderButton
                Divider().frame(height: 16)
            }
            .fixedSize()
            Group {
                if isEditing {
                    pathTextField
                } else if tab.isShowingAllFiles {
                    allFilesLocation
                } else {
                    breadcrumb
                }
            }
            // Search field stays in the AddressBar row — SwiftUI's
            // window-toolbar layer on macOS swallows keyboard focus
            // for nested TextFields, so the field renders but won't
            // actually type.
            HStack(spacing: 8) {
                searchField
                filterToggle
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
        .background(AddressBarWindowProbe { w in
            // Dedupe — the probe re-fires on every render; writing the
            // same window back into @State would re-render forever.
            if hostWindow !== w { hostWindow = w }
        })
        // ⌘L = jump to address bar (Windows: Ctrl+L / Alt+D / F4)
        .onReceive(NotificationCenter.default.publisher(for: .feFocusAddressBar)) { _ in
            guard shouldHandleFocusCommand else { return }
            beginEditing()
        }
    }

    /// True when a broadcast focus command (⌘L / ⌘F / ⌘⇧F) is meant for
    /// THIS address bar: its pane is the active one and its window is
    /// frontmost. `hostWindow == nil` (probe not yet resolved) falls
    /// back to accepting, so a lone window keeps working at launch —
    /// same convention as `WindowState.isCommandTarget`.
    private var shouldHandleFocusCommand: Bool {
        guard isActivePane else { return false }
        guard let w = hostWindow else { return true }
        return w.isKeyWindow || w.isMainWindow
    }

    /// Always available even when the optional action toolbar is hidden.
    private var newFolderButton: some View {
        Button {
            // Reveal the new folder even when a search/filter was active.
            tab.resetSearch()
            searchFocused = false
            tab.createNewFolder()
        } label: {
            Label("새 폴더", systemImage: "folder.badge.plus")
                .fixedSize()
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(tab.hasActiveTransfer || tab.isShowingAllFiles || TrashHelper.isInTrash(tab.currentURL))
        .help("현재 폴더에 새 폴더 만들기 (⌘⇧N)")
        .accessibilityLabel("새 폴더 만들기")
    }

    /// Stands in for the breadcrumb: All Files has no path.
    private var allFilesLocation: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.stack.3d.up")
                .foregroundStyle(.secondary)
                .feFont(size: 11)
            Text("All Files").feFont(size: 12)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { beginEditing() }
    }

    // MARK: - Search (inline in the AddressBar row)

    private var searchField: some View {
        HStack(spacing: 4) {
            Button {
                tab.searchScope = (tab.searchScope == .folder) ? .thisMac : .folder
            } label: {
                Image(systemName: tab.searchScope == .thisMac
                                  ? "magnifyingglass.circle.fill"
                                  : "magnifyingglass")
                    .foregroundStyle(tab.searchScope == .thisMac
                                     ? Color.accentColor : Color.secondary)
                    .feFont(size: 12)
            }
            .buttonStyle(.borderless)
            .disabled(tab.isShowingAllFiles)
            .help(tab.isShowingAllFiles ? "Searching All Files"
                  : tab.searchScope == .thisMac
                  ? "Searching all of This Mac — click to limit to current folder"
                  : "Searching current folder — click to search This Mac")

            Menu {
                Toggle("Search file contents", isOn: $tab.searchContents)
                if let notice = tab.spotlightService?.notice { Text(notice) }
            } label: { Image(systemName: "text.magnifyingglass") }
                .menuStyle(.borderlessButton).frame(width: 18)
            if let search = tab.spotlightService, search.hasMore {
                Button("More…") { search.loadMore() }
                    .help("Results are limited; load the next 500 matches")
            } else if let all = tab.allFiles, all.hasMore {
                Button("More…") { all.loadMore() }
                    .disabled(all.isLoading)
                    .help("Show the next 500 older files")
            }
            TextField(searchPlaceholder, text: $tab.searchQuery)
                .textFieldStyle(.plain)
                .feFont(size: 12)
                .frame(minWidth: 70, idealWidth: 220, maxWidth: 220)
                .focused($searchFocused)
                .onExitCommand { tab.resetSearch() }
            if tab.spotlightService?.isSearching == true || tab.allFiles?.isLoading == true {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(0.45)
                    .frame(width: 12, height: 12)
            }
            if !tab.searchQuery.isEmpty {
                Button {
                    tab.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .feFont(size: 11)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(tab.searchScope == .thisMac
                        ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1)
        )
        .onReceive(NotificationCenter.default.publisher(for: .feFocusSearchGlobal)) { _ in
            guard shouldHandleFocusCommand else { return }
            tab.switchToGlobalSearch()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searchFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .feFocusSearchFolder)) { _ in
            guard shouldHandleFocusCommand else { return }
            if tab.searchScope != .folder { tab.searchScope = .folder }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searchFocused = true }
        }
    }

    // MARK: - Filter toggle

    /// Opens/closes `SearchFilterBar`'s Kind/Size/Date chips independent
    /// of search — that bar otherwise only shows once a search query or
    /// a filter is already active, which is a chicken-and-egg problem
    /// for setting the FIRST filter from a cold start (browsing a
    /// folder, not searching). Filled + accent-tinted whenever a filter
    /// is actually narrowing the list, so it's visible at a glance even
    /// if the chip row itself has been manually collapsed again.
    private var filterToggle: some View {
        Button {
            if isFilterBarShowing {
                tab.filterBarVisible = false
                tab.resetSearchFilters()
            } else {
                tab.filterBarVisible = true
            }
        } label: {
            Image(systemName: tab.hasActiveSearchFilter
                              ? "line.3.horizontal.decrease.circle.fill"
                              : "line.3.horizontal.decrease.circle")
                .foregroundStyle(tab.hasActiveSearchFilter ? Color.accentColor : Color.secondary)
                .feFont(size: 13)
        }
        .buttonStyle(.borderless)
        .help(isFilterBarShowing ? "Hide filters" : "Filter by kind, size, or date")
    }

    private var isFilterBarShowing: Bool {
        tab.isShowingAllFiles || !tab.searchQuery.isEmpty || tab.hasActiveSearchFilter || tab.filterBarVisible
    }

    private var searchPlaceholder: String {
        if tab.isShowingAllFiles { return "Search All Files" }
        switch tab.searchScope {
        case .folder:  return "Search \(tab.currentURL.lastPathComponent)"
        case .thisMac: return "Search This Mac"
        }
    }

    // MARK: - Navigation buttons

    private var navButtons: some View {
        HStack(spacing: 2) {
            // Back: click goes one step, long-press / right-click opens
            // the history menu. SwiftUI's `Menu` with `primaryAction:`
            // is the macOS-native pattern (Safari, Finder do the same)
            // and avoids the standalone chevron-dropdown next to the
            // arrow that looked like a duplicate button.
            Menu {
                ForEach(Array(tab.backHistory.reversed().enumerated()), id: \.offset) { _, url in
                    Button {
                        tab.goBack(to: url)
                    } label: {
                        Label(historyLabel(for: url), systemImage: "folder")
                    }
                }
            } label: {
                Image(systemName: "chevron.left")
            } primaryAction: {
                tab.goBack()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!tab.canGoBack)
            .help("Back (⌘[) — long-press for history")

            // Forward — symmetrical with back.
            Menu {
                ForEach(Array(tab.forwardHistory.reversed().enumerated()), id: \.offset) { _, url in
                    Button {
                        tab.goForward(to: url)
                    } label: {
                        Label(historyLabel(for: url), systemImage: "folder")
                    }
                }
            } label: {
                Image(systemName: "chevron.right")
            } primaryAction: {
                tab.goForward()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!tab.canGoForward)
            .help("Forward (⌘]) — long-press for history")

            Button { tab.goUp() } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless)
            .disabled(!tab.canGoUp)
            .help("Up (⌘↑)")

            Button { tab.reload() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh (⌘R)")
        }
        .feFont(size: 13, weight: .medium)
    }

    /// Pretty name for a history entry. Includes the parent in brackets
    /// when the last component alone would be ambiguous (two different
    /// "Downloads" folders shouldn't look identical in the dropdown).
    /// Falls back to the full path for unnamed URLs.
    private func historyLabel(for url: URL) -> String {
        if url.path == "/" { return "Macintosh HD" }
        if url.path == NSHomeDirectory() { return "Home" }
        let last = url.lastPathComponent
        guard !last.isEmpty else { return url.path }
        let parent = url.deletingLastPathComponent().lastPathComponent
        // Suppress redundant parent labels for top-level items where the
        // parent is "/" or "Users" — those add noise without context.
        if parent.isEmpty || parent == "/" || parent == "Users" {
            return last
        }
        return "\(last) — \(parent)"
    }

    // MARK: - Breadcrumb

    private var breadcrumb: some View {
        let segments = pathSegments(for: tab.currentURL)
        return FlowLayout {
            Image(systemName: "internaldrive")
                .foregroundStyle(.secondary)
                .feFont(size: 11)
            ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                // For [Mac HD, ...] case the first segment needs a
                // plain visual separator from the icon — there's
                // nothing to its left to enumerate children of.
                HStack(spacing: 0) {
                if idx == 0 && segment.isRootShortcut {
                    Image(systemName: "chevron.right")
                        .feFont(size: 9, weight: .semibold)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 3)
                }
                Button {
                    tab.navigate(to: segment.url)
                } label: {
                    Text(segment.displayName)
                        .feFont(size: 12)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(idx == segments.count - 1 ? .primary : .secondary)
                }
                .buttonStyle(.borderless)
                // Per-segment right-click — lets the user grab the path
                // at any depth, not just the current folder.
                .contextMenu {
                    Button("Copy Path") {
                        ClipboardService.copyPathsToPasteboard([segment.url])
                    }
                }
                // Children dropdown after each segment — click the ▸ to
                // jump to a sibling/child folder without leaving the
                // breadcrumb (Windows Explorer's signature trick).
                childFoldersMenu(for: segment.url)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        // Clicking the empty area of the breadcrumb pill enters edit
        // mode — Windows Explorer behaviour.
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { beginEditing() }
        // Right-clicking the empty pill (not a segment) copies the
        // current folder's path — quick "Copy Folder Path" entry point.
        .contextMenu {
            Button("Copy Folder Path") {
                ClipboardService.copyPathsToPasteboard([tab.currentURL])
            }
            Button("Open in Terminal") {
                TerminalLauncher.open(tab.currentURL)
            }
            Button("Edit Path") { beginEditing() }
        }
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Children dropdown

    /// Tiny ▸ menu rendered next to each breadcrumb segment. Lists the
    /// subfolders of `url` so the user can hop sideways into a sibling.
    /// SwiftUI lazily evaluates Menu content, so the directory listing
    /// only happens on click — not on every breadcrumb redraw.
    private func childFoldersMenu(for url: URL) -> some View {
        BreadcrumbFolderMenu(url: url, tab: tab)
    }

    // MARK: - Edit-mode text field

    private var pathTextField: some View {
        HStack(spacing: 4) {
            Image(systemName: "pencil")
                .feFont(size: 11)
                .foregroundStyle(.secondary)
            TextField("Type a path…", text: $editingPath, onCommit: commitEditing)
                .textFieldStyle(.plain)
                .feFont(size: 12)
                .focused($editFocused)
                .onExitCommand { cancelEditing() }
                .onKeyPress(keys: [.tab], phases: .down) { press in
                    // SwiftUI's default Tab handling moves focus; we
                    // override it to do shell-style path completion
                    // instead. Shift-Tab walks the cycle the other way,
                    // matching zsh / bash autocomplete muscle memory.
                    performTabCompletion(reverse: press.modifiers.contains(.shift))
                    return .handled
                }
                .onChange(of: editingPath) { _, newValue in
                    // Any edit that wasn't our own cycle write breaks
                    // out of cycle mode — Tab should start a fresh
                    // match list against the new prefix.
                    if newValue != cycleSnapshot {
                        cycleSnapshot = nil
                    }
                }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.accentColor.opacity(0.6), lineWidth: 1)
        )
    }

    private func beginEditing() {
        editingPath = tab.currentURL.path
        isEditing = true
        resetCycle()
        DispatchQueue.main.async { editFocused = true }
    }

    private func commitEditing() {
        let trimmed = editingPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { isEditing = false; return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        tab.navigate(to: url)
        isEditing = false
        resetCycle()
    }

    private func cancelEditing() {
        editingPath = ""
        isEditing = false
        resetCycle()
    }

    // MARK: - Tab completion

    /// Try to extend `editingPath` from a partial folder name into the
    /// full one. First Tab finds matching subfolders of the path's
    /// parent and either (a) completes to a unique match, (b) extends
    /// the common prefix, or (c) seeds a cycle through the candidates
    /// — repeated Tabs walk that list in alphabetical order.
    /// `reverse == true` walks the cycle backwards (Shift-Tab).
    private func performTabCompletion(reverse: Bool = false) {
        // Continuing an active cycle? Just advance / retreat.
        if let snap = cycleSnapshot,
           snap == editingPath,
           !cycleMatches.isEmpty {
            let step = reverse ? -1 : 1
            cycleIndex = (cycleIndex + step + cycleMatches.count) % cycleMatches.count
            let next = (cycleParent as NSString).appendingPathComponent(cycleMatches[cycleIndex])
            editingPath = next
            cycleSnapshot = next
            return
        }

        // Fresh completion: split editingPath into parent dir + prefix.
        guard let (parentPath, prefix) = splitForCompletion(editingPath) else {
            return
        }

        let parentURL = URL(fileURLWithPath: parentPath)
        guard FileSystemService.isReadableDirectory(parentURL) else { return }
        let children = (try? FileSystemService.listDirectory(at: parentURL, includeHidden: false)) ?? []
        let matches = children
            .filter { $0.isDirectory && !$0.isPackage }
            .filter { $0.name.lowercased().hasPrefix(prefix.lowercased()) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.name)

        guard !matches.isEmpty else { return }

        if matches.count == 1 {
            // Single hit — complete + trailing slash so the next key
            // (or next Tab) descends into it.
            let completed = (parentPath as NSString).appendingPathComponent(matches[0]) + "/"
            editingPath = completed
            cycleSnapshot = completed
            return
        }

        let common = longestCommonPrefix(matches)
        if common.count > prefix.count {
            // Stretch the prefix as far as it can unambiguously go.
            let completed = (parentPath as NSString).appendingPathComponent(common)
            editingPath = completed
            cycleSnapshot = completed
            return
        }

        // No progress — start cycling alphabetically.
        cycleParent = parentPath
        cycleMatches = matches
        cycleIndex = 0
        let first = (parentPath as NSString).appendingPathComponent(matches[0])
        editingPath = first
        cycleSnapshot = first
    }

    /// Break `path` into (parent directory, last-component prefix) for
    /// completion. Special-cases `~` and `~/foo` so they're anchored to
    /// the home directory rather than substrings of `/Users`.
    private func splitForCompletion(_ path: String) -> (parent: String, prefix: String)? {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed == "~" {
            return (NSHomeDirectory(), "")
        }
        if trimmed.hasPrefix("~/") {
            let rest = String(trimmed.dropFirst(2))
            if let slash = rest.lastIndex(of: "/") {
                let parentRel = String(rest[..<slash])
                let prefix = String(rest[rest.index(after: slash)...])
                let parent = (NSHomeDirectory() as NSString).appendingPathComponent(parentRel)
                return (parent, prefix)
            }
            return (NSHomeDirectory(), rest)
        }
        let ns = trimmed as NSString
        let lastSlash = ns.range(of: "/", options: .backwards)
        guard lastSlash.location != NSNotFound else { return nil }
        let parent = lastSlash.location == 0 ? "/" : ns.substring(to: lastSlash.location)
        let prefix = ns.substring(from: lastSlash.location + 1)
        return (parent, prefix)
    }

    private func longestCommonPrefix(_ strings: [String]) -> String {
        guard var common = strings.first else { return "" }
        for s in strings.dropFirst() {
            while !s.lowercased().hasPrefix(common.lowercased()) {
                common.removeLast()
                if common.isEmpty { return "" }
            }
        }
        return common
    }

    private func resetCycle() {
        cycleMatches = []
        cycleIndex = 0
        cycleParent = ""
        cycleSnapshot = nil
    }

    // MARK: - Path → segments

    private func pathSegments(for url: URL) -> [BreadcrumbSegment] {
        var result: [BreadcrumbSegment] = []
        var current = url
        while current.path != "/" {
            let isHome = current.path == NSHomeDirectory()
            result.insert(
                BreadcrumbSegment(
                    displayName: isHome ? "Home" : current.lastPathComponent,
                    url: current,
                    isRootShortcut: false
                ),
                at: 0
            )
            if isHome { break }
            current = current.deletingLastPathComponent()
        }
        if result.first?.url.path != NSHomeDirectory() {
            result.insert(
                BreadcrumbSegment(
                    displayName: "Macintosh HD",
                    url: URL(fileURLWithPath: "/"),
                    isRootShortcut: true
                ),
                at: 0
            )
        }
        return result
    }

}

// MARK: - Toolbar components (extracted so they can live in the
// window's NSToolbar via SwiftUI's `.toolbar` modifier instead of
// being baked into the in-content AddressBar row).

/// Four-button view-mode picker for the window toolbar. Highlights
/// the active mode and posts `.feSetViewMode` so per-folder + global
/// preferences stay in sync — same wiring the View menu uses.
struct ToolbarViewModePicker: View {
    @ObservedObject var tab: TabViewModel
    @ObservedObject private var folderModes = FolderViewModeService.shared
    @AppStorage("fe.viewMode") private var viewModeRaw: String = FileViewMode.details.rawValue

    private var currentMode: FileViewMode {
        if !tab.isShowingAllFiles, let folder = folderModes.mode(for: tab.currentURL) {
            return folder
        }
        return FileViewMode(rawValue: viewModeRaw) ?? .details
    }

    var body: some View {
        // ControlGroup is the macOS-native way to cluster a few small
        // toolbar buttons — it draws the unified pill background that
        // matches Finder's view-mode segmented control.
        ControlGroup {
            ForEach(FileViewMode.allCases) { mode in
                Button {
                    NotificationCenter.default.post(
                        name: .feSetViewMode, object: nil,
                        userInfo: ["mode": mode.rawValue]
                    )
                } label: {
                    Image(systemName: mode.symbol)
                        .foregroundStyle(currentMode == mode
                                         ? Color.accentColor
                                         : Color.primary)
                }
                .help(mode.displayName)
            }
        }
        .controlGroupStyle(.navigation)
        .fixedSize()
    }
}

/// Lays items out left to right and starts a new line when the next one
/// doesn't fit, so a long path wraps between folder names.
private struct FlowLayout: Layout {
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(width: bounds.width, subviews: subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        var lineStart = 0
        func centerLine() {
            for i in lineStart..<frames.count { frames[i].origin.y += (lineHeight - frames[i].height) / 2 }
        }
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            // A single name wider than the line is truncated, not clipped.
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                centerLine()
                y += lineHeight + lineSpacing
                x = 0; lineHeight = 0; lineStart = frames.count
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width
            widest = max(widest, x)
            lineHeight = max(lineHeight, size.height)
        }
        centerLine()
        return (frames, CGSize(width: widest, height: y + lineHeight))
    }
}

/// [navigation] [location] [search] on one row; the location drops to a
/// full-width second row when its one-line width doesn't fit between them.
private struct AddressBarLayout: Layout {
    private let spacing: CGFloat = 8
    private let rowSpacing: CGFloat = 6
    /// The least a path field or breadcrumb needs to share the first row.
    private let minLocationWidth: CGFloat = 160

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 800
        let frames = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [CGRect] {
        guard subviews.count == 3 else { return [] }
        let nav = subviews[0].sizeThatFits(.unspecified)
        let idealSearch = subviews[2].sizeThatFits(.unspecified)
        let search = subviews[2].sizeThatFits(ProposedViewSize(
            width: min(idealSearch.width, max(0, width - nav.width - spacing)), height: nil))
        let between = width - nav.width - search.width - spacing * 2
        let wanted = max(minLocationWidth, subviews[1].sizeThatFits(.unspecified).width)
        let wraps = wanted > between
        let locationWidth = wraps ? width : between
        let location = subviews[1].sizeThatFits(ProposedViewSize(width: locationWidth, height: nil))

        let firstRow = max(nav.height, search.height, wraps ? 0 : location.height)
        func centred(_ x: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: x, y: (firstRow - h) / 2, width: w, height: h)
        }
        return [
            centred(0, nav.width, nav.height),
            wraps ? CGRect(x: 0, y: firstRow + rowSpacing, width: width, height: location.height)
                  : centred(nav.width + spacing, between, location.height),
            centred(width - search.width, search.width, search.height),
        ]
    }
}

private struct BreadcrumbSegment {
    let displayName: String
    let url: URL
    let isRootShortcut: Bool
}

/// Resolves the NSWindow hosting this AddressBar so the focus-command
/// gate can tell whether a ⌘L/⌘F broadcast is aimed at this window.
/// (Same pattern as ContentView's WindowAccessor, which is private
/// there.)
private struct AddressBarWindowProbe: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        // `view.window` is nil until the view joins the hierarchy —
        // defer one hop so it's attached.
        DispatchQueue.main.async { onResolve(v.window) }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Always defer: `onResolve` writes into the caller's @State, and
        // doing that synchronously here would be a state mutation during
        // a view update. The caller dedupes identical values so this
        // doesn't cause a render loop.
        DispatchQueue.main.async { [weak nsView] in onResolve(nsView?.window) }
    }
}

// MARK: - Notification names (cross-view command bus)

extension Notification.Name {
    static let feFocusAddressBar = Notification.Name("FE.FocusAddressBar")
    static let feGoBack          = Notification.Name("FE.GoBack")
    static let feGoForward       = Notification.Name("FE.GoForward")
    static let feGoUp            = Notification.Name("FE.GoUp")
    static let feReload          = Notification.Name("FE.Reload")
    static let feNewFolder       = Notification.Name("FE.NewFolder")
    // Sprint 3 — Edit menu commands
    static let feCutSelection             = Notification.Name("FE.CutSelection")
    static let feCopySelection            = Notification.Name("FE.CopySelection")
    static let fePaste                    = Notification.Name("FE.Paste")
    static let feMoveSelectionToTrash     = Notification.Name("FE.MoveSelectionToTrash")
    static let feDeleteSelectionPermanently = Notification.Name("FE.DeleteSelectionPermanently")
    static let feRenameSelection          = Notification.Name("FE.RenameSelection")
    static let feCopyPath                 = Notification.Name("FE.CopyPath")
    static let feDuplicateSelection       = Notification.Name("FE.DuplicateSelection")
    static let feSelectAll                = Notification.Name("FE.SelectAll")
    /// ⌘F — focus the folder search box (vs. ⌘⇧F for global).
    static let feFocusSearchFolder        = Notification.Name("FE.FocusSearchFolder")
    static let feToggleSidebar            = Notification.Name("FE.ToggleSidebar")
    /// userInfo["mode"] = FileViewMode.rawValue
    static let feSetViewMode              = Notification.Name("FE.SetViewMode")
    // Sprint 5
    static let feTogglePreview            = Notification.Name("FE.TogglePreview")
    // P1 — Tabs
    static let feNewTab                   = Notification.Name("FE.NewTab")
    static let feCloseTab                 = Notification.Name("FE.CloseTab")
    static let feReopenClosedTab          = Notification.Name("FE.ReopenClosedTab")
    static let feSelectTab                = Notification.Name("FE.SelectTab")
    // P1-6 — Spotlight
    static let feFocusSearchGlobal        = Notification.Name("FE.FocusSearchGlobal")
    // P2-1 — Group by (userInfo["key"] = GroupKey.rawValue)
    static let feSetGroupBy               = Notification.Name("FE.SetGroupBy")
    // P2-4 — Properties (⌘I)
    static let feShowProperties           = Notification.Name("FE.ShowProperties")
    // P2-5 — Batch rename
    static let feShowBatchRename          = Notification.Name("FE.ShowBatchRename")
    // Global text-zoom — ⌘+ / ⌘- / ⌘0
    static let feFontSizeIncrease         = Notification.Name("FE.FontSizeIncrease")
    static let feFontSizeDecrease         = Notification.Name("FE.FontSizeDecrease")
    static let feFontSizeReset            = Notification.Name("FE.FontSizeReset")
    // Undo / Redo — per-tab file-operation history (⌘Z / ⌘⇧Z)
    static let feUndo                     = Notification.Name("FE.Undo")
    static let feRedo                     = Notification.Name("FE.Redo")
    // Onboarding — first-run guide for granting Full Disk Access
    static let feShowPermissionGuide      = Notification.Name("FE.ShowPermissionGuide")
    // Split (dual-pane) view toggle (⌥⌘S)
    static let feToggleSplit              = Notification.Name("FE.ToggleSplit")
}


/// Menus are built during SwiftUI updates too. Their content must never
/// enumerate a filesystem synchronously on the main thread.
private struct BreadcrumbFolderMenu: View {
    let url: URL
    @ObservedObject var tab: TabViewModel
    @State private var isPresented = false
    @State private var folders: [FileItem] = []
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: "chevron.right")
                .feFont(size: 9, weight: .semibold).foregroundStyle(.tertiary)
                .padding(.horizontal, 4).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).fixedSize()
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                if loading { ProgressView("Loading…").controlSize(.small) }
                else if let failure { Text(failure).foregroundStyle(.secondary) }
                else if folders.isEmpty { Text("No subfolders").foregroundStyle(.secondary) }
                else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(folders.prefix(50), id: \.url) { folder in
                                Button {
                                    isPresented = false
                                    tab.navigate(to: folder.url)
                                } label: {
                                    Label(folder.name, systemImage: "folder")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 5)
                                }
                                .buttonStyle(.borderless)
                            }
                            if folders.count > 50 { Text("Open this location to browse all folders.").foregroundStyle(.secondary) }
                        }
                    }
                    .frame(maxHeight: 320)
                }
            }
            .padding(12).frame(minWidth: 180, maxWidth: 360)
            // A popover's contents are created only on explicit presentation.
            // No ancestor directories are scanned during normal navigation.
            .task(id: url) {
                loading = true; failure = nil
                let control = OperationControl()
                let result = await withTaskCancellationHandler {
                    await Task.detached(priority: .utility) {
                        Result { try FileSystemService.listDirectory(at: url, control: control)
                            .filter { $0.isDirectory && !$0.isPackage }
                            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
                    }.value
                } onCancel: { control.cancel() }
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let rows): folders = rows
                case .failure(let error): failure = error.localizedDescription
                }
                loading = false
            }
        }
    }
}
