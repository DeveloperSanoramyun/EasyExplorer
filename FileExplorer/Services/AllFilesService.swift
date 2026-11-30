//
//  AllFilesService.swift
//  FileExplorer
//
//  Backs the sidebar's "All Files" view: the user's files from every
//  folder, newest first.
//
//  A home folder easily holds more than a million files, so this never
//  asks Spotlight for all of them at once. It looks at the last 7 days
//  first and only widens the window while a page isn't full. Every file
//  inside a window is newer than every file outside it, so the page is
//  always the true newest N.
//

import Foundation

@MainActor
final class AllFilesService: ObservableObject {

    /// What the user is asking to see. Filters are part of the Spotlight
    /// predicate — filtering only the loaded page would make rare kinds
    /// or large files look like they don't exist.
    struct Request: Equatable {
        var name = ""
        var contents = false
        var kind: TabViewModel.KindFilter = .all
        var size: TabViewModel.SizeFilter = .all
        var date: TabViewModel.DateFilter = .all
    }

    @Published private(set) var items: [FileItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = false
    @Published private(set) var notice: String?

    static let pageSize = 500
    private var limit = AllFilesService.pageSize
    private var request: Request?

    /// Look-back windows in days; nil means no limit. A date filter
    /// replaces the ladder with its own fixed range.
    private static let ladder: [Int?] = [7, 30, 365, nil]
    private var windowIndex = 0

    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var generation = UUID()
    private var hydrateTask: Task<Void, Never>?

    deinit {
        query?.stop()
        observers.forEach(NotificationCenter.default.removeObserver)
        hydrateTask?.cancel()
    }

    // MARK: - API

    func load(_ newRequest: Request) {
        guard newRequest != request else { return }
        request = newRequest
        limit = Self.pageSize
        windowIndex = 0
        hasMore = false
        start()
    }

    func loadMore() {
        guard request != nil, hasMore, !isLoading else { return }
        limit += Self.pageSize
        start()
    }

    /// Re-run after a rename / trash / ⌘R. Current rows stay on screen
    /// until the new ones arrive.
    func refresh() {
        guard request != nil else { return }
        start()
    }

    func stop() {
        tearDownQuery()
        hydrateTask?.cancel()
        generation = UUID()
        request = nil
        items = []
        isLoading = false
        hasMore = false
    }

    // MARK: - Query

    private func tearDownQuery() {
        query?.stop()
        query = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func start() {
        guard let request else { return }
        tearDownQuery()
        hydrateTask?.cancel()
        generation = UUID()
        let token = generation

        // A kind filter of "Folder" can't match anything in a files view.
        if request.kind == .folder {
            items = []; isLoading = false; hasMore = false
            return
        }

        isLoading = true
        notice = nil

        let query = NSMetadataQuery()
        query.searchScopes = Self.searchRoots()
        query.predicate = predicate(for: request)
        query.sortDescriptors = [NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)]
        // A busy Mac changes files constantly; don't re-render each time.
        query.notificationBatchingInterval = 3
        self.query = query

        for name in [NSNotification.Name.NSMetadataQueryDidFinishGathering,
                     NSNotification.Name.NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: query, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.collect(token: token) }
            })
        }

        if !query.start() {
            isLoading = false
            notice = "Spotlight is unavailable, so files can't be listed."
        }
    }

    /// Runs when gathering finishes and again on each live update.
    private func collect(token: UUID) {
        guard token == generation, let query, let request else { return }
        query.disableUpdates()

        // Results arrive newest first, so stop as soon as the page is full.
        var urls: [URL] = []
        var kindCache: [String: Bool] = [:]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var index = 0
        while index < query.resultCount, urls.count <= limit {
            if let item = query.result(at: index) as? NSMetadataItem,
               let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
               Self.isUserFile(path: path, home: home),
               Self.matches(kind: request.kind, path: path, cache: &kindCache) {
                urls.append(URL(fileURLWithPath: path))
            }
            index += 1
        }
        query.enableUpdates()

        let pageFull = urls.count > limit
        if !pageFull, request.date == .all, windowIndex < Self.ladder.count - 1 {
            // Not enough in this window — look further back. Show what we
            // have meanwhile, unless that would shrink the current list.
            if urls.count > items.count { publish(urls, more: false, stillLoading: true, token: token) }
            windowIndex += 1
            startWider()
            return
        }
        publish(Array(urls.prefix(limit)), more: pageFull, stillLoading: false, token: token)
    }

    /// `start()` mints a new generation, which would orphan the partial
    /// publish above — so let that hydrate finish before replacing it.
    private func startWider() {
        let pending = hydrateTask
        hydrateTask = nil
        let token = generation
        tearDownQuery()
        Task { [weak self] in
            await pending?.value
            guard let self, self.generation == token else { return }
            self.start()
        }
    }

    private func publish(_ urls: [URL], more: Bool, stillLoading: Bool, token: UUID) {
        guard let request else { return }
        hydrateTask?.cancel()
        hydrateTask = Task { [weak self] in
            let rows = await Task.detached(priority: .userInitiated) {
                Self.hydrate(urls, request: request, pageIsPartial: more)
            }.value
            guard !Task.isCancelled, let self, self.generation == token else { return }
            // Live updates often change nothing visible; skip the re-render.
            if rows != self.items { self.items = rows }
            if self.hasMore != more { self.hasMore = more }
            if !stillLoading { self.isLoading = false }
        }
    }

    /// Turn paths into rows off the main actor. Deleted or unreadable
    /// files simply drop out.
    private nonisolated static func hydrate(_ urls: [URL], request: Request, pageIsPartial: Bool) -> [FileItem] {
        var rows = urls.compactMap { FileItem.from(url: $0) }
            .filter { !($0.isDirectory && !$0.isPackage) }

        // Search scopes are recursive, so the home folder itself can't be
        // one without pulling ~/Library back in. List its loose files here.
        let oldest = rows.compactMap(\.dateModified).min()
        let loose = (try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.homeDirectoryForCurrentUser,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for url in loose {
            guard request.name.isEmpty || url.lastPathComponent.localizedCaseInsensitiveContains(request.name),
                  let row = FileItem.from(url: url),
                  !row.isDirectory, !row.isSymlink, !row.isHidden else { continue }
            // Keep paging honest: nothing older than the page's last row.
            if pageIsPartial, let oldest, (row.dateModified ?? .distantPast) < oldest { continue }
            rows.append(row)
        }
        return rows.sorted { ($0.dateModified ?? .distantPast) > ($1.dateModified ?? .distantPast) }
    }

    // MARK: - Scope and filtering

    /// The user's top-level folders plus cloud drives. ~/Library is left
    /// out at the index level: it was ~90% of recent changes in testing,
    /// nearly all of it app caches and databases.
    private static func searchRoots() -> [Any] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var roots = ((try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: [.isDirectoryKey],
                                                  options: [.skipsHiddenFiles])) ?? [])
            .filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                    && $0.lastPathComponent != "Library"
            }
        for cloud in ["Library/Mobile Documents/com~apple~CloudDocs", "Library/CloudStorage"] {
            let url = home.appendingPathComponent(cloud, isDirectory: true)
            if fm.fileExists(atPath: url.path) { roots.append(url) }
        }
        return roots
    }

    private nonisolated static let dependencyFolders: Set<String> = [
        "node_modules", "__pycache__", "DerivedData", "Pods", "venv", "target", "build"
    ]
    private nonisolated static let opaqueFolderExtensions: Set<String> = [
        "app", "framework", "bundle", "photoslibrary", "musiclibrary", "tvlibrary",
        "xcodeproj", "xcworkspace"
    ]

    /// Reject build output, dependency trees, hidden folders and the
    /// insides of packages — none of them are files the user made or kept.
    nonisolated static func isUserFile(path: String, home: String) -> Bool {
        let relative = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : path
        let parts = relative.split(separator: "/")
        guard let name = parts.last, !name.hasPrefix(".") else { return false }
        return parts.dropLast().allSatisfy { part in
            !part.hasPrefix(".")
                && !dependencyFolders.contains(String(part))
                && !opaqueFolderExtensions.contains((String(part) as NSString).pathExtension.lowercased())
        }
    }

    /// Exact kind check, using the same bucketing as the filter chips.
    private static func matches(kind: TabViewModel.KindFilter, path: String, cache: inout [String: Bool]) -> Bool {
        guard kind != .all else { return true }
        let ext = (path as NSString).pathExtension.lowercased()
        if let hit = cache[ext] { return hit }
        let result = GroupKey.typeBucket(identifier: FileKindCache.info(for: ext).identifier) == kind.rawValue
        cache[ext] = result
        return result
    }

    private func predicate(for request: Request) -> NSPredicate {
        var parts = [NSPredicate(format: "%K != %@", NSMetadataItemContentTypeKey, "public.folder")]

        if !request.name.isEmpty {
            let byName = NSPredicate(format: "%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, request.name)
            parts.append(request.contents
                ? Self.compound(.or, [
                    byName, NSPredicate(format: "%K CONTAINS[cd] %@", "kMDItemTextContent", request.name)])
                : byName)
        }

        // A coarse superset per kind; `matches(kind:)` makes it exact.
        let trees: [String]
        switch request.kind {
        case .all, .folder: trees = []
        case .image: trees = ["public.image"]
        case .video: trees = ["public.movie", "public.video"]
        case .audio: trees = ["public.audio"]
        case .document: trees = ["public.text", "com.adobe.pdf", "public.spreadsheet",
                                 "public.presentation", "public.content"]
        case .archive: trees = ["public.archive"]
        case .code: trees = ["public.source-code"]
        }
        if !trees.isEmpty {
            parts.append(Self.compound(.or, trees.map {
                NSPredicate(format: "%K == %@", NSMetadataItemContentTypeTreeKey, $0)
            }))
        }

        func size(_ op: String, _ bytes: Int64) -> NSPredicate {
            NSPredicate(format: "%K \(op) %lld", NSMetadataItemFSSizeKey, bytes)
        }
        switch request.size {
        case .all: break
        case .tiny: parts.append(size("<", 102_400))
        case .small: parts.append(size("<", 1_048_576))
        case .medium: parts.append(size("<", 16_777_216))
        case .large: parts.append(size("<", 134_217_728))
        case .huge: parts.append(size(">=", 134_217_728))
        }

        func changed(_ op: String, _ date: Date) -> NSPredicate {
            NSPredicate(format: "%K \(op) %@", NSMetadataItemFSContentChangeDateKey, date as NSDate)
        }
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        func daysAgo(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: now) ?? now }
        switch request.date {
        case .all:
            if let days = Self.ladder[windowIndex] { parts.append(changed(">=", daysAgo(days))) }
        case .today:
            parts.append(changed(">=", today))
        case .yesterday:
            parts.append(changed(">=", calendar.date(byAdding: .day, value: -1, to: today) ?? today))
            parts.append(changed("<", today))
        case .lastWeek:
            parts.append(changed(">=", daysAgo(7)))
        case .lastMonth:
            parts.append(changed(">=", daysAgo(30)))
        case .thisYear:
            parts.append(changed(">=", calendar.dateInterval(of: .year, for: now)?.start ?? today))
        }
        return Self.compound(.and, parts)
    }

    /// NSMetadataQuery raises (and kills the app) on an AND/OR with a
    /// single member, so a lone predicate must be passed through bare.
    private static func compound(_ type: NSCompoundPredicate.LogicalType, _ parts: [NSPredicate]) -> NSPredicate {
        parts.count == 1 ? parts[0] : NSCompoundPredicate(type: type, subpredicates: parts)
    }
}
