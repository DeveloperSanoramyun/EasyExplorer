import Foundation
import AppKit

@main struct SearchSelectionTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let fm = FileManager.default
        var root = fm.temporaryDirectory.appendingPathComponent("SearchSelection-" + UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard let resolved = realpath(root.path, nil) else { throw SafeFiles.error("Cannot resolve fixture path") }
        root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        defer { try? fm.removeItem(at: root) }
        let current = root.appendingPathComponent("current")
        let child = current.appendingPathComponent("child")
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let query = "match" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let direct = current.appendingPathComponent(query + "-direct.txt")
        let nested = child.appendingPathComponent(query + "-nested.txt")
        let external = outside.appendingPathComponent(query + "-external.txt")
        for url in [direct, nested, external] { try Data("test".utf8).write(to: url) }
        var assertions = 0
        func expect(_ condition: Bool, _ label: String) throws {
            guard condition else { throw SafeFiles.error("FAILED: " + label) }
            assertions += 1; print("PASS: " + label)
        }
        func wait(_ condition: @MainActor () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw SafeFiles.error("Timed out waiting for search/listing")
        }
        print("fixture:", current.path)
        let tab = TabViewModel(startAt: current)
        do { try await wait { tab.items.contains { $0.url == direct } } }
        catch { print("initial listing:", tab.items.map { $0.url.path }, "error:", tab.errorMessage ?? "none", "expected:", direct.absoluteString); throw error }
        tab.searchQuery = query
        do { try await wait { tab.visibleItems.contains { $0.url == nested } } }
        catch { print("search:", tab.visibleItems.map { $0.url.path }, "service:", tab.spotlightService?.results.map(\.path) ?? [], "notice:", tab.spotlightService?.notice ?? "none"); throw error }
        tab.selectOnly(nested)
        try expect(tab.selectedURLs == [nested], "recursive search result resolves as selected file")
        tab.beginRenameSelected()
        try expect(tab.renamingItemID == nested, "rename receives the selected search result")
        let marker = current.appendingPathComponent("refresh-marker.txt")
        try Data().write(to: marker); tab.reload()
        try await wait { tab.items.contains { $0.url == marker } }
        try expect(tab.selectedIDs == [nested], "folder refresh preserves nested search selection")
        try expect(tab.selectionAnchor == nested, "refresh preserves range-selection anchor")
        try expect(tab.renamingItemID == nested, "refresh preserves active search-result rename")
        tab.cancelRename()
        tab.selectedIDs = [direct, nested]
        try expect(Set(tab.selectedURLs) == [direct, nested], "mixed direct/nested multi-selection resolves all files")
        tab.selectAllVisible()
        try expect(Set(tab.selectedURLs) == Set(tab.visibleItems.map(\.url)), "select-all operates on visible search rows")
        let prepared = SpotlightSearchService()
        prepared.search(query, scope: root)
        try await wait { prepared.results.contains(external) }
        tab.searchScope = .thisMac
        tab.spotlightService = prepared
        try await wait { tab.visibleItems.contains { $0.url == external } }
        tab.selectOnly(external)
        try expect(tab.selectedURLs == [external], "global result outside current folder resolves as selected file")
        let marker2 = current.appendingPathComponent("refresh-marker-2.txt")
        try Data().write(to: marker2); tab.reload()
        try await wait { tab.items.contains { $0.url == marker2 } }
        try expect(tab.selectedIDs == [external], "refresh preserves global search selection")
        try fm.removeItem(at: external)
        let marker3 = current.appendingPathComponent("refresh-marker-3.txt")
        try Data().write(to: marker3); tab.reload()
        try await wait { tab.items.contains { $0.url == marker3 } }
        try expect(tab.selectedIDs.isEmpty && tab.selectionAnchor == nil, "deleted search result is pruned with its anchor")
        tab.resetSearch()
        tab.selectOnly(direct)
        try expect(tab.selectedURLs == [direct], "normal folder selection still works")
        // Selection rules shared by every view.
        let folder = root.appendingPathComponent("rules")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = ["a.txt", "b.txt", "c.txt", "d.png", "e.png"].map { folder.appendingPathComponent($0) }
        for url in names { try Data("x".utf8).write(to: url) }
        let rules = TabViewModel(startAt: folder)
        rules.sortKey = .name; rules.sortAscending = true
        try await wait { rules.items.count == 5 }
        rules.groupBy = .none
        let order = rules.displayItems.map(\.url)
        func down(_ extend: Bool) {
            let i = order.firstIndex(of: rules.keyboardPivot(forward: true)!)!
            rules.keyboardSelect(order[min(order.count - 1, i + 1)], extend: extend)
        }
        rules.selectOnly(order[0]); down(true); down(true); down(true)
        try expect(rules.selectedURLs == Array(order[0...3]), "shift-arrow keeps extending")
        rules.selectOnly(order[0]); rules.selectedIDs = [order[3]]
        try expect(rules.keyboardPivot(forward: true) == order[3], "arrows continue from a lasso/table selection")
        rules.selectedIDs = []
        try expect(rules.keyboardPivot(forward: true) == nil, "cleared selection has no stale pivot")
        rules.groupBy = .type
        let groups = rules.groupedItems
        try expect(groups.count == 2, "fixture has two groups")
        try expect(rules.displayItems.map(\.url) == groups.flatMap(\.items).map(\.url), "selection order follows grouped order")
        rules.selectAllVisible()
        rules.toggleBucket(groups[0].bucket)
        try expect(Set(rules.selectedURLs) == Set(groups[1].items.map(\.url)), "collapsing drops hidden items from the selection")
        rules.selectAllVisible()
        try expect(Set(rules.selectedURLs) == Set(groups[1].items.map(\.url)), "select-all skips collapsed groups")
        rules.groupBy = .none
        rules.selectedIDs = [order[1], order[2]]
        rules.beginRename(order[2])
        try expect(rules.renamingItemID == order[2] && rules.selectedIDs == [order[2]], "rename targets the clicked item")
        rules.commitRename(order[2], to: order[2].lastPathComponent)
        try expect(!rules.canUndo, "unchanged name records no undo step")
        rules.createNewFolder()
        let made = rules.renamingItemID
        try await wait { rules.items.contains { $0.name == "New Folder" } }
        try expect(made != nil && rules.renamingItemID == made && rules.selectedURLs == [made!], "new folder stays selected and in rename after listing")
        rules.commitRename(made!, to: "Renamed Folder")
        try await wait { rules.items.contains { $0.name == "Renamed Folder" } }
        try expect(rules.selectedURLs.map(\.lastPathComponent) == ["Renamed Folder"], "renamed folder stays selected")
        prepared.stop(); tab.spotlightService?.stop()
        print("\(assertions) search selection assertions passed.")
    }
}
