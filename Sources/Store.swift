import AppKit

@MainActor
final class LauncherStore {
    nonisolated static var defaultSources: [String] {
        ["/Applications", NSHomeDirectory() + "/Applications", "/System/Applications",
         "/System/Library/CoreServices/Applications", "/System/Cryptexes/App/System/Applications"]
    }
    var state = LayoutState()
    private(set) var apps: [String: AppRecord] = [:]
    private(set) var isScanning = false
    private(set) var lastScan = Date.distantPast
    private var icons: [String: NSImage] = [:]
    private var pendingIcons = Set<String>()
    private let iconQueue = DispatchQueue(label: "local.launchbit.icons", qos: .utility)
    private let placeholderIcon = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)!
    var onIconChange: ((String) -> Void)?
    private var searchTerms: [String: [String]] = [:]
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?
    /// Carries the ids whose badge changed, so only those tiles repaint.
    var onBadgeChange: ((Set<String>) -> Void)?
    private var badgeText: [String: String] = [:]
    private var badgeRefreshing = false
    var loadWarning: String?
    private var persistenceEnabled = true
    let dataURL: URL

    init(dataURL: URL? = nil) {
        var migrationWarning: String?
        if let dataURL {
            self.dataURL = dataURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let destination = support.appendingPathComponent("LaunchbitLauncher/layout.json")
            let legacy = support.appendingPathComponent("OrbitLauncher/layout.json")
            if !FileManager.default.fileExists(atPath: destination.path),
               FileManager.default.fileExists(atPath: legacy.path) {
                do {
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: legacy, to: destination)
                } catch {
                    migrationWarning = "無法遷移既有 Orbit 版面；Launchbit 將使用新的版面。\n\(error.localizedDescription)"
                }
            }
            self.dataURL = destination
        }
        loadWarning = migrationWarning
        if FileManager.default.fileExists(atPath: self.dataURL.path) {
            do { state = try LayoutState.decode(Data(contentsOf: self.dataURL)) }
            catch {
                // Preserve an unreadable file before allowing the new layout to be saved.
                let backup = self.dataURL.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
                do {
                    try FileManager.default.copyItem(at: self.dataURL, to: backup)
                    loadWarning = "舊版面無法讀取，已保留於 \(backup.path)。\n\(error.localizedDescription)"
                } catch {
                    persistenceEnabled = false
                    loadWarning = "版面無法讀取或備份；為保留原檔，本次變更不會自動儲存。\n\(error.localizedDescription)"
                }
            }
        }
    }

    func save() {
        guard persistenceEnabled else { return }
        do {
            try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try state.encoded().write(to: dataURL, options: .atomic)
        } catch { onError?("無法儲存版面：\(error.localizedDescription)") }
    }

    func change(_ action: (inout LayoutState) -> Void) {
        action(&state)
        searchTerms.removeAll()
        save()
        onChange?()
    }

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        lastScan = Date()
        let sources = Self.defaultSources + state.preferences.sources
        let ownPath = Bundle.main.bundleURL.path
        // Discovery opens every bundle it finds (~360 ms for 145 apps here). At
        // .utility it yields to whatever the launcher is drawing right now.
        DispatchQueue.global(qos: .utility).async {
            let records = Self.discover(sources: sources, excluding: ownPath)
            DispatchQueue.main.async {
                self.isScanning = false
                let discovered = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                guard discovered != self.apps else { return }
                self.icons = self.icons.filter { discovered[$0.key] == self.apps[$0.key] }
                self.apps = discovered
                self.searchTerms.removeAll()
                self.state.reconcile(appIDs: records.map(\.id))
                self.save()
                self.onChange?()
                self.prewarmIcons()
            }
        }
    }

    nonisolated static func discover(sources: [String], excluding: String = "") -> [AppRecord] {
        let fm = FileManager.default
        var seenPaths = Set<String>(), seenIDs = Set<String>()
        var records: [AppRecord] = []
        for source in sources {
            let root = URL(fileURLWithPath: source).resolvingSymlinksInPath()
            guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isAliasFileKey], options: [.skipsHiddenFiles]) else { continue }
            for case let originalURL as URL in iterator {
                if iterator.level > 4 { iterator.skipDescendants(); continue }
                var url = originalURL
                if (try? originalURL.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true {
                    url = (try? URL(resolvingAliasFileAt: originalURL, options: [.withoutUI, .withoutMounting])) ?? originalURL
                }
                if url.pathExtension.lowercased() == "app" {
                    iterator.skipDescendants()
                    url = url.resolvingSymlinksInPath()
                    guard url.path != excluding, seenPaths.insert(url.path).inserted,
                          let bundle = Bundle(url: url), bundle.executableURL != nil,
                          (bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool) != true else { continue }
                    let bundleID = bundle.bundleIdentifier ?? url.path
                    guard bundleID != "local.launchbit.launcher", bundleID != "local.orbit.launcher",
                          seenIDs.insert(bundleID).inserted else { continue }
                    let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                        ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                        ?? fm.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                    records.append(AppRecord(id: "app:" + bundleID, name: name, path: url.path, bundleID: bundleID))
                } else if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                    iterator.skipDescendants()
                }
            }
        }
        let favorites = ["com.apple.Safari", "com.apple.mail", "com.apple.MobileSMS", "com.apple.FaceTime", "com.apple.Maps", "com.apple.Photos", "com.apple.Music", "com.apple.AppStore", "com.apple.iCal", "com.apple.AddressBook", "com.apple.reminders", "com.apple.Notes", "com.apple.systempreferences"]
        return records.sorted {
            let a = favorites.firstIndex(of: $0.bundleID) ?? 999, b = favorites.firstIndex(of: $1.bundleID) ?? 999
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a < b
        }
    }

    /// The badge to draw on `id`, or nil. A folder reports the total of what is
    /// inside it, the way a stack of apps does on iOS; labels that are not a
    /// plain count (macOS also uses "99+" and bare dots) contribute nothing to
    /// that sum but still show on the app itself.
    func badge(_ id: String) -> String? {
        guard state.preferences.showBadges else { return nil }
        if let app = apps[id] { return badgeText[app.path] }
        guard state.folders[id] != nil else { return nil }
        let total = visibleApps(in: id).reduce(0) { sum, member in
            sum + (badge(member).flatMap { Int($0.filter(\.isNumber)) } ?? 0)
        }
        return total > 0 ? String(total) : nil
    }

    /// Reads the Dock off the main thread; the walk is a few dozen IPC round
    /// trips and has no business on the thread that is drawing the grid.
    func refreshBadges() {
        guard state.preferences.showBadges, BadgeReader.isTrusted, !badgeRefreshing else { return }
        badgeRefreshing = true
        DispatchQueue.global(qos: .utility).async {
            let found = BadgeReader.read()
            DispatchQueue.main.async {
                self.badgeRefreshing = false
                Probe.note("badges: Dock reported \(found.count) -> \(found.map { "\(($0.key as NSString).lastPathComponent)=\($0.value)" }.sorted().joined(separator: ", "))")
                self.applyBadges(found)
            }
        }
    }

    /// Swaps in a freshly read set and reports only what moved.
    func applyBadges(_ found: [String: String]) {
        guard found != badgeText else { return }
        let changed = Set(found.keys).symmetricDifference(badgeText.keys)
            .union(found.filter { badgeText[$0.key] != $0.value }.keys)
        badgeText = found
        let ids = Set(apps.values.filter { changed.contains($0.path) }.map(\.id))
        guard !ids.isEmpty else { return }
        onBadgeChange?(ids)
    }

    /// Switching the preference off has to clear what was already read, or the
    /// last counts stay painted on the grid.
    func forgetBadges() {
        guard !badgeText.isEmpty else { return }
        let ids = Set(self.apps.values.filter { badgeText[$0.path] != nil }.map(\.id))
        badgeText.removeAll()
        onBadgeChange?(ids)
    }

    func title(_ id: String) -> String {
        state.folders[id]?.name ?? state.aliases[id] ?? apps[id]?.name ?? "App"
    }

    func icon(_ id: String) -> NSImage {
        if let image = icons[id] { return image }
        guard let record = apps[id], pendingIcons.insert(id).inserted else { return placeholderIcon }
        // Bundle icon lookup must not block the opening animation or drawing.
        iconQueue.async {
            let image = NSWorkspace.shared.icon(forFile: record.path)
            image.size = NSSize(width: 128, height: 128)
            DispatchQueue.main.async {
                self.pendingIcons.remove(id)
                guard self.apps[id] == record else { return }
                self.icons[id] = image
                self.onIconChange?(id)
            }
        }
        return placeholderIcon
    }

    /// Pulls every discovered icon into the cache while the launcher is still
    /// idle in the Dock. Without this the first open pays for ~145 icon lookups
    /// while it is trying to animate, which is the bulk of the cold-open stall.
    func prewarmIcons() {
        for id in apps.keys { _ = icon(id) }
    }

    /// Members of `folder` worth showing: installed, unhidden apps plus any
    /// nested folder that is not itself empty.
    ///
    /// `depth` is a backstop. LayoutState refuses every edit that would put a
    /// folder inside itself, and normalize() breaks any cycle it finds on load,
    /// so it should never bite -- but this walks user-editable data on the main
    /// thread, where a cycle would be an unrecoverable stack overflow rather
    /// than a glitch.
    func visibleApps(in folder: String, depth: Int = 0) -> [String] {
        guard depth < 16 else { return [] }
        return (state.folders[folder]?.apps ?? []).filter { id in
            if state.folders[id] != nil { return !visibleApps(in: id, depth: depth + 1).isEmpty }
            return apps[id] != nil && !state.hidden.contains(id)
        }
    }

    func items(query: String, folder: String? = nil) -> [String] {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return apps.values.compactMap { app -> (String, Int)? in
                guard !state.hidden.contains(app.id) else { return nil }
                if searchTerms[app.id] == nil { searchTerms[app.id] = AppSearch.terms(for: app, alias: state.aliases[app.id]) }
                return AppSearch.score(query: query, terms: searchTerms[app.id]!).map { (app.id, $0) }
            }.sorted { $0.1 == $1.1 ? title($0.0).localizedStandardCompare(title($1.0)) == .orderedAscending : $0.1 < $1.1 }.map(\.0)
        }
        if let folder { return visibleApps(in: folder) }
        return state.order.filter { id in
            if state.folders[id] != nil { return !visibleApps(in: id).isEmpty }
            return apps[id] != nil && !state.hidden.contains(id)
        }
    }
}
