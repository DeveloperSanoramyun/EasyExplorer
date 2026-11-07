import Foundation

@main struct SidebarLayoutTests {
    @MainActor static func main() throws {
        let suite = "FileExplorer.SidebarLayoutTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var count = 0
        func expect(_ condition: Bool, _ label: String) throws {
            guard condition else { throw NSError(domain: "SidebarLayoutTests", code: 1, userInfo: [NSLocalizedDescriptionKey: label]) }
            count += 1; print("PASS: " + label)
        }
        let store = SidebarLayoutService(defaults: defaults)
        try expect(store.order == SidebarSectionID.allCases, "fresh preferences preserve existing default order")
        store.move(.recent, relativeTo: .favorites, after: false)
        try expect(store.order.first == .recent, "Recent can be dragged above Favorites")
        try expect(store.order.filter { $0 != .recent } == SidebarSectionID.allCases.filter { $0 != .recent }, "unmoved sections retain their relative order")
        let reloaded = SidebarLayoutService(defaults: defaults)
        try expect(reloaded.order.first == .recent, "section order survives reopening")
        store.move(.recent, relativeTo: .trash, after: true)
        try expect(store.order.last == .recent, "downward drop can place a section at the end")
        store.move(.recent, relativeTo: .locations, after: false)
        try expect(store.order.firstIndex(of: .recent)! + 1 == store.order.firstIndex(of: .locations), "drop above inserts immediately before target")
        store.move(.recent, relativeTo: .locations, after: true)
        try expect(store.order.firstIndex(of: .locations)! + 1 == store.order.firstIndex(of: .recent), "drop below inserts immediately after target")
        let beforeSelfDrop = store.order
        store.move(.recent, relativeTo: .recent, after: true)
        try expect(store.order == beforeSelfDrop, "dropping onto the same section is harmless")
        let normalized = SidebarLayoutService.normalized(["recent", "future-unknown", "recent", "favorites"])
        try expect(normalized.prefix(2) == [.recent, .favorites], "unknown and duplicate saved IDs do not disturb known order")
        try expect(Set(normalized) == Set(SidebarSectionID.allCases) && normalized.count == SidebarSectionID.allCases.count, "missing sections are restored exactly once")
        defaults.set(["recent", "iCloud", "favorites"], forKey: SidebarLayoutService.preferenceKey)
        let hidden = SidebarLayoutService(defaults: defaults)
        let visible = hidden.order.filter { $0 != .iCloud }
        hidden.move(.recent, relativeTo: visible.last!, after: true)
        try expect(hidden.order.contains(.iCloud), "moving visible sections preserves hidden iCloud position entry")
        hidden.reset()
        try expect(hidden.order == SidebarSectionID.allCases, "restore defaults returns all sections to default positions")
        try expect(SidebarLayoutService(defaults: defaults).order == SidebarSectionID.allCases, "restored default order is persisted")
        defaults.set("invalid data", forKey: SidebarLayoutService.preferenceKey)
        try expect(SidebarLayoutService(defaults: defaults).order == SidebarSectionID.allCases, "invalid preference storage recovers to defaults")
        print("\(count) sidebar layout assertions passed.")
    }
}
