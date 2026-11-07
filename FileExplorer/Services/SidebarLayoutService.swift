import Foundation
import Combine

enum SidebarSectionID: String, CaseIterable, Identifiable {
    case favorites, quickAccess, iCloud, locations, recent, tags, trash
    var id: String { rawValue }
    var title: String {
        switch self {
        case .favorites: return "Favorites"
        case .quickAccess: return "Quick Access"
        case .iCloud: return "iCloud"
        case .locations: return "Locations"
        case .recent: return "Recent"
        case .tags: return "Tags"
        case .trash: return "Trash"
        }
    }
}

/// One shared order for all panes/windows. Missing or temporarily hidden
/// sections retain their position; new sections append to old preferences.
@MainActor
final class SidebarLayoutService: ObservableObject {
    static let shared = SidebarLayoutService()
    static let preferenceKey = "fe.sidebarSectionOrder"
    @Published private(set) var order: [SidebarSectionID]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        order = Self.normalized(defaults.stringArray(forKey: Self.preferenceKey) ?? [])
    }

    static func normalized(_ saved: [String]) -> [SidebarSectionID] {
        var seen: Set<SidebarSectionID> = []
        let known = saved.compactMap(SidebarSectionID.init(rawValue:))
        return (known + SidebarSectionID.allCases).filter { seen.insert($0).inserted }
    }

    func move(_ source: SidebarSectionID, relativeTo target: SidebarSectionID, after: Bool) {
        guard source != target, order.contains(source), order.contains(target) else { return }
        var next = order.filter { $0 != source }
        guard let targetIndex = next.firstIndex(of: target) else { return }
        next.insert(source, at: targetIndex + (after ? 1 : 0))
        guard next != order else { return }
        order = next
        save()
    }

    func reset() { order = SidebarSectionID.allCases; save() }
    private func save() { defaults.set(order.map(\.rawValue), forKey: Self.preferenceKey) }
}
