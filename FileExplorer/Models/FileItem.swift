//
//  FileItem.swift
//  FileExplorer
//
//  Lazily-built metadata for a single directory entry. The `URL` is the
//  source of truth — every other field is derived (and refreshed only
//  when the directory listing is rebuilt).
//

import Foundation
import Darwin
import AppKit
import UniformTypeIdentifiers

struct FileItem: Identifiable, Hashable {
    let id: URL              // unique within a directory listing
    let url: URL
    let name: String
    let isDirectory: Bool
    let isPackage: Bool      // .app, .rtfd, etc. treated as files in Finder
    let isHidden: Bool
    let isSymlink: Bool
    let size: Int64?         // nil for directories (lazy compute on demand)
    let dateModified: Date?
    let dateCreated: Date?
    /// "Last opened" / "Date Accessed" — populated by the kernel on
    /// file open. Surfaced as an optional column.
    let dateAccessed: Date?
    let typeIdentifier: String?   // e.g. "public.png"
    private let kindDescription: String
    /// Finder tag names captured at listing time so the file list
    /// doesn't go back to disk on every row redraw.
    let tagNames: [String]

    /// User-facing display name without leading dot when not showing hidden.
    var displayName: String { name }

    /// Filename to render in the UI. When `showingExtensions` is false
    /// we strip the file extension (matching Finder's / Explorer's
    /// "hide known extensions" mode) but leave folders and dot-prefixed
    /// names like `.DS_Store` unchanged — for those the "extension"
    /// IS the name.
    func displayName(showingExtensions: Bool) -> String {
        if showingExtensions { return name }
        if isDirectory && !isPackage { return name }
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty ? name : stem
    }

    /// "Type" column text — e.g. "Folder", "PNG image", "Plain text".
    var typeLabel: String { kindDescription }

    /// File-system icon resolved via NSWorkspace. NSWorkspace caches
    /// these internally, so the call is cheap even when invoked from
    /// view-rebuild paths.
    var systemIcon: NSImage {
        let identifier = isDirectory && !isPackage ? UTType.folder.identifier : (typeIdentifier ?? UTType.data.identifier)
        if let hit = Self.iconCache.object(forKey: identifier as NSString) { return hit }
        let image = NSWorkspace.shared.icon(for: UTType(identifier) ?? .data)
        Self.iconCache.setObject(image, forKey: identifier as NSString)
        return image
    }

    private static let iconCache = NSCache<NSString, NSImage>()

    /// Build a FileItem on demand from a bare URL — used for Spotlight
    /// search results which arrive as paths only. Returns `nil` if the
    /// URL doesn't exist on disk.
    /// Only filesystem metadata is needed to show a row. Do not ask Launch
    /// Services for per-file type metadata or discard a file because tags fail.
    static func from(url: URL) -> FileItem? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let kind: FileAttributeType = (info.st_mode & S_IFMT) == S_IFDIR ? .typeDirectory
            : ((info.st_mode & S_IFMT) == S_IFLNK ? .typeSymbolicLink : .typeRegular)
        let attributes: [FileAttributeKey: Any] = [
            .type: kind, .size: NSNumber(value: info.st_size),
            .modificationDate: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9),
            .creationDate: Date(timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9)
        ]
        return from(url: url, attributes: attributes,
                    accessed: Date(timeIntervalSince1970: Double(info.st_atimespec.tv_sec)),
                    hidden: (info.st_flags & UInt32(UF_HIDDEN)) != 0)
    }

    static func from(url: URL, attributes: [FileAttributeKey: Any], accessed: Date? = nil, hidden: Bool = false) -> FileItem {
        let kind = attributes[.type] as? FileAttributeType
        let directory = kind == .typeDirectory
        let ext = url.pathExtension.lowercased()
        let info = FileKindCache.info(for: ext)
        let package = directory && (["app", "bundle", "framework", "plugin", "kext", "rtfd", "playground", "xcassets", "xcodeproj", "xcworkspace"].contains(ext)
            || info.isPackage)
        return FileItem(id: url, url: url, name: url.lastPathComponent,
                        isDirectory: directory, isPackage: package,
                        isHidden: hidden || url.lastPathComponent.hasPrefix("."),
                        isSymlink: kind == .typeSymbolicLink,
                        size: directory ? nil : (attributes[.size] as? NSNumber)?.int64Value,
                        dateModified: attributes[.modificationDate] as? Date,
                        dateCreated: attributes[.creationDate] as? Date,
                        dateAccessed: accessed, typeIdentifier: info.identifier,
                        kindDescription: directory && !package ? "Folder" : info.label,
                        tagNames: fileTags(url))
    }

    /// Finder tags are a small binary plist xattr. Reading it directly avoids
    /// Launch Services round trips for every file in a large directory.
    private static func fileTags(_ url: URL) -> [String] {
        let key = "com.apple.metadata:_kMDItemUserTags"
        let count = getxattr(url.path, key, nil, 0, 0, XATTR_NOFOLLOW)
        guard count > 0, count <= 65_536 else { return [] }
        var buffer = [UInt8](repeating: 0, count: count)
        guard getxattr(url.path, key, &buffer, count, 0, XATTR_NOFOLLOW) == count,
              let tags = (try? PropertyListSerialization.propertyList(from: Data(buffer), options: [], format: nil)) as? [String] else { return [] }
        return tags.map { tag in
            guard let separator = tag.lastIndex(of: "\n"), Int(tag[tag.index(after: separator)...]) != nil else { return tag }
            return String(tag[..<separator])
        }
    }

}

// MARK: - Sort keys

extension FileItem {
    /// Sort options exposed in the View menu and per-view context menus.
    /// Ordered to match Finder's own "Sort By" submenu so muscle memory
    /// from macOS users transfers. New cases auto-populate every menu —
    /// they all iterate `SortKey.allCases`.
    enum SortKey: String, CaseIterable, Identifiable {
        case name             = "Name"
        case typeLabel        = "Kind"
        case dateLastOpened   = "Date Last Opened"
        case dateModified     = "Date Modified"
        case dateCreated      = "Date Created"
        case size             = "Size"
        case tags             = "Tags"
        var id: String { rawValue }
    }
}

// Resolved off the UI thread while building the directory snapshot, once per
// extension. Sorting/drawing Kind never queries Launch Services again.
private enum FileKindCache {
    struct Info { let identifier: String?; let label: String; let isPackage: Bool }
    private static let lock = NSLock()
    private static var values: [String: Info] = [:]
    static func info(for ext: String) -> Info {
        lock.lock(); let cached = values[ext]; lock.unlock()
        if let cached { return cached }
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        let result = Info(identifier: type?.identifier,
                          label: type?.localizedDescription ?? (ext.isEmpty ? "File" : ext.uppercased() + " file"),
                          isPackage: type?.conforms(to: .package) == true || type?.conforms(to: .applicationBundle) == true)
        lock.lock(); values[ext] = result; lock.unlock()
        return result
    }
}
