import Foundation

enum PageMotion {
    static func target(start: Int, distance: Double, velocity: Double, width: Double, count: Int, cancelled: Bool = false) -> Int {
        guard !cancelled, count > 1 else { return max(0, min(start, count - 1)) }
        let threshold = min(120, max(45, width * 0.15))
        let flick = abs(velocity) > 450 && abs(distance) > 12 && distance * velocity > 0
        let step = abs(distance) >= threshold || flick ? (distance < 0 ? 1 : -1) : 0
        return max(0, min(count - 1, start + step))
    }

    static func offset(start: Double, distance: Double, width: Double, count: Int) -> Double {
        // Clamp at the ends; do not expose empty space outside the page strip.
        max(0, min(Double(max(0, count - 1)) * width, start - distance))
    }
}

enum DragLayout {
    static func preview(items: [String], source: String, around target: String, after: Bool) -> [String] {
        guard source != target, items.contains(source), items.contains(target) else { return items }
        var result = items
        result.removeAll { $0 == source }
        guard let targetIndex = result.firstIndex(of: target) else { return items }
        result.insert(source, at: min(result.count, targetIndex + (after ? 1 : 0)))
        return result
    }
}

enum DragPaging {
    /// Returns the page-turn direction for a pointer in window coordinates.
    /// Folder grids are narrower than the window, so paging must follow the
    /// visible grid edges rather than the physical screen edges.
    static func direction(x: Double, visibleMinX: Double, visibleMaxX: Double, edgeWidth: Double) -> Int {
        guard visibleMaxX > visibleMinX else { return 0 }
        let width = min(max(1, edgeWidth), (visibleMaxX - visibleMinX) / 2)
        if x <= visibleMinX + width { return -1 }
        if x >= visibleMaxX - width { return 1 }
        return 0
    }
}

/// Converts the persisted root order into concrete grid slots. Page break
/// markers do not occupy a cell; they move the next visible item to the first
/// cell of the following page. Keeping this independent of AppKit makes page
/// creation deterministic and testable.
enum PagedLayout {
    static func slots(order: [String], visible: [String], capacity: Int) -> [String: Int] {
        let capacity = max(1, capacity)
        let visibleOrder = visible
        let visible = Set(visibleOrder)
        var result: [String: Int] = [:]
        var slot = 0
        for id in order {
            if LayoutState.isPageBreak(id) {
                if slot % capacity != 0 { slot += capacity - slot % capacity }
            } else if visible.contains(id), result[id] == nil {
                result[id] = slot
                slot += 1
            }
        }
        // Reconciled layouts normally contain every visible item. Appending any
        // temporary/missing ids keeps preview and migration code fail-safe.
        for id in visibleOrder where result[id] == nil {
            result[id] = slot
            slot += 1
        }
        return result
    }

    static func pageCount(order: [String], visible: [String], capacity: Int) -> Int {
        let slots = slots(order: order, visible: visible, capacity: capacity)
        guard let last = slots.values.max() else { return 1 }
        return max(1, last / max(1, capacity) + 1)
    }
}

struct AppRecord: Equatable {
    let id: String
    let name: String
    let path: String
    let bundleID: String
}

struct AppFolder: Codable, Equatable {
    var name: String
    var apps: [String]
}

struct Preferences: Codable, Equatable {
    var columns = 7
    var rows = 5
    /// A folder's own grid. Kept separate from the page grid: a folder card is
    /// a fraction of the screen, so the shape that suits the desktop rarely
    /// suits the card.
    var folderColumns = 5
    var folderRows = 3
    var iconSize = 84
    var showNames = true
    /// Off by default: reading another app's badge needs accessibility
    /// permission, which is not something to take without being asked.
    var showBadges = false
    var windowed = false
    var vertical = false
    var wallpaper = true
    var blur = 24.0
    var rememberPage = true
    var shortcut = 0
    var useF4 = false
    var hotCorner = 0
    var sources: [String] = []

    init() {}

    /// Decoded key by key rather than by synthesis. The synthesised initialiser
    /// requires every key to be present, so adding a preference would make every
    /// layout saved by an earlier version fail to load -- and a layout that
    /// fails to load is set aside as unreadable, which loses the user's arrangement.
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? box.decodeIfPresent(T.self, forKey: key)) .flatMap { $0 } ?? fallback
        }
        columns = value(.columns, columns)
        rows = value(.rows, rows)
        folderColumns = value(.folderColumns, folderColumns)
        folderRows = value(.folderRows, folderRows)
        iconSize = value(.iconSize, iconSize)
        showNames = value(.showNames, showNames)
        showBadges = value(.showBadges, showBadges)
        windowed = value(.windowed, windowed)
        vertical = value(.vertical, vertical)
        wallpaper = value(.wallpaper, wallpaper)
        blur = value(.blur, blur)
        rememberPage = value(.rememberPage, rememberPage)
        shortcut = value(.shortcut, shortcut)
        useF4 = value(.useF4, useF4)
        hotCorner = value(.hotCorner, hotCorner)
        sources = value(.sources, sources)
    }

    mutating func validate() {
        columns = min(10, max(4, columns))
        rows = min(7, max(3, rows))
        folderColumns = min(8, max(3, folderColumns))
        folderRows = min(6, max(2, folderRows))
        iconSize = min(160, max(48, iconSize))
        blur = min(60, max(0, blur.isFinite ? blur : 24))
        shortcut = min(3, max(0, shortcut))
        hotCorner = min(4, max(0, hotCorner))
        sources = Array(Set(sources.filter { $0.hasPrefix("/") })).sorted()
    }
}

struct LayoutState: Codable, Equatable {
    static let pageBreakPrefix = "page-break:"

    static func isPageBreak(_ id: String) -> Bool { id.hasPrefix(pageBreakPrefix) }

    var version = 1
    var order: [String] = []
    var folders: [String: AppFolder] = [:]
    var hidden: Set<String> = []
    var aliases: [String: String] = [:]
    var preferences = Preferences()
    var lastPage = 0

    init() {}

    /// Key by key, for the same reason as `Preferences`: a file that predates a
    /// field must still load. `version` is the one exception -- it is required,
    /// because a file without it is not a layout this build should guess at.
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try box.decode(Int.self, forKey: .version)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? box.decodeIfPresent(T.self, forKey: key)).flatMap { $0 } ?? fallback
        }
        order = value(.order, order)
        folders = value(.folders, folders)
        hidden = value(.hidden, hidden)
        aliases = value(.aliases, aliases)
        preferences = value(.preferences, preferences)
        lastPage = value(.lastPage, lastPage)
    }

    /// The folder directly containing `id`, or nil when it sits at the root.
    func parent(of id: String) -> String? {
        folders.first { $0.value.apps.contains(id) }?.key
    }

    /// `id` plus every folder reachable beneath it. Used to refuse a drop that
    /// would put a folder inside itself.
    func subtree(of id: String) -> Set<String> {
        var seen: Set<String> = []
        var stack = [id]
        while let current = stack.popLast() {
            guard seen.insert(current).inserted, let folder = folders[current] else { continue }
            stack.append(contentsOf: folder.apps)
        }
        return seen
    }

    mutating func normalize() {
        preferences.validate()
        lastPage = max(0, lastPage)
        var assigned = Set<String>()
        order = order.filter { assigned.insert($0).inserted }
        folders = folders.filter { $0.key.hasPrefix("folder:") }
        // Folders may contain folders, so membership is a tree rooted in `order`.
        // Walk it breadth-first keeping the first place each id appears: that
        // drops duplicates, refuses anything that would close a cycle, and
        // leaves every surviving folder with exactly one parent.
        var members = Set<String>()
        var reachable = Set<String>()
        var queue = order.filter { folders[$0] != nil }
        while !queue.isEmpty {
            let key = queue.removeFirst()
            guard folders[key] != nil, reachable.insert(key).inserted else { continue }
            folders[key]!.apps = folders[key]!.apps.filter { member in
                guard member != key, !reachable.contains(member) else { return false }
                return members.insert(member).inserted
            }
            queue.append(contentsOf: folders[key]!.apps.filter { folders[$0] != nil })
        }
        // Anything left unreachable is corrupt; reconcile() returns its apps.
        folders = folders.filter { reachable.contains($0.key) }
        order.removeAll { members.contains($0) }
        collapseFolders()
        cleanupPageBreaks()
    }

    mutating func reconcile(appIDs: [String]) {
        normalize()
        let known = Set(order).union(folders.values.flatMap(\.apps))
        order.append(contentsOf: appIDs.filter { !known.contains($0) })
    }

    mutating func collapseFolders() {
        // A folder holding fewer than two items is pointless: splice its contents
        // into whatever contains it. Repeat until nothing changes, because
        // collapsing a nested folder can leave its parent with a single item too.
        while let key = folders.first(where: { $0.value.apps.count < 2 })?.key {
            guard let folder = folders.removeValue(forKey: key) else { break }
            if let index = order.firstIndex(of: key) {
                order.remove(at: index)
                order.insert(contentsOf: folder.apps, at: index)
            } else if let owner = parent(of: key), let index = folders[owner]?.apps.firstIndex(of: key) {
                folders[owner]!.apps.remove(at: index)
                folders[owner]!.apps.insert(contentsOf: folder.apps, at: index)
            } else {
                order.append(contentsOf: folder.apps)
            }
        }
        cleanupPageBreaks()
    }

    /// Removes page separators which no longer separate any apps. Empty pages
    /// collapse automatically when their last app is moved elsewhere.
    mutating func cleanupPageBreaks() {
        var cleaned: [String] = []
        var pendingBreak: String?
        for id in order {
            if Self.isPageBreak(id) {
                if !cleaned.isEmpty { pendingBreak = pendingBreak ?? id }
                continue
            }
            if let pendingBreak {
                cleaned.append(pendingBreak)
            }
            pendingBreak = nil
            cleaned.append(id)
        }
        order = cleaned
    }

    mutating func detach(_ id: String) {
        order.removeAll { $0 == id }
        for key in Array(folders.keys) { folders[key]!.apps.removeAll { $0 == id } }
    }

    @discardableResult mutating func group(_ source: String, onto target: String) -> String? {
        // A folder may be dropped into another folder, but never into itself or
        // into one of its own descendants -- that would detach the whole subtree.
        guard source != target, !subtree(of: source).contains(target) else { return nil }
        if folders[target] != nil {
            guard !folders[target]!.apps.contains(source) else { return target }
            detach(source)
            folders[target]!.apps.append(source)
            collapseFolders()
            return target
        }
        detach(source)
        let id = "folder:" + UUID().uuidString
        if let index = order.firstIndex(of: target) {
            order[index] = id
        } else if let owner = parent(of: target), let index = folders[owner]?.apps.firstIndex(of: target) {
            folders[owner]!.apps[index] = id
        } else { return nil }
        folders[id] = AppFolder(name: "資料夾", apps: [target, source])
        collapseFolders()
        return id
    }

    mutating func move(_ source: String, before target: String?) {
        guard source != target else { return }
        // Landing next to something inside a folder means joining that folder,
        // at any depth. Moving a folder into its own subtree is refused.
        guard let target, !subtree(of: source).contains(target) else {
            guard target == nil else { return }
            detach(source)
            order.append(source)
            collapseFolders()
            return
        }
        if let key = parent(of: target) {
            detach(source)
            let index = folders[key]?.apps.firstIndex(of: target) ?? 0
            folders[key]?.apps.insert(source, at: index)
        } else {
            detach(source)
            let index = order.firstIndex(of: target) ?? order.count
            order.insert(source, at: index)
        }
        collapseFolders()
        cleanupPageBreaks()
    }

    /// Places an item on a newly-created final page and persists that page
    /// boundary without changing the JSON schema used by earlier releases.
    mutating func moveToNewPage(_ source: String) {
        detach(source)
        cleanupPageBreaks()
        if !order.isEmpty { order.append(Self.pageBreakPrefix + UUID().uuidString) }
        order.append(source)
        cleanupPageBreaks()
        collapseFolders()
    }

    /// Moves `id` up one level: out of its folder and into that folder's parent,
    /// or to the root when it is already one level deep.
    mutating func promote(_ id: String) {
        guard let owner = parent(of: id) else { return }
        let grandparent = parent(of: owner)
        detach(id)
        if let grandparent, let index = folders[grandparent]?.apps.firstIndex(of: owner) {
            folders[grandparent]?.apps.insert(id, at: index + 1)
        } else if let index = order.firstIndex(of: owner) {
            order.insert(id, at: index + 1)
        } else {
            order.append(id)
        }
        collapseFolders()
    }

    mutating func dissolve(_ id: String) {
        guard let folder = folders[id] else { return }
        if let index = order.firstIndex(of: id) {
            order.remove(at: index)
            order.insert(contentsOf: folder.apps, at: index)
        } else if let owner = parent(of: id), let index = folders[owner]?.apps.firstIndex(of: id) {
            folders[owner]!.apps.remove(at: index)
            folders[owner]!.apps.insert(contentsOf: folder.apps, at: index)
        } else { return }
        folders.removeValue(forKey: id)
    }

    mutating func removeApp(_ id: String) {
        detach(id)
        hidden.remove(id)
        aliases.removeValue(forKey: id)
        collapseFolders()
        cleanupPageBreaks()
    }

    static func decode(_ data: Data) throws -> LayoutState {
        var state = try JSONDecoder().decode(LayoutState.self, from: data)
        guard state.version == 1 else { throw LayoutError.unsupportedVersion }
        state.normalize()
        return state
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

enum LayoutError: LocalizedError {
    case unsupportedVersion
    var errorDescription: String? { "這個版面檔案的版本尚未支援。" }
}

enum AppSearch {
    static func folded(_ string: String) -> String {
        string.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .current)
    }

    static func terms(for app: AppRecord, alias: String?) -> [String] {
        let names = [alias, app.name, app.bundleID].compactMap { $0 }
        return names.flatMap { name -> [String] in
            let camel = name.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            let latin = (camel.applyingTransform(.toLatin, reverse: false) ?? camel)
            let words = folded(latin).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            return [folded(name), words.joined(), words.compactMap(\.first).map(String.init).joined()]
        }
    }

    static func score(query: String, terms: [String]) -> Int? {
        let query = folded(query).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return 0 }
        return terms.compactMap { term -> Int? in
            if term == query { return 0 }
            if term.hasPrefix(query) { return 10 + term.count - query.count }
            if term.contains(query) { return 100 + term.count - query.count }
            return nil
        }.min()
    }
}
