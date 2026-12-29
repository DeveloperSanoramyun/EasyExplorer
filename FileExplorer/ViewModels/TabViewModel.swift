//
//  TabViewModel.swift
//  FileExplorer
//
//  Per-tab state: current URL, back/forward history, selection, sort,
//  plus the in-flight file operation (progress + conflict prompt).
//

import Foundation
import AppKit
import Combine

@MainActor
final class TabViewModel: ObservableObject, Identifiable {

    /// Stable per-instance identifier used by TabBar's ForEach so a tab
    /// drag-reorder doesn't recreate every chip (and lose hover state)
    /// the way `id: \.offset` did before this was added.
    nonisolated let id = UUID()

    // MARK: Published state

    @Published private(set) var currentURL: URL {
        didSet {
            // Any folder change abandons an in-flight inline rename.
            // Without this, `renamingItemID` would keep pointing at the
            // OLD folder's file: no field renders (no matching row) yet
            // every KeyboardHandler action is gated on
            // `renamingItemID == nil`, leaving the keyboard dead until
            // the user clicks a row. Covers navigate / goBack / goForward
            // / goBack(to:) / goForward(to:) in one place.
            if oldValue != currentURL {
                renamingItemID = nil
                collapsedBuckets = []
                selectionCursor = nil
                revealURL = nil
            }
        }
    }
    @Published private(set) var items: [FileItem] = [] { didSet { cachedVisibleItems = nil } }
    @Published private(set) var isLoading = false
    private var cachedVisibleItems: [FileItem]? { didSet { cachedDisplayItems = nil } }
    private var cachedDisplayItems: [FileItem]?
    @Published private var searchRows: [FileItem] = [] { didSet { cachedVisibleItems = nil } }
    private var searchRowsObserver: AnyCancellable?
    private var searchRowsTask: Task<Void, Never>?
    private var searchRowsGeneration = UUID()
    private let directoryLoader: @Sendable (URL, Bool, OperationControl) throws -> [FileItem]
    private let fileOpener: (URL, @escaping (Error?) -> Void) -> Void

    @Published var selectedIDs: Set<URL> = []

    /// Anchor item for ⇧-click range selection. Set by single click /
    /// ⌘-click; consumed by `selectRange(to:)`. Cleared on navigation
    /// and pruned when the anchored item disappears.
    @Published private(set) var selectionAnchor: URL? = nil

    // Sort is persisted across launches via UserDefaults so the user
    // doesn't have to re-pick "Date Modified" every time. The global
    // key is the default for unseen folders; per-folder overrides live
    // in FolderSortService and are applied on navigation.
    @Published var sortKey: FileItem.SortKey =
        FileItem.SortKey(rawValue: UserDefaults.standard.string(forKey: "fe.sortKey") ?? "")
            ?? .name {
        didSet {
            if !isShowingAllFiles {
                UserDefaults.standard.set(sortKey.rawValue, forKey: "fe.sortKey")
                persistFolderSort()
            }
            cachedVisibleItems = nil
        }
    }
    @Published var sortAscending: Bool =
        UserDefaults.standard.object(forKey: "fe.sortAscending") as? Bool ?? true {
        didSet {
            if !isShowingAllFiles {
                UserDefaults.standard.set(sortAscending, forKey: "fe.sortAscending")
                persistFolderSort()
            }
            cachedVisibleItems = nil
        }
    }

    /// Guard so the per-folder save doesn't fire during the initial
    /// load (when we set sortKey from disk while constructing the tab).
    private var sortPersistenceEnabled: Bool = false

    private func persistFolderSort() {
        guard sortPersistenceEnabled else { return }
        FolderSortService.shared.setPreference(sortKey, ascending: sortAscending, for: currentURL)
    }

    /// Apply the saved per-folder sort if any. Called whenever the tab
    /// arrives at a new folder.
    private func applyFolderSort() {
        sortPersistenceEnabled = false
        defer { sortPersistenceEnabled = true }
        if let pref = FolderSortService.shared.preference(for: currentURL) {
            if sortKey != pref.key { sortKey = pref.key }
            if sortAscending != pref.ascending { sortAscending = pref.ascending }
        }
    }

    // Hidden-file visibility is also persisted — and the View menu's
    // Toggle reads/writes the same key so its checkmark stays in sync.
    @Published var showHidden: Bool =
        UserDefaults.standard.bool(forKey: "fe.showHidden") {
        didSet {
            UserDefaults.standard.set(showHidden, forKey: "fe.showHidden")
            reload()
        }
    }

    /// Folder-READ failure only (permission denied, missing folder…).
    /// Non-nil replaces the file list with the full-pane error state.
    /// Operation failures (trash, rename, busy-transfer…) must NOT go
    /// here — they use `opErrorMessage` and render as a banner ABOVE a
    /// still-visible listing.
    @Published var errorMessage: String? = nil

    /// Transient operation-error banner ("couldn't trash 2 items",
    /// "another operation in progress"…). Auto-clears after a few
    /// seconds; the listing stays interactive underneath.
    @Published var opErrorMessage: String? = nil
    private var opErrorDismissWork: DispatchWorkItem? = nil

    /// Surface an operation failure without nuking the file list.
    func reportOpError(_ message: String) {
        opErrorMessage = message
        opErrorDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.opErrorMessage = nil }
        opErrorDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    /// Transient in-app success banner ("Moved 3 items"). Used as the
    /// fallback for `NotificationService.notifyOperationCompleted` when
    /// the user has denied (or not yet responded to) the system
    /// notification permission — without this, a completed multi-hour
    /// transfer produced no feedback anywhere once notifications were
    /// off. Auto-clears faster than the error banner since it's not
    /// something the user needs time to read/act on.
    @Published var successMessage: String? = nil
    private var successDismissWork: DispatchWorkItem? = nil

    func reportSuccess(_ message: String) {
        successMessage = message
        successDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.successMessage = nil }
        successDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Set when `listDirectory` throws a TCC-protected `permissionDenied`
    /// error. Drives the "Grant Full Disk Access" guidance panel so the
    /// user has a direct path to fixing the access denial.
    @Published var permissionBlockedURL: URL? = nil

    // Grouping (P2-1). When non-`.none`, the file list renders with
    // collapsible section headers instead of a flat table.
    @Published var groupBy: GroupKey = .none {
        didSet { if groupBy != oldValue { collapsedBuckets = []; cachedDisplayItems = nil } }
    }

    /// Collapsed Group By sections. Their items are not on screen, so no
    /// selection command may reach them.
    @Published private(set) var collapsedBuckets: Set<String> = [] {
        didSet { cachedDisplayItems = nil }
    }

    func toggleBucket(_ bucket: String) {
        if collapsedBuckets.contains(bucket) {
            collapsedBuckets.remove(bucket)
            return
        }
        collapsedBuckets.insert(bucket)
        let hidden = Set(groupedItems.first { $0.bucket == bucket }?.items.map(\.url) ?? [])
        selectedIDs.subtract(hidden)
    }

    /// Items in the order they appear on screen (grouped order, collapsed
    /// sections left out). Every selection command works from this list.
    var displayItems: [FileItem] {
        guard groupBy != .none else { return visibleItems }
        if let cachedDisplayItems { return cachedDisplayItems }
        let rows = groupedItems
            .filter { !collapsedBuckets.contains($0.bucket) }
            .flatMap(\.items)
        cachedDisplayItems = rows
        return rows
    }

    /// The moving end of the selection: where arrow keys continue from.
    private(set) var selectionCursor: URL?

    /// A view scrolls this item into sight, then sets it back to nil.
    @Published var revealURL: URL?
    /// Bumped after each listing so a pending reveal can be retried once
    /// the item has arrived.
    @Published private(set) var listingRevision = 0

    // FSEvents watcher — re-points whenever currentURL changes so the
    // visible folder always reflects what's on disk.
    private let watcher = FileWatcherService()

    // Combine forwarder — re-broadcasts SpotlightSearchService changes
    // through our own objectWillChange so SwiftUI re-renders dependent
    // views (`visibleItems` etc.) without having to subscribe twice.
    private var spotlightForwarder: AnyCancellable?

    // Inline rename state — when non-nil, the file list renders a
    // TextField in that row instead of plain text.
    @Published var renamingItemID: URL? = nil

    /// When the last inline rename ended (committed OR cancelled). The
    /// gesture views' slow-click rename consults this so the very click
    /// that DISMISSES a rename (commit-on-outside-click) can't instantly
    /// re-arm a brand-new rename on the same row — the bug where clicking
    /// a renaming file's icon dropped you straight back into edit mode.
    /// Plain stored property (not @Published): it's polled at click time,
    /// never rendered.
    private(set) var lastRenameEndedAt: Date = .distantPast
    /// True if a rename ended within the last 0.8 s.
    var renameRecentlyEnded: Bool {
        Date().timeIntervalSince(lastRenameEndedAt) < 0.8
    }

    // Search filter (Sprint 4) — narrows the visible items in the current
    // folder. Stored on the tab so each tab has its own query (matches
    // Windows Explorer per-tab search behaviour).
    @Published var searchQuery: String = "" {
        didSet { cachedVisibleItems = nil; searchQueryChanged() }
    }

    /// Scope of the active search.
    enum SearchScope {
        case folder       // Local filter — items in `currentURL`
        case thisMac      // System-wide Spotlight query (Sprint P1-6)
    }
    @Published var searchScope: SearchScope = .folder {
        didSet {
            cachedVisibleItems = nil
            // A user-driven scope change always exits tag mode — the
            // snapshot only existed to dodge an immediate filename-
            // search overwrite for the same string when seeding a tag
            // search. The `suppressScopeReset` flag lets
            // `searchByTag(_:)` set the scope programmatically without
            // tripping this clear (and re-issuing a filename query)
            // before it has a chance to install the snapshot.
            if !suppressScopeReset {
                tagSearchSnapshot = nil
            }
            searchQueryChanged()
        }
    }

    /// Set by `searchByTag(_:)` while it primes the scope + query, so
    /// the `searchScope` didSet doesn't nuke our impending tagSearchSnapshot.
    private var suppressScopeReset: Bool = false

    /// Spotlight search results when scope == .thisMac. nil otherwise.
    @Published var spotlightService: SpotlightSearchService? = nil {
        didSet {
            guard oldValue !== spotlightService else { return }
            searchRowsObserver = nil; spotlightForwarder = nil
            oldValue?.stop()
            searchRowsTask?.cancel(); searchRowsGeneration = UUID(); searchRows = []
            if let service = spotlightService {
                searchRowsObserver = service.$results.sink { [weak self] urls in self?.hydrateSearchRows(urls) }
                spotlightForwarder = service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            }
        }
    }
    @Published var searchContents = false { didSet { searchQueryChanged() } }

    // MARK: All Files

    /// True while the tab shows every user file on this Mac instead of a
    /// folder. `currentURL` keeps the folder to return to, so anything
    /// that writes "into the current folder" must be refused meanwhile —
    /// otherwise it would land somewhere the user can't see.
    @Published private(set) var isShowingAllFiles = false
    private(set) var allFiles: AllFilesService?
    @Published private var allFileRows: [FileItem] = [] { didSet { cachedVisibleItems = nil } }
    private var allFilesObservers: [AnyCancellable] = []
    private var sortBeforeAllFiles: (key: FileItem.SortKey, ascending: Bool)?

    func showAllFiles() {
        guard !isShowingAllFiles else { return }
        resetSearch()
        filterBarVisible = false
        renamingItemID = nil
        selectedIDs.removeAll()
        selectionAnchor = nil
        // Park the folder behind the view: no listing, watcher or errors.
        listingControl?.cancel(); listingTask?.cancel()
        listingControl = nil; listingTask = nil; reloadGeneration = UUID()
        reloadDebounceTask?.cancel(); reloadPending = false
        isLoading = false
        watcher.stop()
        errorMessage = nil; permissionBlockedURL = nil
        AudioPreviewService.shared.stop()

        sortBeforeAllFiles = (sortKey, sortAscending)
        isShowingAllFiles = true
        sortKey = .dateModified
        sortAscending = false

        let service = AllFilesService()
        allFiles = service
        allFilesObservers = [
            service.$items.sink { [weak self] rows in self?.applyAllFiles(rows) },
            service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        ]
        updateAllFilesRequest()
    }

    /// Drop the virtual view. The caller must reload and re-watch the
    /// folder it ends up on. Returns false if All Files wasn't showing.
    @discardableResult
    private func leaveAllFiles() -> Bool {
        guard isShowingAllFiles else { return false }
        allFilesObservers = []
        allFiles?.stop()
        allFiles = nil
        allFileRows = []
        // Restore while the flag is still set so nothing gets persisted.
        if let previous = sortBeforeAllFiles {
            sortKey = previous.key
            sortAscending = previous.ascending
            sortBeforeAllFiles = nil
        }
        isShowingAllFiles = false
        renamingItemID = nil
        selectedIDs.removeAll()
        selectionAnchor = nil
        searchQuery = ""
        searchScope = .folder
        if hasActiveSearchFilter { resetSearchFilters() }
        filterBarVisible = false
        cachedVisibleItems = nil
        items = sorted(items)
        AudioPreviewService.shared.stop()
        return true
    }

    private func updateAllFilesRequest() {
        allFiles?.load(.init(name: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines),
                             contents: searchContents,
                             kind: searchKindFilter,
                             size: searchSizeFilter,
                             date: searchDateFilter))
    }

    private func applyAllFiles(_ rows: [FileItem]) {
        // Prune only what just disappeared. A freshly renamed file is
        // selected before Spotlight has reported it, so "not in the new
        // rows" alone would wrongly deselect it.
        let gone = Set(allFileRows.map(\.url)).subtracting(rows.map(\.url))
        allFileRows = rows
        guard !gone.isEmpty else { return }
        if !selectedIDs.isDisjoint(with: gone) { selectedIDs.subtract(gone) }
        if let anchor = selectionAnchor, gone.contains(anchor) { selectionAnchor = nil }
        if let renaming = renamingItemID, gone.contains(renaming) { renamingItemID = nil }
        if let playing = AudioPreviewService.shared.playingURL, gone.contains(playing) {
            AudioPreviewService.shared.stop()
        }
    }

    private func refuseInAllFiles(_ action: String) -> Bool {
        guard isShowingAllFiles else { return false }
        reportOpError("All Files isn't a folder. Open a folder first to \(action).")
        return true
    }

    // MARK: Search filters

    /// Optional kind filter applied on top of the search query. `.all`
    /// means "don't filter by kind"; the others bucket items the same
    /// way GroupKey.type does.
    @Published var searchKindFilter: KindFilter = .all {
        didSet { cachedVisibleItems = nil; updateAllFilesRequest(); objectWillChange.send() }
    }
    @Published var searchSizeFilter: SizeFilter = .all {
        didSet { cachedVisibleItems = nil; updateAllFilesRequest(); objectWillChange.send() }
    }
    @Published var searchDateFilter: DateFilter = .all {
        didSet { cachedVisibleItems = nil; updateAllFilesRequest(); objectWillChange.send() }
    }
    /// Manually toggled via AddressBar's funnel button so the kind/size/
    /// date filter chips are reachable even when the user isn't
    /// currently searching — `visibleItems` already applies these
    /// filters unconditionally (see `hasActiveSearchFilter`); this flag
    /// only controls whether `SearchFilterBar` is showing so there's a
    /// way to SET a filter from a cold start (no search, no filter yet).
    @Published var filterBarVisible: Bool = false

    enum KindFilter: String, CaseIterable, Identifiable {
        case all = "All Kinds"
        case folder = "Folder"
        case image = "Image"
        case video = "Video"
        case audio = "Audio"
        case document = "Document"
        case archive = "Archive"
        case code = "Code"
        var id: String { rawValue }
    }

    enum SizeFilter: String, CaseIterable, Identifiable {
        case all = "Any Size"
        case tiny = "< 100 KB"
        case small = "< 1 MB"
        case medium = "< 16 MB"
        case large = "< 128 MB"
        case huge = "≥ 128 MB"
        var id: String { rawValue }
    }

    enum DateFilter: String, CaseIterable, Identifiable {
        case all = "Any Time"
        case today = "Today"
        case yesterday = "Yesterday"
        case lastWeek = "Last 7 Days"
        case lastMonth = "Last 30 Days"
        case thisYear = "Earlier This Year"
        var id: String { rawValue }
    }

    var hasActiveSearchFilter: Bool {
        searchKindFilter != .all || searchSizeFilter != .all || searchDateFilter != .all
    }

    func resetSearchFilters() {
        searchKindFilter = .all
        searchSizeFilter = .all
        searchDateFilter = .all
    }

    // In-flight operation state (Sprint 3)
    @Published var transferProgress: FileOperationProgress? = nil
    private var lastOperationProgress: FileOperationProgress?
    private var retryOperation: (() -> Void)?
    var canRetryOperation: Bool { retryOperation != nil && !hasActiveTransfer }
    func retryFailedOperation() { retryOperation?() }
    var hasOperationResults: Bool { lastOperationProgress != nil }
    func showOperationResults() {
        guard !hasActiveTransfer, let lastOperationProgress else { return }
        transferProgress = lastOperationProgress; transferDialogVisible = true
    }

    /// Gates the progress SHEET (separate from `transferProgress`, which
    /// always tracks the live op for `hasActiveTransfer`). The sheet is
    /// shown only after a short delay — a fast operation finishes first
    /// and never pops a dialog — and is auto-dismissed on success.
    @Published var transferDialogVisible: Bool = false

    /// True while a copy/move/compress/extract is mid-flight. Used to
    /// block a second operation from clobbering the active sheet's
    /// progress object and silently orphaning the first Task.
    var hasActiveTransfer: Bool {
        guard let p = transferProgress else { return false }
        return !p.isDone
    }

    /// Start tracking an op and arm the delayed sheet. Call instead of
    /// `transferProgress = progress`.
    func beginTransferSheet(_ progress: FileOperationProgress) {
        transferProgress = progress
        retryOperation = nil
        transferDialogVisible = false
        // Only pop the dialog if the op is still running after a beat.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.transferProgress === progress, !progress.isDone else { return }
            self.transferDialogVisible = true
        }
    }

    /// Called when an op finishes. Auto-dismisses the sheet on success
    /// (after a brief "Done" flash if it was visible); keeps it open on
    /// error so the user can read it.
    func finishTransferSheet(_ progress: FileOperationProgress) {
        guard transferProgress === progress else { return }
        lastOperationProgress = progress
        if progress.errorMessage != nil {
            transferDialogVisible = true            // always surface errors
        } else if transferDialogVisible {
            // Visible success → flash "Done", then close.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self, self.transferProgress === progress else { return }
                self.transferProgress = nil
                self.transferDialogVisible = false
            }
        } else {
            // Fast op — never shown, clean up silently.
            transferProgress = nil
        }
    }

    // MARK: History

    private var back: [URL] = []
    private var forward: [URL] = []

    var canGoBack: Bool { isShowingAllFiles || !back.isEmpty }
    var canGoForward: Bool { !isShowingAllFiles && !forward.isEmpty }
    var canGoUp: Bool { !isShowingAllFiles && currentURL.path != "/" }

    /// Back history in chronological order (oldest first). The address
    /// bar's ▾ dropdown reverses this to show the most recent at the
    /// top, matching every browser.
    var backHistory: [URL] { back }
    var forwardHistory: [URL] { forward }

    // MARK: Init

    init(startAt url: URL = FileManager.default.homeDirectoryForCurrentUser,
         directoryLoader: @escaping @Sendable (URL, Bool, OperationControl) throws -> [FileItem] = {
             try FileSystemService.listDirectory(at: $0, includeHidden: $1, control: $2)
         },
         fileOpener: @escaping (URL, @escaping (Error?) -> Void) -> Void = { url, completion in
             NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in completion(error) }
         }) {
        self.directoryLoader = directoryLoader
        self.fileOpener = fileOpener
        self.currentURL = url
        applyFolderSort()
        reload()
        startWatching()
        sortPersistenceEnabled = true
    }

    deinit { watcher.stop(); listingControl?.cancel(); listingTask?.cancel(); searchRowsTask?.cancel() }

    private func startWatching() {
        watcher.watch(currentURL) { [weak self] needsReload in
            // FSEvents already coalesces inside its 0.5s latency
            // window, but a folder receiving a flood of writes (a big
            // download / `tar -x`) still drives many callbacks. Add a
            // 300 ms post-event quiet period so reload fires at most
            // once per chunk of activity, not per chunk-of-FSEvent.
            if let self { FolderSizeService.shared.invalidateTree(self.currentURL) }
            if needsReload { self?.scheduleReload() }
        }
    }

    /// Coalesce reload requests from FSEvents so a stream of changes
    /// doesn't drive a stream of full directory enumerations. The
    /// latest call wins — older pending reloads are cancelled.
    private var reloadDebounceTask: Task<Void, Never>?

    private func scheduleReload() {
        if listingTask != nil { reloadPending = true; return }
        reloadDebounceTask?.cancel()
        reloadDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.reload()
            }
        }
    }

    // MARK: Navigation

    func navigate(to url: URL, recordHistory: Bool = true) {
        // Only refuse if the target isn't a directory at all (doesn't
        // exist, or is a regular file) — for that case leaving the user
        // where they are with an error makes sense.
        //
        // For directories we ALWAYS commit the navigation, even when
        // LaunchServices/POSIX reports them as unreadable (Downloads,
        // Documents, ~/Library/... under TCC). `reload()` knows how to
        // surface those as an empty folder with the "Access Denied" /
        // "Open System Settings" overlay; bailing early here used to
        // leave the previous folder's items rendered behind the error,
        // which looked like a corruption bug.
        // Validation belongs to the background listing. A synchronous
        // access probe here can freeze navigation to cloud/network folders.
        guard url.isFileURL else { reportOpError("Only local or mounted folder paths can be opened."); return }
        let leftAllFiles = leaveAllFiles()
        // All Files sits on top of `currentURL`; going there from it
        // mustn't push a duplicate history entry.
        if recordHistory && !(leftAllFiles && url == currentURL) { back.append(currentURL); forward.removeAll() }
        currentURL = url
        selectedIDs.removeAll()
        selectionAnchor = nil
        // Clear the query BEFORE the scope: setting scope first would
        // fire `searchQueryChanged()` with the old (non-empty) text and
        // briefly start a Spotlight query for the previous search scoped
        // to the new folder. Emptying the query first tears Spotlight
        // down cleanly. (Each folder starts query-less — Windows-style.)
        searchQuery = ""
        searchScope = .folder
        // Filter chips are per-location too (see resetSearchForNavigation).
        if hasActiveSearchFilter { resetSearchFilters() }
        filterBarVisible = false
        applyFolderSort()
        reload()
        startWatching()     // re-aim FSEvents at the new directory
        BookmarkService.shared.recordVisit(url)
    }

    func goBack()    {
        // Back from All Files returns to the folder underneath it.
        if leaveAllFiles() { reload(); startWatching(); return }
        guard let p = back.popLast()    else { return }; forward.append(currentURL); currentURL = p; selectedIDs.removeAll(); selectionAnchor = nil; resetSearchForNavigation(); applyFolderSort(); reload(); startWatching() }
    func goForward() { guard !isShowingAllFiles, let n = forward.popLast() else { return }; back.append(currentURL); currentURL = n; selectedIDs.removeAll(); selectionAnchor = nil; resetSearchForNavigation(); applyFolderSort(); reload(); startWatching() }
    func goUp() {
        guard !isShowingAllFiles else { return }
        let parent = currentURL.deletingLastPathComponent()
        guard parent.path != currentURL.path else { return }
        navigate(to: parent)
    }

    /// Jump to a specific entry in the back history (history dropdown).
    /// All entries newer than `target` (plus the current URL itself)
    /// get shovelled onto the forward stack so a subsequent `goForward`
    /// retraces the user's path.
    func goBack(to target: URL) {
        guard let idx = back.lastIndex(of: target) else { return }
        leaveAllFiles()
        // Everything strictly after `target` in `back`, plus current URL,
        // moves to forward. Reversed so popLast() yields them in the
        // user's original chronological order.
        let bumped = Array(back.suffix(from: idx + 1)) + [currentURL]
        forward.append(contentsOf: bumped.reversed())
        back = Array(back.prefix(idx))
        currentURL = target
        selectedIDs.removeAll()
        selectionAnchor = nil
        resetSearchForNavigation()
        applyFolderSort()
        reload()
        startWatching()
    }

    /// Mirror of `goBack(to:)` for the forward stack — used by the ▾
    /// dropdown next to the Forward button.
    func goForward(to target: URL) {
        guard let idx = forward.lastIndex(of: target) else { return }
        leaveAllFiles()
        // forward[idx] is the destination. Items AFTER idx in `forward`
        // are "between" current and target; they go back onto the back
        // stack so the user can rewind.
        let beforeTarget = Array(forward.suffix(from: idx + 1)).reversed()
        back.append(currentURL)
        back.append(contentsOf: beforeTarget)
        forward = Array(forward.prefix(idx))
        currentURL = target
        selectedIDs.removeAll()
        selectionAnchor = nil
        resetSearchForNavigation()
        applyFolderSort()
        reload()
        startWatching()
    }

    /// Clear any active search when navigating via history. `navigate`
    /// already does this inline (each fresh folder starts query-less,
    /// matching Windows), but Back/Forward used to skip it — leaving a
    /// folder-scoped Spotlight query alive and pointed at the *previous*
    /// folder, so its subtree results bled into the new listing.
    /// Guarded so we don't churn `searchQueryChanged()` when no search
    /// is active.
    private func resetSearchForNavigation() {
        // Kind/size/date chips are per-location, like Finder/Explorer —
        // a "Images only" filter set in Downloads shouldn't silently
        // hide files in the next folder. Collapse the manually-opened
        // bar too so the next folder starts clean.
        if hasActiveSearchFilter { resetSearchFilters() }
        filterBarVisible = false
        guard !searchQuery.isEmpty || searchScope != .folder else { return }
        // Clear the query BEFORE the scope (matching `navigate`) — the
        // reverse order briefly fires a Spotlight query for the old text
        // scoped to the new folder before tearing it down.
        searchQuery = ""
        searchScope = .folder
    }

    // MARK: Reload / sort

    private var reloadGeneration = UUID()
    private var lastListedURL: URL?
    private var listingTask: Task<Void, Never>?
    private var listingControl: OperationControl?
    private var reloadPending = false
    func reload() {
        if isShowingAllFiles { allFiles?.refresh(); return }
        if listingTask != nil, lastListedURL == currentURL {
            reloadPending = true
            return
        }
        listingControl?.cancel(); listingTask?.cancel()
        let generation = UUID(); reloadGeneration = generation
        let requestedURL = currentURL, includeHidden = showHidden
        if lastListedURL != requestedURL { items = [] }
        lastListedURL = requestedURL
        errorMessage = nil; permissionBlockedURL = nil; isLoading = true
        reloadPending = false
        let control = OperationControl(); listingControl = control
        let load = directoryLoader
        let searchSnapshot = searchRows.map(\.url)
        let searchGeneration = searchRowsGeneration
        listingTask = Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                let result = Result { try load(requestedURL, includeHidden, control) }
                let rows = control.isCancelled ? [] : searchSnapshot.compactMap { FileItem.from(url: $0) }
                return (result, rows)
            }.value
            guard !Task.isCancelled, let self, self.reloadGeneration == generation, self.currentURL == requestedURL else { return }
            self.listingTask = nil; self.listingControl = nil; self.isLoading = false
            if self.searchRowsGeneration == searchGeneration { self.searchRows = snapshot.1 }
            self.applyListing(snapshot.0)
            self.listingRevision += 1
            if self.reloadPending { self.reloadPending = false; self.scheduleReload() }
        }
    }

    private func hydrateSearchRows(_ urls: [URL]) {
        searchRowsTask?.cancel()
        let generation = UUID(); searchRowsGeneration = generation
        guard !urls.isEmpty else { searchRows = []; return }
        searchRowsTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let rows = await Task.detached(priority: .userInitiated) {
                urls.compactMap { FileItem.from(url: $0) }
            }.value
            guard !Task.isCancelled, let self, self.searchRowsGeneration == generation else { return }
            self.searchRows = rows
        }
    }

    private func applyListing(_ result: Result<[FileItem], Error>) {
        errorMessage = nil
        permissionBlockedURL = nil
        do {
            let list = try result.get()
            items = sorted(list)
            // Prune selection of URLs that no longer exist after the
            // listing refresh — external rename / delete via Finder /
            // Terminal would otherwise leave dangling IDs that fail
            // every subsequent operation silently.
            let folderIDs = Set(items.map(\.url))
            // A listing refresh only describes direct children. During a
            // search, selected results may live elsewhere in the tree or
            // on another volume; validate them against the displayed rows.
            let liveIDs = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? folderIDs : Set(visibleItems.map(\.url))
            // A newer listing is already queued (something changed while
            // this one ran), so what's missing here may only be too new.
            if !reloadPending, !selectedIDs.isSubset(of: liveIDs) {
                selectedIDs.formIntersection(liveIDs)
            }
            // Drop the shift-click anchor if the item it pointed at is
            // gone — otherwise a ⇧-click would extend from an invisible
            // pivot and produce surprising selections.
            if !reloadPending, let anchor = selectionAnchor, !liveIDs.contains(anchor) {
                selectionAnchor = nil
            }
            // Abandon an inline rename whose file vanished externally
            // (Finder/Terminal delete or move while editing) — same
            // stuck-keyboard hazard as the navigation case.
            if !reloadPending, let r = renamingItemID, !liveIDs.contains(r) {
                renamingItemID = nil
            }
            // Invalidate cached folder sizes for items that no longer
            // exist. Other entries stay cached — the user paid for
            // them once and the underlying tree may not have changed.
            FolderSizeService.shared.invalidateMissing(from: folderIDs, in: currentURL)
            // Stop inline audio preview if the playing track just
            // vanished from the listing (trashed / deleted / moved) —
            // otherwise it keeps playing for a file that's no longer
            // visible anywhere.
            if let playing = AudioPreviewService.shared.playingURL,
               !liveIDs.contains(playing) {
                AudioPreviewService.shared.stop()
            }
        } catch let err as FileSystemServiceError {
            items = []
            selectedIDs.removeAll()
            selectionAnchor = nil
            errorMessage = err.localizedDescription
            // Surface a separate flag for TCC-protected paths so the UI
            // can render an "Open System Settings" button rather than
            // just text.
            if case .permissionDenied(let url, let isTCC) = err, isTCC {
                permissionBlockedURL = url
            }
        } catch {
            items = []
            selectedIDs.removeAll()
            selectionAnchor = nil
            errorMessage = "\(error.localizedDescription)"
        }
    }

    func setSort(_ key: FileItem.SortKey) {
        if sortKey == key { sortAscending.toggle() }
        else { sortKey = key; sortAscending = true }
        items = sorted(items)
    }

    private func sorted(_ list: [FileItem]) -> [FileItem] {
        let dirs = list.filter { $0.isDirectory && !$0.isPackage }
        let files = list.filter { !($0.isDirectory && !$0.isPackage) }
        let cmp: (FileItem, FileItem) -> Bool
        switch sortKey {
        case .name:
            cmp = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .typeLabel:
            cmp = { $0.typeLabel.localizedStandardCompare($1.typeLabel) == .orderedAscending }
        case .dateLastOpened:
            // dateAccessed = "Date Last Opened" in Finder terms.
            cmp = { ($0.dateAccessed ?? .distantPast) < ($1.dateAccessed ?? .distantPast) }
        case .dateModified:
            cmp = { ($0.dateModified ?? .distantPast) < ($1.dateModified ?? .distantPast) }
        case .dateCreated:
            cmp = { ($0.dateCreated ?? .distantPast) < ($1.dateCreated ?? .distantPast) }
        case .size:
            cmp = { ($0.size ?? -1) < ($1.size ?? -1) }
        case .tags:
            // Sort by the first tag name; untagged items collate last.
            // Stable secondary on name keeps groups within the same tag
            // alphabetised instead of arbitrary.
            cmp = { lhs, rhs in
                let l = lhs.tagNames.first ?? "\u{10FFFF}"
                let r = rhs.tagNames.first ?? "\u{10FFFF}"
                let primary = l.localizedStandardCompare(r)
                if primary != .orderedSame { return primary == .orderedAscending }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
        // Negating a strict comparator makes equal keys compare true in
        // both directions. Reverse the arguments for descending order.
        let order = sortAscending ? cmp : { cmp($1, $0) }
        return dirs.sorted(by: order) + files.sorted(by: order)
    }

    // MARK: Undo / Redo

    /// Per-tab undo stack. Each operation supplies its own undo and
    /// redo closures; the stack is purely in-memory and scoped to
    /// this tab, so closing the tab discards its history. 50 deep is
    /// enough to recover from "I made a few wrong renames in a row"
    /// without unbounded memory.
    private struct UndoableOperation {
        let actionName: String
        let undo: () throws -> Void
        let redo: () throws -> Void
    }
    private var undoStack: [UndoableOperation] = []
    private var redoStack: [UndoableOperation] = []
    private let undoStackLimit = 50

    /// Drives the Edit menu's Undo / Redo enabled state + label.
    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false
    @Published private(set) var undoActionName: String = ""
    @Published private(set) var redoActionName: String = ""

    fileprivate func recordUndoable(actionName: String,
                                    undo: @escaping () throws -> Void,
                                    redo: @escaping () throws -> Void) {
        undoStack.append(UndoableOperation(actionName: actionName,
                                           undo: undo, redo: redo))
        if undoStack.count > undoStackLimit {
            undoStack.removeFirst()
        }
        // Any new operation invalidates the redo stack — standard
        // undo-tree → linear-history collapse.
        redoStack.removeAll()
        refreshUndoState()
    }

    private func refreshUndoState() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        undoActionName = undoStack.last?.actionName ?? ""
        redoActionName = redoStack.last?.actionName ?? ""
    }

    func performUndo() {
        guard !hasActiveTransfer, let op = undoStack.last else { return }
        do {
            try op.undo()
            undoStack.removeLast(); redoStack.append(op)
            refreshUndoState(); reload()
        } catch { reportOpError(error.localizedDescription); reload() }
    }

    func performRedo() {
        guard !hasActiveTransfer, let op = redoStack.last else { return }
        do {
            try op.redo()
            redoStack.removeLast(); undoStack.append(op)
            refreshUndoState(); reload()
        } catch { reportOpError(error.localizedDescription); reload() }
    }

    // MARK: Selection helpers

    /// Resolve actions and previews against the same rows the user sees,
    /// including recursive, global, tag and content-search results.
    var selectedURLs: [URL] {
        displayItems.filter { selectedIDs.contains($0.url) }.map(\.url)
    }

    /// Replace the selection with a single item and arm the shift-click
    /// anchor on it — the same thing every file manager does on a plain
    /// click.
    func selectOnly(_ url: URL) {
        selectedIDs = [url]
        selectionAnchor = url
        selectionCursor = url
    }

    /// Toggle one item in/out of the selection (⌘-click) and update the
    /// anchor so a subsequent ⇧-click extends from this item.
    func toggleSelection(_ url: URL) {
        if selectedIDs.contains(url) {
            selectedIDs.remove(url)
        } else {
            selectedIDs.insert(url)
        }
        selectionAnchor = url
        selectionCursor = url
    }

    /// Internal hook for views (Details Table) that don't go through
    /// our explicit `selectOnly/toggleSelection/selectRange` API — they
    /// can still keep the anchor consistent by calling this whenever a
    /// click lands. Leading underscore so it's clearly "internal use".
    func _setAnchor(_ url: URL?) {
        selectionAnchor = url
        selectionCursor = url
    }

    /// Select every visible item. ⌘A standard.
    func selectAllVisible() {
        let urls = displayItems.map(\.url)
        selectedIDs = Set(urls)
        selectionAnchor = urls.first
        selectionCursor = urls.last
    }

    /// Select every visible item between the anchor and `url` inclusive.
    /// Falls back to selecting just `url` if there's no anchor. The anchor
    /// stays put so successive ⇧-clicks always grow / shrink from the
    /// same pivot — Finder / Explorer behaviour.
    func selectRange(to url: URL) {
        let visible = displayItems
        guard let endIdx = visible.firstIndex(where: { $0.url == url }) else {
            return
        }
        let startIdx: Int
        if let anchor = selectionAnchor, selectedIDs.contains(anchor),
           let idx = visible.firstIndex(where: { $0.url == anchor }) {
            startIdx = idx
        } else {
            startIdx = endIdx
            selectionAnchor = url
        }
        let (lo, hi) = startIdx <= endIdx ? (startIdx, endIdx) : (endIdx, startIdx)
        selectedIDs = Set(visible[lo...hi].map(\.url))
        selectionCursor = url
    }

    /// Where keyboard movement starts. Lasso, Table clicks and Esc change
    /// `selectedIDs` directly, so a remembered cursor only counts while it
    /// is still selected.
    func keyboardPivot(forward: Bool) -> URL? {
        if let cursor = selectionCursor, selectedIDs.contains(cursor),
           displayItems.contains(where: { $0.url == cursor }) {
            return cursor
        }
        let selected = selectedURLs
        return forward ? selected.last : selected.first
    }

    /// Arrow / Page / Home / End / type-ahead all land here.
    func keyboardSelect(_ url: URL, extend: Bool) {
        if extend {
            if selectionAnchor.map({ !selectedIDs.contains($0) }) ?? true {
                selectionAnchor = keyboardPivot(forward: true)
            }
            selectRange(to: url)
        } else {
            selectOnly(url)
        }
        revealURL = url
    }

    /// Items bucketed by the current `groupBy` key. For `.none`, returns
    /// a single bucket with the entire list. Buckets come back in a
    /// stable order defined by `GroupKey.sortOrder`.
    var groupedItems: [(bucket: String, items: [FileItem])] {
        let key = groupBy
        let visible = visibleItems
        guard key != .none else { return [("", visible)] }
        let groups = Dictionary(grouping: visible) { key.bucket(for: $0) }
        return groups
            .sorted { key.sortOrder(of: $0.key) < key.sortOrder(of: $1.key) }
            .map { (bucket: $0.key, items: $0.value) }
    }

    /// Items the user actually sees — folder listing, local filter, or
    /// Spotlight results depending on `searchScope` + `searchQuery`,
    /// further trimmed by the active kind/size/date filter chips.
    var visibleItems: [FileItem] {
        if let cachedVisibleItems { return cachedVisibleItems }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [FileItem]
        if isShowingAllFiles {
            // The name filter here only bridges the gap until the new
            // query returns. Content matches can't be re-checked locally.
            base = sorted(q.isEmpty || searchContents
                          ? allFileRows
                          : allFileRows.filter { $0.name.localizedCaseInsensitiveContains(q) })
        } else if q.isEmpty {
            base = items
        } else if searchScope == .thisMac {
            // System-wide: results come exclusively from Spotlight.
            // Spotlight returns relevance order; pipe through our
            // sorter so column-header clicks re-order globally.
            base = sorted(searchRows)
        } else {
            // Folder scope: in-memory `items.filter` gives instant
            // direct-child matches while Spotlight (scoped to
            // currentURL) catches subdirectory matches. Merge,
            // dedupe by URL, then sort.
            let local = items.filter { $0.name.localizedCaseInsensitiveContains(q) }
            var seen = Set(local.map(\.url))
            var merged = local
            for item in searchRows where seen.insert(item.url).inserted { merged.append(item) }
            base = sorted(merged)
        }
        // Filter chips only kick in once the user has set at least one
        // — most folders the user opens shouldn't pay for the predicate
        // chain on every cell update.
        guard hasActiveSearchFilter else { cachedVisibleItems = base; return base }
        let filtered = base.filter {
            matchesKindFilter($0)
                && matchesSizeFilter($0)
                && matchesDateFilter($0)
        }
        cachedVisibleItems = filtered
        return filtered
    }

    // MARK: - Filter predicates

    private func matchesKindFilter(_ item: FileItem) -> Bool {
        switch searchKindFilter {
        case .all: return true
        case .folder: return item.isDirectory && !item.isPackage
        default:
            // Reuse GroupKey.type's bucketing logic so "Image" / "Video"
            // / etc. mean exactly the same thing in both places.
            return GroupKey.type.bucket(for: item) == searchKindFilter.rawValue
        }
    }

    private func matchesSizeFilter(_ item: FileItem) -> Bool {
        switch searchSizeFilter {
        case .all: return true
        default:
            // Folders fall outside every size bucket — we don't know
            // their size without a recursive scan. Skip when a size
            // filter is active.
            if item.isDirectory && !item.isPackage { return false }
            let bytes = item.size ?? 0
            switch searchSizeFilter {
            case .tiny:   return bytes < 102_400
            case .small:  return bytes < 1_048_576
            case .medium: return bytes < 16_777_216
            case .large:  return bytes < 134_217_728
            case .huge:   return bytes >= 134_217_728
            default: return true
            }
        }
    }

    private func matchesDateFilter(_ item: FileItem) -> Bool {
        switch searchDateFilter {
        case .all: return true
        default:
            guard let date = item.dateModified else { return false }
            let cal = Calendar.current
            let now = Date()
            switch searchDateFilter {
            case .today:      return cal.isDateInToday(date)
            case .yesterday:  return cal.isDateInYesterday(date)
            case .lastWeek:
                let cutoff = cal.date(byAdding: .day, value: -7, to: now) ?? now
                return date >= cutoff
            case .lastMonth:
                let cutoff = cal.date(byAdding: .day, value: -30, to: now) ?? now
                return date >= cutoff
            case .thisYear:
                return cal.component(.year, from: date) == cal.component(.year, from: now)
            default: return true
            }
        }
    }

    /// Snapshot of `searchQuery` after a tag-search seed so a follow-up
    /// `searchQueryChanged()` knows not to clobber the live tag query
    /// with a filename query. Any user-driven edit changes the field
    /// to something else and clears the snapshot.
    private var tagSearchSnapshot: String? = nil

    /// Called whenever `searchQuery` or `searchScope` changes. Starts /
    /// stops the Spotlight query so it stays in sync.
    ///
    /// Both scopes now drive a Spotlight query — `.folder` scopes it to
    /// the current URL so subdirectory matches come back (Windows
    /// Explorer's default behaviour), and `.thisMac` scopes it across
    /// the whole indexed system. The in-memory `items.filter(...)` pass
    /// is still done in `visibleItems` so direct-child matches show
    /// instantly while Spotlight catches up with deeper results.
    private func searchQueryChanged() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // If we're in tag mode and the field still matches the seeded
        // tag name, leave the live tag query alone.
        if let snap = tagSearchSnapshot, snap == searchQuery {
            return
        }
        tagSearchSnapshot = nil   // any divergence exits tag mode

        // Inside All Files the search field narrows that view.
        if isShowingAllFiles {
            spotlightService = nil
            updateAllFilesRequest()
            return
        }

        if q.isEmpty {
            spotlightService?.stop()
            spotlightService = nil
            spotlightForwarder = nil
            return
        }

        if spotlightService == nil {
            let s = SpotlightSearchService()
            spotlightService = s
        }
        let scopeURL: URL? = (searchScope == .folder) ? currentURL : nil
        spotlightService?.search(q, scope: scopeURL, contents: searchContents)
    }

    /// Convenience for the ⌘⇧F shortcut — flip into global mode and
    /// keep whatever the user has typed.
    func switchToGlobalSearch() {
        searchScope = .thisMac
    }

    /// Spin up a global Spotlight query for files carrying `tagName`.
    /// Sidebar Tags entries call this — selecting "Red" effectively
    /// turns the file list into "all Red-tagged files on this Mac",
    /// using Spotlight's `kMDItemUserTags` index for the match.
    func searchByTag(_ tagName: String) {
        if leaveAllFiles() { reload(); startWatching() }
        resetSearchFilters()
        // Provision the spotlight wrapper before switching scope so
        // `searchQueryChanged()` finds something to re-use.
        if spotlightService == nil {
            let s = SpotlightSearchService()
            spotlightService = s
        }
        // Stash snapshot BEFORE the scope change, and suppress the
        // scope's didSet so it doesn't immediately clear it. Without
        // both, the chain would be:
        //   1. scope=.thisMac → didSet clears snapshot, fires
        //      searchQueryChanged → spotlight starts a filename query
        //      on a stale `searchQuery`
        //   2. snapshot = tagName, searchQuery = tagName → didSet sees
        //      snap == query → early return (but the filename query
        //      from step 1 is still alive)
        //   3. spotlight.searchByTag overwrites — but step 1's query
        //      already churned the UI for one render.
        tagSearchSnapshot = tagName
        suppressScopeReset = true
        searchScope = .thisMac
        suppressScopeReset = false
        searchQuery = tagName
        spotlightService?.searchByTag(tagName, scope: nil)
    }

    /// Reset to local folder search when the user dismisses search.
    func resetSearch() {
        searchScope = .folder
        searchQuery = ""
        resetSearchFilters()
    }

    // MARK: Open

    /// Default-open the current selection. Files launch in their
    /// associated app; the first directory in **visible** order takes
    /// the tab into itself. Walking the visible order (not the sorted
    /// path order we used before) means the "first dir" is the one
    /// closest to the top of the user's list — predictable when they
    /// hit Enter on a mixed selection.
    func openSelected() {
        let selected = selectedURLs
        for url in selected { openEntry(url) }
    }

    /// File classification runs off the UI thread. Launch failures are surfaced
    /// through the same operation banner as other file actions.
    func openEntry(_ url: URL) {
        Task { [weak self] in
            let item = await Task.detached(priority: .userInitiated) {
                FileItem.from(url: url.resolvingSymlinksInPath())
            }.value
            guard let self else { return }
            guard let item else { self.reportOpError("Cannot open \(url.lastPathComponent): the item is missing or inaccessible."); return }
            if item.isDirectory && !item.isPackage { self.navigate(to: item.url); return }
            self.fileOpener(url) { [weak self] error in
                guard let error else { return }
                Task { @MainActor in self?.reportOpError("Could not open \(url.lastPathComponent): \(error.localizedDescription)") }
            }
        }
    }

    // MARK: Duplicate

    /// Finder's ⌘D — copy each selected item next to itself, then
    /// select the duplicates so the user can immediately rename them.
    func duplicateSelected() {
        guard !selectedURLs.isEmpty, !refuseInAllFiles("duplicate items") else { return }
        transferDropped(selectedURLs, to: currentURL, mode: .copy)
    }

    // MARK: New folder

    func createNewFolder() {
        if refuseInAllFiles("create a folder") { return }
        do {
            let url = try FileOperationService.createNewFolder(in: currentURL)
            reload()
            // Pre-select + put it into rename mode so the user can type a name.
            selectedIDs = [url]
            renamingItemID = url
            let record = try TransferRecord(source: url, destination: url, move: false, backup: nil)
            recordTransferUndo([record], move: false)

        } catch {
            reportOpError(error.localizedDescription)
        }
    }

    /// Create an empty file from a built-in template (plain text only
    /// for now). Pre-selects + opens inline rename, same as new folder.
    func createNewFile(baseName: String, extension ext: String, contents: Data? = nil) {
        if refuseInAllFiles("create a file") { return }
        do {
            let url = try FileOperationService.createNewFile(
                in: currentURL,
                baseName: baseName,
                extension: ext,
                contents: contents
            )
            reload()
            selectOnly(url)
            renamingItemID = url
            revealURL = url
            let record = try TransferRecord(source: url, destination: url, move: false, backup: nil)
            recordTransferUndo([record], move: false)

        } catch {
            reportOpError(error.localizedDescription)
        }
    }

    // MARK: Rename

    func beginRenameSelected() {
        let selected = selectedURLs
        let cursor = selectionCursor.flatMap { selected.contains($0) ? $0 : nil }
        guard let url = cursor ?? selected.first else { return }
        beginRename(url)
    }

    /// Rename exactly this item, even if several are selected.
    func beginRename(_ url: URL) {
        selectOnly(url)
        renamingItemID = url
        revealURL = url
    }

    func commitRename(_ url: URL, to newName: String) {
        // Stamp the end-of-rename time on EVERY exit path (incl. the
        // extension-change alert and the error path) so the dismissing
        // click can't re-arm a slow-click rename. `defer` runs after the
        // modal returns, i.e. right before the queued mouseUp is handled.
        defer { lastRenameEndedAt = Date() }
        // Finder-style extension-change guard: if the user altered a
        // file's extension, confirm — and let them keep the original.
        // Returns the (possibly adjusted) name to actually apply, or
        // nil if the rename should be abandoned.
        guard let resolvedName = resolveExtensionChange(for: url, proposed: newName) else {
            renamingItemID = nil
            return
        }
        let newName = resolvedName
        do {
            let newURL = try FileOperationService.rename(url, to: newName)
            renamingItemID = nil
            // Leaving the field without a change is not an operation: it
            // must not add an Undo step or discard the Redo history.
            guard newURL.path != url.path else { return }
            reload()
            selectOnly(newURL)
            revealURL = newURL
            let history = try RenameHistory([(url, newURL)])
            recordUndoable(actionName: "Rename", undo: { try history.toggle() }, redo: { try history.toggle() })

        } catch {
            reportOpError(error.localizedDescription)
            renamingItemID = nil
        }
    }

    /// Finder's "Are you sure you want to change the extension?" guard.
    /// Returns the name to apply: the proposed name when there's no
    /// extension change (or the user confirms it), the proposed stem
    /// re-joined with the ORIGINAL extension when they choose "Keep",
    /// or nil if they cancel out of the alert entirely.
    private func resolveExtensionChange(for url: URL, proposed: String) -> String? {
        // Only files — folders don't carry meaningful extensions, and a
        // folder literally named "My.archive" shouldn't trigger this.
        if FileSystemService.isReadableDirectory(url) { return proposed }

        let oldExt = url.pathExtension
        let newExt = (proposed as NSString).pathExtension
        // No original extension, or unchanged (case-insensitive) → no
        // prompt. Adding an extension where there was none is allowed
        // silently, matching Finder.
        guard !oldExt.isEmpty,
              oldExt.lowercased() != newExt.lowercased() else { return proposed }

        let alert = NSAlert()
        if newExt.isEmpty {
            alert.messageText = "Are you sure you want to remove the extension “.\(oldExt)”?"
        } else {
            alert.messageText = "Are you sure you want to change the extension from “.\(oldExt)” to “.\(newExt)”?"
        }
        alert.informativeText = "If you make this change, your file may open in a different application."
        // First button is the default (Return) — Finder defaults to
        // keeping the original extension, the safe choice.
        alert.addButton(withTitle: "Keep “.\(oldExt)”")
        alert.addButton(withTitle: newExt.isEmpty ? "Remove" : "Use “.\(newExt)”")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            // Keep original extension: proposed stem + ".oldExt".
            let stem = (proposed as NSString).deletingPathExtension
            return stem.isEmpty ? proposed : "\(stem).\(oldExt)"
        case .alertSecondButtonReturn:
            return proposed   // use the new extension (or remove it)
        default:
            return nil        // shouldn't happen with two buttons
        }
    }

    func cancelRename() {
        renamingItemID = nil
        lastRenameEndedAt = Date()
    }

    // MARK: Trash / delete

    func moveSelectedToTrash() {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        let trashed = FileOperationService.moveToTrash(urls)
        let failedCount = urls.count - trashed.count
        if trashed.isEmpty {
            reportOpError("No items could be moved to Trash (permission?).")
        } else {
            // Surface partial failure — previously a 2-of-5 failure was
            // silent and looked like the command half-worked.
            if failedCount > 0 {
                reportOpError("\(failedCount) item\(failedCount == 1 ? "" : "s") couldn't be moved to Trash (permission or in use).")
            }
            let history = TrashHistory(trashed)
            recordUndoable(actionName: "Move to Trash", undo: { try history.apply(restore: true) },
                           redo: { try history.apply(restore: false) })

        }
        reload()
    }

    /// Permanent delete — caller must already have shown a confirmation.
    /// Continues through partial failures (consistent with moveToTrash);
    /// surfaces any per-item errors in `errorMessage`.
    func permanentlyDeleteSelected() {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        let errors = FileOperationService.permanentlyDelete(urls)
        if !errors.isEmpty {
            let preview = errors.prefix(5).joined(separator: "\n")
            let extra = errors.count > 5 ? "\n…and \(errors.count - 5) more." : ""
            reportOpError(preview + extra)
        }
        reload()
    }

    // MARK: Paste (Cut/Copy → here)

    func paste() {
        // Resolves to the internal clipboard when the system pasteboard
        // still holds what WE wrote (preserving Cut = move semantics),
        // or to file URLs another app (Finder…) copied since. nil when
        // neither offers files.
        if refuseInAllFiles("paste") { return }
        guard let contents = ClipboardService.shared.resolvePasteContents() else { return }
        guard !hasActiveTransfer else {
            reportOpError("Another file operation is in progress. Wait for it to finish.")
            return
        }
        let urls = contents.urls
        let move = contents.move
        let destination = currentURL

        let progress = FileOperationProgress()
        beginTransferSheet(progress)

        // App-modal conflict prompt (NSAlert) — floats above the
        // progress sheet. The previous sheet-based resolver couldn't
        // present over the progress sheet, hanging same-folder pastes.
        // `transfer()` caches the "Apply to All" answer internally, so
        // we don't need the old batchBlanketDecision plumbing here.
        let resolver = ConflictPrompt.resolver()

        let start = Date()
        let verb = move ? "moved" : "copied"
        Task.detached(priority: .userInitiated) {
            let pairs = await FileOperationService.transfer(
                urls,
                to: destination,
                move: move,
                progress: progress,
                resolver: resolver
            )
            let elapsed = Date().timeIntervalSince(start)
            await MainActor.run { [weak self] in
                guard let self = self else { return }
                if move && progress.succeeded == urls.count { ClipboardService.shared.clear() }
                self.reload()
                self.finishTransferSheet(progress)
                self.recordTransferUndo(pairs, move: move)
                let failed = progress.failedSources
                self.retryOperation = failed.isEmpty ? nil : { [weak self] in self?.transferDropped(failed, to: destination, mode: move ? .move : .copy) }
                NotificationService.notifyOperationCompleted(
                    title: progress.isCancelled ? "Transfer cancelled" : "\(verb.capitalized) \(progress.succeeded) item(s)",
                    body: destination.lastPathComponent,
                    elapsed: elapsed,
                    tab: self
                )
            }
        }
    }

    func dismissTransferDialog() {
        transferProgress = nil
        transferDialogVisible = false
    }

    /// Shared Undo/Redo wiring for `paste()` and `transferDropped()`.
    /// `pairs` are the (source, actual-destination) results FileOperation-
    /// Service.transfer reports — actual because "Keep Both" conflicts
    /// resolve to a uniquified path, not the naive
    /// `destinationFolder/source.lastPathComponent` guess. Items whose
    /// conflict was resolved as "Replace" are already excluded by
    /// `transfer` itself (see its doc comment) since reversing those
    /// would need to also restore whatever they overwrote.
    private func recordTransferUndo(_ records: [TransferRecord], move: Bool) {
        guard !records.isEmpty else { return }
        func apply(undo: Bool) throws {
            var errors: [String] = []
            let ordered = undo ? Array(records.reversed()) : records
            for record in ordered {
                do { if undo { try record.undo() } else { try record.redo() } }
                catch { errors.append(error.localizedDescription) }
            }
            if !errors.isEmpty { throw SafeFiles.error(errors.joined(separator: "\n")) }
        }
        recordUndoable(actionName: move ? "Move" : "Copy", undo: { try apply(undo: true) }, redo: { try apply(undo: false) })
    }

    // MARK: Batch rename

    /// Apply a batch rename plan from BatchRenameDialog. `mapping`
    /// keys are the original URLs; values are the new last-path
    /// components.
    ///
    /// Done in two passes because `[URL: String]` has no defined order
    /// and a chain like A→B, B→C blows up if processed B→C-first
    /// (target taken) or A→B-first (B no longer exists when we get to
    /// the second rename). Renaming everything to a unique temp name
    /// first eliminates that dependency.
    func applyBatchRename(_ mapping: [URL: String]) {
        guard !hasActiveTransfer, !mapping.isEmpty else { return }
        let plan = mapping.map { ($0.key, $0.key.deletingLastPathComponent().appendingPathComponent($0.value)) }
        // Validate BEFORE moving any source to a temporary name.
        do { for name in mapping.values { try SafeFiles.validateName(name) } }
        catch { reportOpError(error.localizedDescription); return }
        let progress = FileOperationProgress()
        progress.total = mapping.count
        beginTransferSheet(progress)
        Task.detached(priority: .userInitiated) {
            var errors: [String] = []
            var history: RenameHistory?
            do {
                try await OperationQueue.shared.acquire(progress.control)
                do {
                    try BatchRenamer.apply(plan, control: progress.control)
                    history = try RenameHistory(plan)
                } catch { errors.append(error.localizedDescription) }
                await OperationQueue.shared.release()
            } catch is CancellationError { }
            catch { errors.append(error.localizedDescription) }
            let finalErrors = errors
            let completedHistory = history
            await MainActor.run {
                if let history = completedHistory {
                    self.recordUndoable(actionName: "Batch Rename", undo: { try history.toggle() }, redo: { try history.toggle() })
                    progress.processed = mapping.count; progress.succeeded = mapping.count
                }
                progress.finish(errors: finalErrors)
                self.reload(); self.finishTransferSheet(progress)
            }
        }
    }

    func browseArchive(_ archive: URL) {
        guard !hasActiveTransfer else { return }
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Result { try ArchiveService.list(archive) } }.value
            guard let self else { return }
            do {
                let entries = try result.get()
                let alert = NSAlert()
                alert.messageText = archive.lastPathComponent
                alert.informativeText = "\(entries.count) entries. Select files/folders to extract into a new folder. Links and special files are rejected."
                let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 4
                let visible = Array(entries.prefix(2000))
                let buttons = visible.map { entry -> NSButton in
                    let button = NSButton(checkboxWithTitle: entry.id, target: nil, action: nil)
                    button.state = .on; stack.addArrangedSubview(button); return button
                }
                if entries.count > visible.count { stack.addArrangedSubview(NSTextField(labelWithString: "Showing the first 2,000 entries. Extract All includes the rest.")) }
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 300))
                scroll.hasVerticalScroller = true; scroll.documentView = stack
                stack.frame = NSRect(x: 0, y: 0, width: 520, height: max(300, stack.fittingSize.height))
                alert.accessoryView = scroll
                alert.addButton(withTitle: "Extract Selected"); alert.addButton(withTitle: "Extract All"); alert.addButton(withTitle: "Cancel")
                let response = alert.runModal()
                guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
                let selected = response == .alertFirstButtonReturn ? Set(zip(visible, buttons).filter { $0.1.state == .on }.map { $0.0.id }) : nil
                if let selected, selected.isEmpty { return }
                guard !self.hasActiveTransfer else { return }
                let progress = FileOperationProgress(); self.beginTransferSheet(progress)
                Task.detached(priority: .userInitiated) {
                    await ArchiveService.extract([archive], progress: progress, selected: selected)
                    await MainActor.run { self.reload(); self.finishTransferSheet(progress) }
                }
            } catch { self.reportOpError(error.localizedDescription) }
        }
    }

    // MARK: Archive ops

    /// Compress the current selection into a .zip alongside the items.
    func compressSelection() {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        guard !hasActiveTransfer else {
            reportOpError("Another file operation is in progress. Wait for it to finish.")
            return
        }
        let progress = FileOperationProgress()
        beginTransferSheet(progress)
        Task.detached(priority: .userInitiated) {
            await ArchiveService.compress(urls, progress: progress)
            await MainActor.run { [weak self] in
                self?.reload()
                self?.finishTransferSheet(progress)
            }
        }
    }

    /// Extract every selected archive into its containing folder.
    /// Supports `.zip`, `.tar`, `.tar.gz`/`.tgz`, `.tar.bz2`/`.tbz`,
    /// `.tar.xz`/`.txz`. ArchiveService handles the dispatch.
    func extractSelection() {
        extractArchives(selectedURLs.filter { ArchiveService.supports($0) })
    }
    private func extractArchives(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !hasActiveTransfer else {
            reportOpError("Another file operation is in progress. Wait for it to finish.")
            return
        }
        let progress = FileOperationProgress(); beginTransferSheet(progress)
        Task.detached(priority: .userInitiated) {
            await ArchiveService.extract(urls, progress: progress)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.reload(); self.finishTransferSheet(progress)
                let failed = progress.failedSources
                self.retryOperation = failed.isEmpty ? nil : { [weak self] in self?.extractArchives(failed) }
            }
        }
    }

    // MARK: Drag-and-drop entry

    /// Override knob for the drop callback so the user can force a
    /// copy or a move regardless of same/cross-volume default. Read
    /// by `transferDropped(_:to:mode:)` at the moment of drop.
    enum DropMode {
        case auto    // same-volume → move, cross-volume → copy
        case copy    // ⌥ held — always copy
        case move    // ⌘ held — always move
    }

    /// Called by the file list / sidebar when a drop lands. Mirrors
    /// Windows Explorer's default: same-volume → move, cross-volume →
    /// copy. ⌥/⌘ at drop time forces the opposite via `mode`.
    func transferDropped(_ sources: [URL], to destination: URL, mode: DropMode = .auto) {
        // Expand a single-item gesture-view drag back into the multi-
        // selection it represented — SwiftUI's .onDrag can only put ONE
        // item into a drag session, so Icons/Compact/Grouped register
        // the full selection in DragSessionRegistry at drag start.
        // Multi-item drags (Details native drag, Finder) pass through.
        var sources = DragSessionRegistry.shared.expand(sources)
        // Re-filter after expansion: callers only same-folder-filtered
        // the GRABBED item; expanded members may already live in (or BE)
        // the destination.
        sources = sources.filter {
            $0 != destination && (mode == .copy || $0.deletingLastPathComponent() != destination)
        }
        guard !sources.isEmpty else { return }
        guard !hasActiveTransfer else {
            reportOpError("Another file operation is in progress. Wait for it to finish.")
            return
        }
        let move: Bool
        switch mode {
        case .auto: move = sameVolume(sources, destination)
        case .copy: move = false
        case .move: move = true
        }
        let progress = FileOperationProgress()
        beginTransferSheet(progress)

        let resolver = ConflictPrompt.resolver()

        Task.detached(priority: .userInitiated) {
            let pairs = await FileOperationService.transfer(
                sources, to: destination, move: move,
                progress: progress, resolver: resolver
            )
            await MainActor.run { [weak self] in
                self?.reload()
                self?.finishTransferSheet(progress)
                self?.recordTransferUndo(pairs, move: move)
                let failed = progress.failedSources
                self?.retryOperation = failed.isEmpty ? nil : { [weak self] in self?.transferDropped(failed, to: destination, mode: move ? .move : .copy) }
            }
        }
    }

    /// Resource-key based volume comparison — if any source lives on a
    /// different volume than the destination, treat the whole batch as a
    /// copy. Windows Explorer uses this same all-or-nothing rule.
    private func sameVolume(_ urls: [URL], _ destination: URL) -> Bool {
        let destVol = (try? destination.resourceValues(forKeys: [.volumeURLKey]))?.volume
        for src in urls {
            let srcVol = (try? src.resourceValues(forKeys: [.volumeURLKey]))?.volume
            if srcVol != destVol { return false }
        }
        return true
    }
}

