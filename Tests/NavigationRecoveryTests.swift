import Foundation
import AppKit
import SwiftUI

final class ListingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var blocked: Set<String> = ["slow"]
    private var counts: [String: Int] = [:]
    private var active: [String: Int] = [:]
    private var peaks: [String: Int] = [:]
    func block(_ name: String) { lock.lock(); blocked.insert(name); lock.unlock() }
    func release(_ name: String) { lock.lock(); blocked.remove(name); lock.unlock() }
    func count(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[name, default: 0] }
    func peak(_ name: String) -> Int { lock.lock(); defer { lock.unlock() }; return peaks[name, default: 0] }
    func load(_ url: URL, _ hidden: Bool, _ control: OperationControl) throws -> [FileItem] {
        let name = url.lastPathComponent
        lock.lock(); counts[name, default: 0] += 1; active[name, default: 0] += 1
        peaks[name] = max(peaks[name, default: 0], active[name, default: 0]); lock.unlock()
        defer { lock.lock(); active[name, default: 0] -= 1; lock.unlock() }
        while true {
            try control.check()
            lock.lock(); let hold = blocked.contains(name); lock.unlock()
            if !hold { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return try FileSystemService.listDirectory(at: url, includeHidden: hidden, control: control)
    }
}

@main struct NavigationRecoveryTests {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let fm = FileManager.default
        let temporary = fm.temporaryDirectory.appendingPathComponent("NavigationRecovery-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        guard let path = realpath(temporary.path, nil) else { fatalError("fixture path") }
        let root = URL(fileURLWithPath: String(cString: path), isDirectory: true); free(path)
        defer { try? fm.removeItem(at: root) }
        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true); return url
        }
        let slow = try folder("slow"), fast = try folder("fast"), empty = try folder("empty")
        let file = fast.appendingPathComponent("document.txt")
        try Data("hello".utf8).write(to: file)
        let child = fast.appendingPathComponent("child", isDirectory: true)
        try fm.createDirectory(at: child, withIntermediateDirectories: false)
        var count = 0
        func expect(_ value: Bool, _ label: String) throws {
            guard value else { throw SafeFiles.error("FAILED: " + label) }
            count += 1; print("PASS: " + label)
        }
        func wait(_ predicate: @MainActor () -> Bool) async throws {
            for _ in 0..<200 {
                if predicate() { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw SafeFiles.error("Timed out waiting for a navigation result")
        }
        let probe = ListingProbe()
        var opened: [URL] = []
        let tab = TabViewModel(startAt: slow, directoryLoader: { try probe.load($0, $1, $2) }, fileOpener: { url, complete in opened.append(url); complete(nil) })
        try expect(tab.isLoading && tab.items.isEmpty, "new folder is loading, not reported as empty")
        for _ in 0..<50 { tab.reload() }
        try await wait { probe.count("slow") == 1 }
        try expect(probe.peak("slow") == 1, "repeated refresh requests do not spawn duplicate reads")
        let start = Date()
        tab.navigate(to: fast)
        try await wait { !tab.isLoading && tab.items.contains { $0.url == file } }
        try expect(Date().timeIntervalSince(start) < 2, "blocked previous folder does not delay navigation to another folder")
        try expect(tab.currentURL == fast && tab.visibleItems.count == 2, "only current folder results are displayed")
        probe.release("slow")
        try await Task.sleep(nanoseconds: 100_000_000)
        try expect(tab.currentURL == fast && tab.items.contains { $0.url == file }, "late previous result cannot replace current folder")
        probe.block("fast")
        tab.reload()
        try expect(tab.isLoading && tab.visibleItems.contains { $0.url == file }, "refresh keeps existing file rows usable")
        for _ in 0..<50 { tab.reload() }
        try await wait { probe.count("fast") >= 2 }
        try expect(probe.peak("fast") == 1, "refreshes of the same folder remain single flight")
        probe.release("fast")
        try await wait { !tab.isLoading }
        tab.selectOnly(file); tab.openSelected()
        try await wait { opened == [file] }
        try expect(opened == [file], "opening a selected file reaches the application launcher")
        tab.openEntry(child)
        try await wait { tab.currentURL.resolvingSymlinksInPath().path == child.resolvingSymlinksInPath().path && !tab.isLoading }
        try expect(opened == [file], "opening a folder navigates without launching an external app")
        tab.navigate(to: empty)
        try expect(tab.isLoading, "empty folder still has an explicit loading phase")
        try await wait { !tab.isLoading }
        try expect(tab.errorMessage == nil && tab.visibleItems.isEmpty, "empty state is valid only after completed successful read")
        tab.navigate(to: root.appendingPathComponent("missing"))
        try await wait { !tab.isLoading }
        try expect(tab.errorMessage != nil, "missing folder produces an error rather than a false empty state")
        let failure = TabViewModel(startAt: fast, fileOpener: { _, completion in completion(SafeFiles.error("test launch failure")) })
        try await wait { !failure.isLoading }
        failure.selectOnly(file); failure.openSelected()
        try await wait { failure.opErrorMessage?.contains("test launch failure") == true }
        try expect(failure.opErrorMessage != nil, "launch failure is visible instead of silently ignored")
        try expect(!FileWatcherService.affectsListing(eventPath: "/Users/test/Documents/deep/file", watchedPath: "/Users/test"), "deep descendant change does not reload unchanged parent listing")
        try expect(FileWatcherService.affectsListing(eventPath: "/Users/test/file", watchedPath: "/Users/test"), "direct child changes still refresh listing")
        try expect(FileWatcherService.affectsListing(eventPath: "/Users/test", watchedPath: "/Users/test"), "root changes still refresh listing")
        let large = try folder("large")
        for i in 0..<1500 { fm.createFile(atPath: large.appendingPathComponent("file-\(i).txt").path, contents: Data()) }
        try fm.createDirectory(at: large.appendingPathComponent("App.app"), withIntermediateDirectories: false)
        let begin = Date()
        let listing = try FileSystemService.listDirectory(at: large)
        let elapsed = Date().timeIntervalSince(begin)
        print("1501-entry listing seconds:", elapsed)
        try expect(listing.count == 1501 && elapsed < 3, "large local listing remains complete and fast without Launch Services metadata")
        let package = listing.first { $0.name == "App.app" }
        try expect(package?.isDirectory == true && package?.isPackage == true, "application bundles retain package classification")
        try expect(listing.first { $0.name == "file-0.txt" }?.dateAccessed != nil, "last-accessed date remains available")
        let homeTrash = TrashHelper.trashURL.appendingPathComponent("folder/file")
        try expect(TrashHelper.isInTrash(homeTrash), "home trash paths are recognized without disk discovery")
        try expect(!TrashHelper.isInTrash(URL(fileURLWithPath: TrashHelper.trashURL.path + "-other/file")), "trash matching respects path-component boundaries")
        TrashHelper.updateMountedVolumes([URL(fileURLWithPath: "/Volumes/RenderTest")])
        let externalTrash = URL(fileURLWithPath: "/Volumes/RenderTest/.Trashes/" + String(getuid()) + "/file")
        try expect(TrashHelper.isInTrash(externalTrash), "external trash uses cached mounted roots")
        let classificationStart = Date()
        for i in 0..<10000 {
            let path = URL(fileURLWithPath: "/Volumes/offline-server/folder/file-\(i)")
            if TrashHelper.isInTrash(path) { throw SafeFiles.error("ordinary file classified as trash") }
        }
        let classificationTime = Date().timeIntervalSince(classificationStart)
        print("10000 render-time trash checks seconds:", classificationTime)
        try expect(classificationTime < 1, "row trash checks never probe offline disks or resolve file paths")

        // Optional real-folder benchmark prints only counts/timing, no names or contents.
        for path in CommandLine.arguments.dropFirst() {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let begin = Date()
            let result = await Task.detached { Result { try FileSystemService.listDirectory(at: url) } }.value
            switch result {
            case .success(let rows): print("REAL DIRECTORY", path, "entries:", rows.count, "seconds:", Date().timeIntervalSince(begin))
            case .failure(let error): print("REAL DIRECTORY", path, "error:", error.localizedDescription)
            }
        }
        print("\(count) navigation recovery assertions passed.")
    }
}
