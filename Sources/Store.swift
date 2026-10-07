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
    /// Icons drawn flat, at exactly the size they are painted.
    ///
    /// NSWorkspace hands back an image carrying every representation the bundle
    /// ships, so drawing one at an arbitrary size resamples it on the spot --
    /// measured at 74 to 126 ms per page turn inside a folder, three quarters of
    /// everything the turn spends drawing. Rasterising once and blitting after
    /// that turns the same work into a copy.
    private var rasterIcons: [RasterKey: NSImage] = [:]
    private struct RasterKey: Hashable { let id: String; let pixels: Int }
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
                // Nothing new to adopt, but every icon should still be loaded: this
                // covers a pass where an earlier load was dropped (the size
                // slider moved up, an app's bundle was briefly unreadable).
                guard discovered != self.apps else { self.prewarmIcons(); return }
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

    /// The one cached copy of an app's icon: a plain bitmap, `masterPixels` on a
    /// side. Every other size is drawn from it (see `icon(_:points:scale:)`).
    ///
    /// What `NSWorkspace.icon(forFile:)` returns is deliberately never kept. That
    /// object is backed by IconServices, and the first time it is drawn at a real
    /// size the system maps about 2 MB of store and about 2 MB of XPC shared
    /// memory behind it, held for as long as the image lives. Measured with 125
    /// apps: keeping the originals cost 308 MB, one block per app; flattening and
    /// dropping them cost 69 MB. A long session that had touched most of a
    /// 147-app library was sitting at 200-250 MB, nearly all of it that.
    func icon(_ id: String) -> NSImage {
        if let image = icons[id] { return image }
        guard let record = apps[id], pendingIcons.insert(id).inserted else { return placeholderIcon }
        let pixels = masterEdge()
        // Bundle icon lookup must not block the opening animation or drawing.
        iconQueue.async {
            // The system's image, and the memory behind it, lives and dies inside
            // this pool; only the flattened copy leaves it.
            let master: NSImage? = autoreleasepool {
                let original = NSWorkspace.shared.icon(forFile: record.path)
                original.size = NSSize(width: 128, height: 128)
                return Self.flattened(original, pixels: pixels)
            }
            DispatchQueue.main.async {
                self.pendingIcons.remove(id)
                guard self.apps[id] == record, let master else { return }
                self.icons[id] = master
                self.rasterIcons = self.rasterIcons.filter { $0.key.id != id }
                self.onIconChange?(id)
            }
        }
        return placeholderIcon
    }

    /// Edge, in pixels, of the stored copy: the largest an icon is drawn on any
    /// connected display. It starts from the icon-size preference and only ever
    /// grows (see `growMaster`), so everything smaller is a reduction, never an
    /// enlargement.
    private var masterPixels = 0
    private func masterEdge() -> Int {
        if masterPixels == 0 {
            let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
            masterPixels = max(128, Int((CGFloat(state.preferences.iconSize) * scale).rounded()))
        }
        return masterPixels
    }

    /// A larger icon than the stored copy can supply -- the size slider moved up,
    /// or a denser display arrived. Enlarging the bitmap would only blur it, so
    /// the stored copies are dropped and reloaded at the new size; the tiles
    /// show the placeholder for the moment that takes, which is a rare event.
    private func growMaster(toPixels pixels: Int) {
        guard pixels > masterEdge() else { return }
        masterPixels = pixels
        icons.removeAll()
        rasterIcons.removeAll()
        rasterQueued.removeAll()
        rasterQueue.removeAll()
        for id in apps.keys { _ = icon(id) }
    }

    /// Draws `source` once into a bitmap `pixels` on a side and returns that.
    /// nonisolated because it runs on the icon queue, off the main actor.
    nonisolated private static func flattened(_ source: NSImage, pixels: Int) -> NSImage? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = NSSize(width: 128, height: 128)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        source.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128), from: .zero,
                    operation: .sourceOver, fraction: 1, respectFlipped: false,
                    hints: [.interpolation: NSImageInterpolation.high])
        NSGraphicsContext.restoreGraphicsState()
        let flat = NSImage(size: NSSize(width: 128, height: 128))
        flat.addRepresentation(rep)
        return flat
    }

    /// The icon for `id` flattened to the exact size it will be drawn at, so the
    /// draw is a blit rather than a resample. `points` is the edge in points and
    /// `scale` the display's backing factor; a different size is a different
    /// entry, which is what lets the folder previews' nine small copies live
    /// alongside the full-size one.
    ///
    /// The placeholder is never cached -- it is what `icon` returns while the
    /// real one is still being read, and caching it would freeze that in.
    /// nil while the flat copy does not exist yet. Flattening one costs about
    /// 14 ms, so doing it on demand inside the first draw of a 63-app folder was
    /// a third of a second of freeze; the caller paints the original this once
    /// and the drip below has the flat copy ready before anything scrolls.
    func flatIcon(_ id: String, points: CGFloat, scale: CGFloat) -> NSImage? {
        let pixels = Int((points * max(scale, 1)).rounded())
        guard pixels > 0 else { return nil }
        growMaster(toPixels: pixels)
        guard icons[id] != nil else { return nil }
        let key = RasterKey(id: id, pixels: pixels)
        if let cached = rasterIcons[key] { return cached }
        if rasterQueued.insert(key).inserted { rasterQueue.append((id, points)); dripRasters() }
        return nil
    }

    func icon(_ id: String, points: CGFloat, scale: CGFloat) -> NSImage {
        let pixels = Int((points * max(scale, 1)).rounded())
        guard pixels > 0 else { return icon(id) }
        growMaster(toPixels: pixels)
        guard icons[id] != nil else { return icon(id) }
        let key = RasterKey(id: id, pixels: pixels)
        if let cached = rasterIcons[key] { return cached }
        let source = icon(id)
        // The stored copy is already exactly this size: share it rather than
        // keeping a second identical bitmap.
        if pixels == masterEdge() { rasterIcons[key] = source; return source }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return source }
        rep.size = NSSize(width: points, height: points)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        source.draw(in: NSRect(x: 0, y: 0, width: points, height: points), from: .zero,
                    operation: .sourceOver, fraction: 1, respectFlipped: false,
                    hints: [.interpolation: NSImageInterpolation.high])
        NSGraphicsContext.restoreGraphicsState()
        let flat = NSImage(size: NSSize(width: points, height: points))
        flat.addRepresentation(rep)
        rasterIcons[key] = flat
        return flat
    }

    // Read-only, for the memory and paging probes; nothing in the app reads them.
    var rasterPending: Int { rasterQueue.count }

    /// Roughly what the flattened icons are holding, for the memory probe.
    var rasterIconBytes: Int {
        rasterIcons.keys.reduce(0) { $0 + $1.pixels * $1.pixels * 4 }
    }

    var rasterIconSummary: String {
        let byPixels = Dictionary(grouping: rasterIcons.keys, by: { $0.pixels })
        return byPixels.sorted { $0.key > $1.key }
            .map { "\($0.value.count) at \($0.key)px = \(String(format: "%.1f", Double($0.value.count * $0.key * $0.key * 4) / 1_048_576)) MB" }
            .joined(separator: ", ")
    }

    /// Flattening every icon costs a few milliseconds each, so doing a folder's
    /// worth on demand turned the first open into a freeze. The drip below does
    /// it ahead of time, a few milliseconds per run-loop turn, while the
    /// launcher is idle, so it never lands as a stall.
    ///
    /// (There used to be a second drip here that drew each freshly loaded icon
    /// into a one-pixel scratch to pre-pay the .icns decode. The decode now
    /// happens once, on the icon queue, when the stored copy is made -- see
    /// `icon(_:)` -- so there is nothing left for it to warm.)

    /// Set while the clip view is animating across a page. That animation is
    /// driven from the main thread and redraws as it goes, so flattening work
    /// landing in the middle of it is exactly the stutter this cache exists to
    /// remove. A folder opening is a Core Animation transform on the render
    /// server, which main-thread work cannot disturb, so it does not pause.
    var rasterDripPaused = false {
        didSet { if !rasterDripPaused { dripRasters() } }
    }

    private var rasterQueue: [(id: String, points: CGFloat)] = []
    private var rasterQueued: Set<RasterKey> = []
    private var rasterScale: CGFloat = 2
    private var rasterDripping = false
    private var rasterSizes: [CGFloat] = []

    /// render() runs often and the sizes rarely change, so a repeat call with
    /// the same geometry is ignored. Without that the queue was rebuilt on every
    /// render and the drip never drained.
    /// `groups` pairs a set of ids with the sizes those ids get drawn at: the
    /// grid on screen at its size, and the contents of its folders at the size
    /// they will be drawn at once a card opens. Doing the folders here, while
    /// nothing is moving, is what keeps the first page turn inside a freshly
    /// opened folder as cheap as every turn after it.
    func prewarmRasters(_ groups: [(ids: [String], points: [CGFloat])], scale: CGFloat) {
        let scale = max(scale, 1)
        // Keep every size still in use rather than emptying the cache whenever
        // the set changes. The root grid and an open folder draw at different
        // sizes, so clearing on change meant each folder open threw away
        // everything -- including the copies flattened ahead of time for that
        // very folder -- and flattened them again inside the first page turn.
        let sizes = groups.flatMap(\.points).sorted()
        for points in sizes where points > 0 { growMaster(toPixels: Int((points * scale).rounded())) }
        if sizes != rasterSizes || scale != rasterScale {
            rasterSizes = sizes; rasterScale = scale
            let wanted = Set(sizes.map { Int(($0 * scale).rounded()) })
            rasterIcons = rasterIcons.filter { wanted.contains($0.key.pixels) }
            rasterQueued = rasterQueued.filter { wanted.contains($0.pixels) }
            rasterQueue.removeAll { !wanted.contains(Int(($0.points * scale).rounded())) }
        }
        for group in groups {
            for points in group.points where points > 0 {
                let key = { RasterKey(id: $0, pixels: Int((points * scale).rounded())) }
                for id in group.ids where icons[id] != nil && rasterIcons[key(id)] == nil
                    && rasterQueued.insert(key(id)).inserted {
                    rasterQueue.append((id, points))
                }
            }
        }
        dripRasters()
    }

    /// Flattens what is already queued, right now, up to `seconds`.
    ///
    /// Called while a folder card is animating open. That animation is a Core
    /// Animation transform running on the render server, so it does not care
    /// what the main thread is doing -- which makes it the one window where this
    /// work is free. Doing it here instead of leaving it to the drip is what
    /// stops the first page turn being the slow one: the turn is driven from the
    /// main thread, so anything still outstanding when it starts is stutter.
    /// It also stops the moment the user does anything. A click or a scroll
    /// waiting in the queue means the main thread is wanted elsewhere, and the
    /// drip will finish whatever is left; without this the cap alone could hold
    /// the thread for the better part of half a second on a large folder.
    private static let interrupting: NSEvent.EventTypeMask =
        [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel, .magnify, .swipe]

    @discardableResult
    func flushRasters(within seconds: TimeInterval) -> Int {
        let deadline = Date().addingTimeInterval(seconds)
        var done = 0
        while Date() < deadline,
              NSApp.nextEvent(matching: Self.interrupting, until: .distantPast,
                              inMode: .default, dequeue: false) == nil,
              let next = rasterQueue.popLast() {
            rasterQueued.remove(RasterKey(id: next.id, pixels: Int((next.points * rasterScale).rounded())))
            _ = icon(next.id, points: next.points, scale: rasterScale)
            done += 1
        }
        return done
    }

    /// Drops flattened icons for anything not in `ids` -- the tiles the launcher
    /// is currently showing, plus the level underneath. Closing a folder of 63
    /// apps gives its 17 MB back.
    func keepRasters(for ids: Set<String>) {
        rasterIcons = rasterIcons.filter { ids.contains($0.key.id) }
        rasterQueued = rasterQueued.filter { ids.contains($0.id) }
        rasterQueue.removeAll { !ids.contains($0.id) }
    }

    private func dripRasters() {
        guard !rasterDripping, !rasterDripPaused, !rasterQueue.isEmpty else { return }
        rasterDripping = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.rasterDripping = false
            let deadline = Date().addingTimeInterval(0.012)
            // The deadline is checked before taking work, never after: popping
            // first and then giving up would quietly drop that icon.
            while Date() < deadline, let next = self.rasterQueue.popLast() {
                self.rasterQueued.remove(RasterKey(id: next.id, pixels: Int((next.points * self.rasterScale).rounded())))
                _ = self.icon(next.id, points: next.points, scale: self.rasterScale)
            }
            self.dripRasters()
        }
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
