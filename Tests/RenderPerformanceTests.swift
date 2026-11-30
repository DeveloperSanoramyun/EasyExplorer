import SwiftUI
import AppKit
import Foundation

@main struct RenderPerformanceTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("FileExplorerRender-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for index in 0..<1000 {
            fm.createFile(atPath: root.appendingPathComponent("file-\(index).txt").path, contents: Data())
        }
        let tab = TabViewModel(startAt: root)
        for _ in 0..<200 {
            if !tab.isLoading { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard tab.visibleItems.count == 1000 else { throw SafeFiles.error("Render fixture failed to load") }
        func render(_ label: String, _ view: AnyView) throws {
            let start = Date()
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 1000, height: 650)
            host.layoutSubtreeIfNeeded()
            _ = host.fittingSize
            let elapsed = Date().timeIntervalSince(start)
            print("OFFSCREEN RENDER", label, "1000 entries seconds:", elapsed)
            guard elapsed < 3 else { throw SafeFiles.error("Render stalled: " + label) }
        }
        try render("address + details", AnyView(VStack { AddressBar(tab: tab); DetailsTableView(tab: tab) }))
        try render("compact", AnyView(CompactListView(tab: tab)))
        try render("icons", AnyView(IconsGridView(tab: tab, sizeMode: .icons)))
        tab.groupBy = .type
        try render("grouped", AnyView(GroupedListView(tab: tab)))
        print("4 offscreen rendering checks passed; this does not verify on-screen clicks.")
    }
}
