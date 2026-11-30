//
//  SidebarView.swift
//  FileExplorer
//
//  Left navigation pane. Section names follow Finder's convention so
//  the structure feels native to macOS users:
//   • Favorites — user-curated folders (drag-drop here to add)
//   • Quick Access — Desktop / Documents / Downloads / etc.
//   • iCloud — iCloud Drive when enabled
//   • Locations — Macintosh HD + mounted volumes, expandable tree
//   • Recent — most-recently visited folders
//   • Tags — Finder's standard colour tags
//   • Trash
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SidebarView: View {
    @ObservedObject var tab: TabViewModel
    @ObservedObject private var bookmarks = BookmarkService.shared
    @StateObject private var rootStore = SidebarRootStore()
    @ObservedObject private var layout = SidebarLayoutService.shared

    private var visibleSectionIDs: [SidebarSectionID] {
        layout.order.filter {
            switch $0 {
            case .recent: return !bookmarks.recents.isEmpty
            case .iCloud: return rootStore.iCloudDriveURL != nil
            default: return true
            }
        }
    }

    var body: some View {
        // Native List section headers can consume drag gestures before
        // SwiftUI's onDrag sees them. Keep headings as ordinary views.
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Fixed above the sections: it isn't a folder, and stays
                // out of the user's saved section order.
                allFilesRow
                ForEach(visibleSectionIDs) { section in
                    VStack(alignment: .leading, spacing: 6) {
                        sectionHeader(section)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        sectionView(section)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("sidebar-section-scroll")
    }

    private var allFilesRow: some View {
        Button { tab.showAllFiles() } label: {
            Label {
                Text("All Files")
                    .feFont(size: 13)
                    .foregroundStyle(tab.isShowingAllFiles ? Color.accentColor : .primary)
            } icon: {
                Image(systemName: "square.stack.3d.up")
                    .foregroundStyle(Color.accentColor)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background {
                if tab.isShowingAllFiles {
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.12))
                }
            }
        }
        .buttonStyle(.plain)
        .help("Every file in your folders, newest first")
    }

    @ViewBuilder
    private func sectionView(_ section: SidebarSectionID) -> some View {
        switch section {
        case .favorites: pinnedSection
        case .quickAccess: quickAccessSection
        case .iCloud: iCloudSection
        case .locations: thisMacSection
        case .recent: recentSection
        case .tags: tagsSection
        case .trash: trashSection
        }
    }

    private func sectionHeader(_ section: SidebarSectionID) -> some View {
        SidebarSectionHeader(section: section, visibleOrder: visibleSectionIDs, layout: layout)
    }

    // MARK: iCloud Drive

    /// `~/Library/Mobile Documents/com~apple~CloudDocs` is the on-disk
    /// home of iCloud Drive. Shows only when the user has iCloud Drive
    /// enabled (the folder won't exist otherwise).
    @ViewBuilder
    private var iCloudSection: some View {
        if let iCloudURL = rootStore.iCloudDriveURL {
            VStack(alignment: .leading, spacing: 4) {
                SidebarItem(
                    url: iCloudURL,
                    displayName: "iCloud Drive",
                    symbol: "icloud",
                    symbolColor: .accentColor,
                    tab: tab
                )
            }
        }
    }

    // MARK: Favorites (drop-target)

    @ViewBuilder
    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if bookmarks.pinned.isEmpty {
                Text("Drag a folder here to add it")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(bookmarks.pinned, id: \.self) { url in
                    SidebarItem(
                        url: url,
                        displayName: url.lastPathComponent,
                        symbol: "folder.fill",
                        symbolColor: .accentColor,
                        tab: tab
                    )
                    // Per-pinned-item drop target — accepts a drag from
                    // another pinned row to reorder. Drags of files that
                    // aren't yet pinned fall through to the section's
                    // outer .dropDestination, which pins them.
                    .dropDestination(for: URL.self) { droppedURLs, _ in
                        guard let source = droppedURLs.first,
                              bookmarks.isPinned(source),
                              let from = bookmarks.pinned.firstIndex(of: source),
                              let to = bookmarks.pinned.firstIndex(of: url),
                              from != to
                        else { return false }
                        bookmarks.reorder(from: from, to: to)
                        return true
                    }
                    // Outer .contextMenu replaces SidebarItem's inner
                    // one, so re-add Copy Path here.
                    .contextMenu {
                        Button("Copy Path") {
                            ClipboardService.copyPathsToPasteboard([url])
                        }
                        Button("Open in Terminal") {
                            TerminalLauncher.open(url)
                        }
                        Divider()
                        Button("Remove from Favorites") { bookmarks.unpin(url) }
                    }
                }
            }
        }
        // Accept any folder URL dragged here → pin it.
        .dropDestination(for: URL.self) { droppedURLs, _ in
            var pinned = false
            for url in droppedURLs where FileSystemService.isReadableDirectory(url) {
                bookmarks.pin(url)
                pinned = true
            }
            return pinned
        }
    }

    // MARK: Quick Access

    @ViewBuilder
    private var quickAccessSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(QuickAccess.all, id: \.self) { item in
                SidebarItem(
                    url: item.url,
                    displayName: item.displayName,
                    symbol: item.symbol,
                    symbolColor: .accentColor,
                    tab: tab
                )
            }
        }
    }

    // MARK: Locations

    @ViewBuilder
    private var thisMacSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rootStore.macRoots) { node in
                SidebarFolderRow(node: node, tab: tab, depth: 0)
            }
        }
    }

    // MARK: Tags

    /// Finder's 7 standard colour tags. Clicking one switches the
    /// active tab into a system-wide Spotlight search for that tag —
    /// closest practical mapping since we don't maintain our own
    /// per-tag index.
    @ViewBuilder
    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(TagService.standardTags, id: \.name) { tag in
                Button {
                    tab.searchByTag(tag.name)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color(nsColor: tag.color))
                            .frame(width: 9, height: 9)
                        Text(tag.name)
                            .feFont(size: 13)
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Recent

    @ViewBuilder
    private var recentSection: some View {
        if !bookmarks.recents.isEmpty {
            // Sidebar only renders the top 12 to keep the column from
            // becoming a wall — the underlying store retains 50, the
            // rest are reachable when needed.
            VStack(alignment: .leading, spacing: 4) {
                ForEach(bookmarks.recents.prefix(12), id: \.self) { url in
                    SidebarItem(
                        url: url,
                        displayName: url.lastPathComponent,
                        symbol: "clock",
                        symbolColor: .secondary,
                        tab: tab
                    )
                }
                Button("Clear Recent") { bookmarks.clearRecents() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .font(.caption)
            }
        }
    }

    // MARK: Trash

    @ViewBuilder
    private var trashSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rootStore.externalTrash, id: \.self) { url in
                SidebarItem(url: url, displayName: "Trash — " + url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent,
                            symbol: "trash", symbolColor: .secondary, tab: tab)
            }
            SidebarItem(
                url: rootStore.trashURL,
                displayName: "Trash",
                symbol: "trash",
                symbolColor: .secondary,
                tab: tab
            )
            .contextMenu {
                Button("Copy Path") {
                    ClipboardService.copyPathsToPasteboard([rootStore.trashURL])
                }
                Button("Open in Terminal") {
                    TerminalLauncher.open(rootStore.trashURL)
                }
                Divider()
                Button("Empty Trash…", role: .destructive) {
                    TrashService.emptyTrash()
                    tab.reload()
                }
            }
        }
    }
}

// MARK: - Reusable single-row item

private struct SidebarItem: View {
    let url: URL
    let displayName: String
    let symbol: String
    let symbolColor: Color
    @ObservedObject var tab: TabViewModel

    var body: some View {
        Button { tab.navigate(to: url) } label: {
            Label {
                Text(displayName)
                    .feFont(size: 13)
                    .foregroundStyle(tab.currentURL == url && !tab.isShowingAllFiles ? Color.accentColor : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(symbolColor)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background {
                if tab.currentURL == url && !tab.isShowingAllFiles { RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.12)) }
            }
        }
        .buttonStyle(.plain)
        // Drop target: dragging files onto a sidebar location moves/copies.
        .dropDestination(for: URL.self) { droppedURLs, _ in
            let sources = droppedURLs.filter { $0.deletingLastPathComponent() != url }
            guard !sources.isEmpty,
                  FileSystemService.isReadableDirectory(url) else { return false }
            let mods = NSEvent.modifierFlags
            let mode: TabViewModel.DropMode = mods.contains(.option) ? .copy
                : mods.contains(.command) ? .move : .auto
            tab.transferDropped(sources, to: url, mode: mode)
            return true
        }
        // Baseline context menu — callers (Pinned / Trash sections)
        // can layer additional items via their own .contextMenu, which
        // SwiftUI merges.
        .contextMenu {
            Button("Copy Path") {
                ClipboardService.copyPathsToPasteboard([url])
            }
            Button("Open in Terminal") { TerminalLauncher.open(url) }
        }
    }
}

// MARK: - Lazy recursive tree row (folder hierarchy under "This Mac")

private struct SidebarFolderRow: View {
    @ObservedObject var node: FolderNode
    @ObservedObject var tab: TabViewModel
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    node.toggleExpanded()
                } label: {
                    Group {
                        if node.isLoading {
                            // Small inline spinner so the user knows the
                            // chevron click registered even when the
                            // directory takes a moment to enumerate.
                            ProgressView()
                                .progressViewStyle(.circular)
                                .controlSize(.mini)
                                .scaleEffect(0.55)
                        } else {
                            Image(systemName: node.isExpanded ? "chevron.down" : "chevron.right")
                                .feFont(size: 9, weight: .bold)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(width: 12)
                }
                .buttonStyle(.plain)

                Button {
                    tab.navigate(to: node.url)
                } label: {
                    Label(node.displayName, systemImage: node.symbol)
                        .feFont(size: 13)
                        .foregroundStyle(tab.currentURL == node.url && !tab.isShowingAllFiles ? Color.accentColor : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .dropDestination(for: URL.self) { droppedURLs, _ in
                    let sources = droppedURLs.filter { $0.deletingLastPathComponent() != node.url }
                    guard !sources.isEmpty else { return false }
                    let mods = NSEvent.modifierFlags
                    let mode: TabViewModel.DropMode = mods.contains(.option) ? .copy
                        : mods.contains(.command) ? .move : .auto
                    tab.transferDropped(sources, to: node.url, mode: mode)
                    return true
                }
                .contextMenu {
                    Button("Copy Path") {
                        ClipboardService.copyPathsToPasteboard([node.url])
                    }
                    Button("Open in Terminal") {
                        TerminalLauncher.open(node.url)
                    }
                    Divider()
                    // Reflect the current pinned state so the menu is
                    // actionable in both directions — Finder shows
                    // either "Add to Sidebar" or "Remove from Sidebar"
                    // depending on the folder's status.
                    if BookmarkService.shared.isPinned(node.url) {
                        Button("Remove from Favorites") {
                            BookmarkService.shared.unpin(node.url)
                        }
                    } else {
                        Button("Pin to Sidebar") {
                            BookmarkService.shared.pin(node.url)
                        }
                    }
                    if isEjectableVolume {
                        Divider()
                        Button("Eject \u{201C}\(node.displayName)\u{201D}") { eject() }
                    }
                }

                if isEjectableVolume {
                    Spacer(minLength: 4)
                    Button(action: eject) {
                        Image(systemName: "eject")
                            .feFont(size: 11)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Eject \u{201C}\(node.displayName)\u{201D}")
                }
            }
            .padding(.leading, CGFloat(depth) * 12)
            .padding(.horizontal, 4)
            .padding(.vertical, 5)

            if node.isExpanded, let kids = node.children {
                ForEach(kids) { child in
                    SidebarFolderRow(node: child, tab: tab, depth: depth + 1)
                }
            }
        }
    }

    /// Only a ROOT external-drive row gets an eject control — Macintosh
    /// HD can't be ejected, and a `depth > 0` row is a subfolder, not a
    /// volume, even if it happens to share the disk icon's symbol.
    private var isEjectableVolume: Bool {
        depth == 0 && node.symbol == "externaldrive"
    }

    /// Unmount + eject. If this tab is currently browsing the volume
    /// (or a folder inside it), navigate Home FIRST — Finder does the
    /// same when you eject a disk a window is pointed at, and without
    /// this the tab would be left showing a "Cannot read folder" error
    /// for a location that no longer exists.
    private func eject() {
        if tab.currentURL.path == node.url.path
            || tab.currentURL.path.hasPrefix(node.url.path + "/") {
            tab.navigate(to: FileManager.default.homeDirectoryForCurrentUser)
        }
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: node.url)
        } catch {
            // Most common real-world cause: a file on the volume is
            // still open in some app (including a stale FSEvents watch
            // in this app itself, though navigating away above already
            // tears that down).
            tab.reportOpError("Couldn\u{2019}t eject \u{201C}\(node.displayName)\u{201D}: \(error.localizedDescription)")
        }
    }
}

// MARK: - Root nodes store

@MainActor
private final class SidebarRootStore: ObservableObject {
    @Published private(set) var macRoots: [FolderNode] = [
        FolderNode(url: URL(fileURLWithPath: "/"), displayName: "Macintosh HD", symbol: "internaldrive")
    ]
    let trashURL: URL
    @Published var externalTrash: [URL] = []
    @Published private(set) var iCloudDriveURL: URL?
    private var rebuildTask: Task<Void, Never>?
    private var rebuildPending = false

    private var mountObservers: [NSObjectProtocol] = []
    private var activationObserver: NSObjectProtocol?

    init() {
        let fm = FileManager.default
        self.trashURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")

        rebuildRoots()

        // NSWorkspace fires mount/unmount events on its own notification
        // centre (NOT NotificationCenter.default). Without this the
        // sidebar froze on the volume list captured at app launch.
        let center = NSWorkspace.shared.notificationCenter
        let didMount = center.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildRoots() }
        }
        let didUnmount = center.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildRoots() }
        }
        // `didUnmountNotification` is reliable for a PROPER eject (this
        // app's own eject button, Finder, `diskutil eject`) but not
        // guaranteed for a surprise removal — physically yanking a USB
        // drive without ejecting it first. Re-verifying whenever the
        // app regains focus self-heals a missed/delayed notification
        // within one focus switch instead of leaving a dead volume
        // listed until something else happens to trigger a rebuild.
        let didActivate = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildRoots() }
        }
        self.mountObservers = [didMount, didUnmount]
        self.activationObserver = didActivate
    }

    deinit {
        rebuildTask?.cancel()
        let center = NSWorkspace.shared.notificationCenter
        mountObservers.forEach { center.removeObserver($0) }
        if let didActivate = activationObserver {
            NotificationCenter.default.removeObserver(didActivate)
        }
    }

    private struct Snapshot: Sendable {
        var volumes: [URL]
        var externalTrash: [URL]
        var iCloud: URL?
    }

    private func rebuildRoots() {
        guard rebuildTask == nil else { rebuildPending = true; return }
        rebuildTask = Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) { Self.readRoots() }.value
            guard !Task.isCancelled, let self else { return }
            let existing = Dictionary(uniqueKeysWithValues: self.macRoots.map { ($0.url, $0) })
            let rootURL = URL(fileURLWithPath: "/")
            var nodes = [existing[rootURL] ?? FolderNode(url: rootURL, displayName: "Macintosh HD", symbol: "internaldrive")]
            nodes += snapshot.volumes.map { existing[$0] ?? FolderNode(url: $0, symbol: "externaldrive") }
            // Reuse nodes so a focus change never collapses expanded trees.
            if self.macRoots.map(\.url) != nodes.map(\.url) { self.macRoots = nodes }
            if self.externalTrash != snapshot.externalTrash { self.externalTrash = snapshot.externalTrash }
            if self.iCloudDriveURL != snapshot.iCloud { self.iCloudDriveURL = snapshot.iCloud }
            self.rebuildTask = nil
            if self.rebuildPending { self.rebuildPending = false; self.rebuildRoots() }
        }
    }

    private nonisolated static func readRoots() -> Snapshot {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.volumeIsRootFileSystemKey, .volumeIsBrowsableKey]
        let mounted = fm.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        TrashHelper.updateMountedVolumes(mounted)
        let volumes = mounted.filter { volume in
            let path = volume.path
            guard path != "/", !path.hasPrefix("/System/Volumes/"),
                  !path.hasPrefix("/Library/Developer/CoreSimulator/") else { return false }
            let values = try? volume.resourceValues(forKeys: keys)
            return values?.volumeIsRootFileSystem != true && values?.volumeIsBrowsable == true
        }
        let trash = volumes.map { $0.appendingPathComponent(".Trashes/" + String(getuid())) }
            .filter { FileSystemService.isReadableDirectory($0) }
        let cloud = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        var directory: ObjCBool = false
        let hasCloud = fm.fileExists(atPath: cloud.path, isDirectory: &directory) && directory.boolValue
        return Snapshot(volumes: volumes, externalTrash: trash, iCloud: hasCloud ? cloud : nil)
    }

}

// MARK: - Quick Access defaults

private struct QuickAccess: Hashable {
    let displayName: String
    let symbol: String
    let url: URL

    static var all: [QuickAccess] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            .init(displayName: home.lastPathComponent, symbol: "house", url: home),
            .init(displayName: "Desktop",   symbol: "menubar.dock.rectangle",
                  url: home.appendingPathComponent("Desktop")),
            .init(displayName: "Documents", symbol: "doc",
                  url: home.appendingPathComponent("Documents")),
            .init(displayName: "Downloads", symbol: "arrow.down.circle",
                  url: home.appendingPathComponent("Downloads")),
            .init(displayName: "Pictures",  symbol: "photo",
                  url: home.appendingPathComponent("Pictures")),
            .init(displayName: "Music",     symbol: "music.note",
                  url: home.appendingPathComponent("Music")),
            .init(displayName: "Movies",    symbol: "film",
                  url: home.appendingPathComponent("Movies")),
        ]
    }
}


/// Only section headers carry this private drag type, keeping layout changes
/// separate from file drops, pinned-folder ordering and file transfers.
private struct SidebarSectionHeader: View {
    static let dragType = UTType(exportedAs: "com.myungsan.fileexplorer.sidebar-section", conformingTo: .data)
    let section: SidebarSectionID
    let visibleOrder: [SidebarSectionID]
    @ObservedObject var layout: SidebarLayoutService
    @State private var dropAfter: Bool?
    @State private var hovering = false

    private var index: Int { visibleOrder.firstIndex(of: section) ?? 0 }
    var body: some View {
        HStack(spacing: 6) {
            Text(section.title)
            Spacer(minLength: 4)
            HStack(spacing: 5) {
                Button(action: moveUp) { Image(systemName: "chevron.up") }
                    .disabled(index == 0).help("분류를 위로 이동")
                    .accessibilityLabel("\(section.title) 위로 이동")
                Button(action: moveDown) { Image(systemName: "chevron.down") }
                    .disabled(index >= visibleOrder.count - 1).help("분류를 아래로 이동")
                    .accessibilityLabel("\(section.title) 아래로 이동")
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .semibold))
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .overlay(alignment: .top) {
            if dropAfter == false { Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false) }
        }
        .overlay(alignment: .bottom) {
            if dropAfter == true { Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false) }
        }
        .onDrag {
            let provider = NSItemProvider()
            let payload = Data(section.rawValue.utf8)
            provider.registerDataRepresentation(forTypeIdentifier: Self.dragType.identifier, visibility: .ownProcess) { completion in
                completion(payload, nil)
                return nil
            }
            return provider
        } preview: {
            Label(section.title, systemImage: "line.3.horizontal").padding(8)
        }
        .onDrop(of: [Self.dragType], delegate: SidebarSectionDropDelegate(
            target: section, layout: layout, dropAfter: $dropAfter))
        .contextMenu {
            Button("위로 이동") { moveUp() }.disabled(index == 0)
            Button("아래로 이동") { moveDown() }.disabled(index >= visibleOrder.count - 1)
            Button("맨 위로 이동") {
                if let first = visibleOrder.first { layout.move(section, relativeTo: first, after: false) }
            }.disabled(index == 0)
            Divider()
            Button("기본 순서로 복원") { layout.reset() }
        }
        .help("분류 제목을 끌어 순서 변경 · 우클릭으로 위/아래 이동")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(section.title)
        .accessibilityHint("분류 순서 변경 가능")
        .accessibilityAction(named: Text("위로 이동")) { moveUp() }
        .accessibilityAction(named: Text("아래로 이동")) { moveDown() }
    }
    private func moveUp() {
        guard index > 0 else { return }
        layout.move(section, relativeTo: visibleOrder[index - 1], after: false)
    }
    private func moveDown() {
        guard index + 1 < visibleOrder.count else { return }
        layout.move(section, relativeTo: visibleOrder[index + 1], after: true)
    }
}

private struct SidebarSectionDropDelegate: DropDelegate {
    let target: SidebarSectionID
    let layout: SidebarLayoutService
    @Binding var dropAfter: Bool?

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [SidebarSectionHeader.dragType])
    }
    func dropEntered(info: DropInfo) { dropAfter = info.location.y >= 12 }
    func dropExited(info: DropInfo) { dropAfter = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        dropAfter = info.location.y >= 12
        return DropProposal(operation: .move)
    }
    func performDrop(info: DropInfo) -> Bool {
        let after = info.location.y >= 12
        dropAfter = nil
        guard let provider = info.itemProviders(for: [SidebarSectionHeader.dragType]).first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: SidebarSectionHeader.dragType.identifier) { data, _ in
            guard let data, let raw = String(data: data, encoding: .utf8),
                  let source = SidebarSectionID(rawValue: raw) else { return }
            Task { @MainActor in layout.move(source, relativeTo: target, after: after) }
        }
        return true
    }
}
