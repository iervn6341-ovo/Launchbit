import AppKit
import AVFoundation
import CoreImage
import ImageIO
import QuartzCore
import os

@MainActor
final class LauncherController: NSObject, NSSearchFieldDelegate, NSWindowDelegate, TileActions {
    let store: LauncherStore
    let window: LauncherWindow
    let root = CanvasView()
    let wallpaperView = BackdropImageView()
    let shade = BackdropView()
    let glass = BackdropEffectView()
    let folderPanel = BackdropEffectView()
    let search = NSSearchField()
    /// Two live grids rather than one. The level behind an open folder used to
    /// be torn down and replaced by the folder's own contents, with a bitmap
    /// snapshot standing in for it. That snapshot cost about 32 ms to take over
    /// a 146-app library -- paid on the click whenever the cached one was for
    /// the wrong level -- and, being a quarter-resolution picture of a grid
    /// drawn at 2x, it was visibly softer than what it replaced: icons looked
    /// shrunken and the folder tiles' pale outlines bled outwards. Keeping both
    /// levels as real views removes the capture, removes the rebuild on the way
    /// back out, and leaves the background at full fidelity.
    let rootScroll = LauncherScrollView()
    let rootGrid = CanvasView()
    let cardScroll = LauncherScrollView()
    let cardGrid = CanvasView()
    var scroll: LauncherScrollView { folder == nil ? rootScroll : cardScroll }
    var grid: CanvasView { folder == nil ? rootGrid : cardGrid }
    let dots = PageDotsView()
    let empty = NSTextField(labelWithString: "")
    let folderTitle = NSButton()
    let folderBack = NSButton()
    let settingsButton = NSButton()
    var onSettings: (() -> Void)?
    var onDismissSettings: (() -> Void)?
    var onError: ((String) -> Void)?
    private(set) var isVisible = false
    /// Folders can hold folders, so the open folder is the last entry of a path
    /// rather than a single id. `folder` stays the current level so the rest of
    /// the controller reads unchanged.
    private var folderPath: [String] = []
    private var folder: String? {
        get { folderPath.last }
        set { folderPath = newValue.map { [$0] } ?? [] }
    }
    private var page = 0
    private var folderPage = 0
    private var selectedID: String?
    private var rootTiles: [TileView] = []
    private var cardTiles: [TileView] = []
    private var tiles: [TileView] {
        get { folder == nil ? rootTiles : cardTiles }
        set { if folder == nil { rootTiles = newValue } else { cardTiles = newValue } }
    }
    /// The tiles of the level that is not being laid out. While a folder is open
    /// these are on screen behind the card, so they still need repainting.
    private var inactiveTiles: [TileView] { folder == nil ? cardTiles : rootTiles }
    private var eventMonitor: Any?
    private var scrollDelta: CGFloat = 0
    private var lastPageChange = Date.distantPast
    private var lastScrollTime: TimeInterval = -.infinity
    /// How much wheel movement counts as a deliberate step. Measured on an MX
    /// Master, one detent is worth about 5.7 line units, so this triggers on a
    /// single detent while ignoring the sub-unit dribble a free-spinning wheel
    /// produces as it coasts to a stop. Trackpad-style pixel deltas are much
    /// finer grained, hence the separate figure.
    private let wheelStepLines: CGFloat = 2
    private let wheelStepPoints: CGFloat = 6
    private var pendingIconIDs = Set<String>()
    private var edgeTimer: Timer?
    private var edgeDirection = 0
    private var immediateEdgeTurned = false
    private var renderToken = 0
    private var visibilityToken = 0
    private var isPresenting = false
    private var pendingRefresh = false
    private var gestureStartOffset: CGFloat?
    private var gestureStartPage = 0
    private var gestureLastDistance: CGFloat = 0
    private var gestureLastTime: TimeInterval = 0
    private var gestureVelocity: CGFloat = 0
    private var pageAnimationToken = 0
    private var isPaging = false
    /// One cache per grid. Sharing a single cache meant every step in or out of
    /// a folder looked like a content change and rebuilt every tile; with the
    /// two grids kept alive, closing a folder now finds the level below exactly
    /// as it was left and rebuilds nothing.
    private struct GridCache {
        var items: [String] = []
        var folder: String?
        var preferences: Preferences?
        var size = NSSize.zero
    }
    private var rootCache = GridCache()
    private var cardCache = GridCache()
    private var cache: GridCache {
        get { folder == nil ? rootCache : cardCache }
        set { if folder == nil { rootCache = newValue } else { cardCache = newValue } }
    }
    private var cachedItems: [String] {
        get { cache.items } set { cache.items = newValue }
    }
    private var cachedFolder: String? {
        get { cache.folder } set { cache.folder = newValue }
    }
    private var cachedPreferences: Preferences? {
        get { cache.preferences } set { cache.preferences = newValue }
    }
    private var cachedGridSize: NSSize {
        get { cache.size } set { cache.size = newValue }
    }
    private var priorPresentation: NSApplication.PresentationOptions = []
    private var wallpaperKey = ""
    private let wallpaperQueue = DispatchQueue(label: "local.launchbit.wallpaper", qos: .utility)
    private let wallpaperContext = CIContext(options: [.cacheIntermediates: false])
    private var wallpaperTask: DispatchWorkItem?
    private var iconRefreshScheduled = false
    private var badgeTimer: Timer?
    private var isDraggingItem = false
    private var openingSettings = false
    private var resizeObserver: NSObjectProtocol?
    /// Always-on trace for the screen-parameter relayout race (see show() and
    /// the didChangeScreenParametersNotification observer below). Unlike
    /// Probe, this is not gated behind LAUNCHBIT_PROBE=1 -- the whole point is
    /// that a report of "the folder grid jumped after a while" can be traced
    /// after the fact from Console.app / `log show`, without having had the
    /// foresight to launch with the env var set first.
    private static let layoutLog = Logger(subsystem: "local.launchbit.launcher", category: "layout")
    /// didChangeScreenParametersNotification (menu-bar auto-hide finishing,
    /// a display reconfiguring, waking from sleep) fires asynchronously --
    /// often tens to hundreds of ms after show() sets presentationOptions,
    /// sometimes close to a second after a sleep/wake cycle. A plain Bool set
    /// back to false at the end of show()'s synchronous block does not cover
    /// that gap, so the notification lands after the guard has already
    /// re-opened and drives a second, later render() with the now-settled
    /// screen metrics -- which is what shows up as the folder grid's icon
    /// size/spacing changing a second or so after it first appears. Tracking
    /// a deadline instead of a flag keeps the suppression alive for as long
    /// as that notification can plausibly still be in flight.
    private var suppressScreenRelayoutUntil: CFTimeInterval = 0
    private static let screenRelayoutSuppressWindow: CFTimeInterval = 0.6
    /// Diagnostic-only, not part of the real tile cache: the last folder cell
    /// size layoutLog reported, so the trace below fires on an actual
    /// icon-size/padding change rather than every render() call.
    private var lastLoggedCellSize: NSSize = .zero
    private var lastLoggedFolderPanelFrame: NSRect = .zero
    private var launchingTile: TileView?
    private var dragSourceID: String?
    private var dragBaseItems: [String]?
    private var dragPreviewItems: [String]?
    private var dropCommitted = false
    private var dropAnimationInProgress = false
    private var preserveTilesOnNextRefresh = false
    private var dragLayoutAnimationToken = 0
    private var folderTransitionToken = 0
    private var folderTransitionCleanupWorkItem: DispatchWorkItem?
    private var plainFieldEditor: PlainFieldEditor?
    private var dragNewPage = false
    private var dragOverlay: BackdropImageView?
    private var dragHoverTarget: String?
    private var dragHoverTimer: Timer?
    private var dragHoverGroupReady = false
    private var dragHoverGroupingCandidate = false
    /// Counts down while an app being dragged is held outside the open folder's
    /// card. When it runs out the launcher steps up a level underneath the
    /// still-held app (see `leaveFolderWhileDragging`).
    private var folderExitTimer: Timer?
    /// True once a drag has stepped up out of its folder. The tile that took the
    /// mouse-down now lives in a card that has been hidden, so the release is
    /// also caught by `mouseUpMonitor` rather than trusted to reach that tile.
    private var dragLeftFolderMidDrag = false
    private var mouseUpMonitor: Any?
    /// Same reasoning for the movement: once the card is hidden, do not rely on
    /// it still reaching the tile that took the mouse-down. The counters say, in
    /// the dragDidEnd log, how many moves followed the step up and how many of
    /// them only the monitor delivered.
    private var mouseDragMonitor: Any?
    private var dragMovesAfterLeaving = 0
    private var dragMovesViaMonitor = 0
    private var dragLastWindowPoint = NSPoint.zero
    private static let folderExitDwell: TimeInterval = 1.2

    var query: String { search.stringValue }
    var items: [String] { store.items(query: query, folder: folder) }
    var activePage: Int { get { folder == nil ? page : folderPage } set { if folder == nil { page = newValue } else { folderPage = newValue } } }
    var columns: Int { folder == nil ? store.state.preferences.columns : store.state.preferences.folderColumns }
    var rows: Int { folder == nil ? store.state.preferences.rows : store.state.preferences.folderRows }
    var capacity: Int { columns * rows }
    var vertical: Bool { store.state.preferences.vertical && folder == nil && query.isEmpty }
    private var usesPersistedPages: Bool { folder == nil && query.isEmpty && !vertical }
    private var basePageCount: Int {
        let all = items
        if usesPersistedPages {
            return PagedLayout.pageCount(order: store.state.order, visible: all, capacity: capacity)
        }
        return max(1, (all.count + capacity - 1) / capacity)
    }
    var pageCount: Int { basePageCount + (dragNewPage && usesPersistedPages ? 1 : 0) }

    init(store: LauncherStore) {
        self.store = store
        window = LauncherWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.title = "Launchbit"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = root
        root.wantsLayer = true
        let fallback = CAGradientLayer()
        fallback.colors = [NSColor(calibratedRed: 0.1, green: 0.25, blue: 0.34, alpha: 1).cgColor, NSColor(calibratedRed: 0.23, green: 0.15, blue: 0.32, alpha: 1).cgColor, NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.22, alpha: 1).cgColor]
        fallback.startPoint = CGPoint(x: 0, y: 0); fallback.endPoint = CGPoint(x: 1, y: 1)
        root.layer = fallback
        wallpaperView.imageScaling = .scaleAxesIndependently
        root.addSubview(wallpaperView)
        glass.material = .hudWindow; glass.blendingMode = .behindWindow; glass.state = .active
        root.addSubview(glass)
        shade.wantsLayer = true; shade.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.30).cgColor
        root.addSubview(shade)
        configureGrid(rootScroll, rootGrid)
        folderPanel.material = .hudWindow; folderPanel.blendingMode = .withinWindow; folderPanel.state = .active
        folderPanel.appearance = NSAppearance(named: .darkAqua)
        folderPanel.wantsLayer = true; folderPanel.layer?.cornerRadius = 32
        folderPanel.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        folderPanel.layer?.borderWidth = 1
        root.addSubview(folderPanel)
        configureGrid(cardScroll, cardGrid)

        search.placeholderString = "搜尋"
        search.font = .systemFont(ofSize: 15)
        search.focusRingType = .none
        search.sendsSearchStringImmediately = true
        // The launcher search is a local filter, so disable recents and all
        // automatic text services associated with ordinary text entry.
        // AppKit focuses the first key view when the window becomes key, which
        // would be this field. Refusing focus until the user actually types
        // keeps macOS from parking its input companion next to it.
        search.refusesFirstResponder = true
        search.isAutomaticTextCompletionEnabled = false
        search.cell?.usesSingleLineMode = true
        (search.cell as? NSSearchFieldCell)?.searchMenuTemplate = nil
        search.recentsAutosaveName = nil
        search.delegate = self
        search.appearance = NSAppearance(named: .darkAqua)
        search.setAccessibilityLabel("搜尋應用程式")
        root.addSubview(search)
        root.addSubview(dots)
        empty.font = .systemFont(ofSize: 19, weight: .medium); empty.textColor = .white
        empty.alignment = .center; root.addSubview(empty)

        folderTitle.isBordered = false; folderTitle.font = .systemFont(ofSize: 24, weight: .medium)
        folderTitle.contentTintColor = .white; folderTitle.target = self; folderTitle.action = #selector(renameOpenFolder)
        root.addSubview(folderTitle)
        configureSymbolButton(folderBack, symbol: "chevron.left", label: "返回上一層", action: #selector(closeFolder))
        root.addSubview(folderBack)
        configureSymbolButton(settingsButton, symbol: "gearshape", label: "設定", action: #selector(settings))
        root.addSubview(settingsButton)

        // This temporary scene snapshot sits above both the old backdrop and
        // the newly rendered folder. Cross-fading one coherent scene prevents
        // the wallpaper, icons and card from appearing to move independently.

        root.onBlank = { [weak self] event in self?.blankClick(event, insideFolder: false) }
        root.onScroll = { [weak self] in self?.handleScroll($0) }
        root.onPageDrag = { [weak self] delta, ended in self?.pageDrag(delta, ended: ended) }
        root.makeMenu = { [weak self] in self?.backgroundMenu() ?? NSMenu() }
        root.onDrop = { [weak self] id, point in self?.dropOnOuterCanvas(id, point: point) ?? false }
        root.onDragLocation = { [weak self] point in self?.trackDragEdge(point) }
        for canvas in [rootGrid, cardGrid] {
            canvas.onBlank = { [weak self] event in self?.blankClick(event, insideFolder: true) }
            canvas.onScroll = { [weak self] event in
                guard let self else { return }
                if self.vertical { self.scroll.scrollWheel(with: event) } else { self.handleScroll(event) }
            }
            canvas.onPageDrag = root.onPageDrag
            canvas.makeMenu = root.makeMenu
            canvas.onDrop = { [weak self] id, point in self?.dropOnBlank(id, point: point) ?? false }
            canvas.onDragLocation = { [weak self, weak canvas] point in
                guard let self, let canvas else { return }
                self.trackDragEdge(self.root.convert(point, from: canvas))
                self.previewDropOnBlank(at: point)
            }
        }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window.isKeyWindow, self.isVisible else { return event }
            return self.handleKey(event) ? nil : event
        }
        mouseDragMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDragged) { [weak self] event in
            guard let self, self.isDraggingItem, self.dragLeftFolderMidDrag, let id = self.dragSourceID else { return event }
            self.dragMovesViaMonitor += 1
            self.dragMoved(id, to: event.locationInWindow)
            return event
        }
        mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            guard let self, self.isDraggingItem, self.dragLeftFolderMidDrag, let id = self.dragSourceID else { return event }
            self.dragDidEnd(id, at: event.locationInWindow)
            return event
        }
        resizeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                let now = CACurrentMediaTime()
                guard now >= self.suppressScreenRelayoutUntil else {
                    Self.layoutLog.notice("screenParametersChanged: suppressed, \(self.suppressScreenRelayoutUntil - now, format: .fixed(precision: 3))s left in window")
                    return
                }
                let before = self.root.bounds.size
                self.configureWindow(); self.render()
                Self.layoutLog.notice("screenParametersChanged: relayout ran, root size \(before.width, format: .fixed(precision: 1))x\(before.height, format: .fixed(precision: 1)) -> \(self.root.bounds.width, format: .fixed(precision: 1))x\(self.root.bounds.height, format: .fixed(precision: 1)), folder=\(self.folder ?? "nil", privacy: .public)")
            }
        }
        // Instantiating the shared field editor costs ~20 ms the first time.
        // Pay it at launch instead of inside the first show().
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            _ = self.window.fieldEditor(true, for: self.search)
            self.plainFieldEditor?.isAutomaticTextCompletionEnabled = false
        }
    }

    private func configureGrid(_ scroll: LauncherScrollView, _ grid: CanvasView) {
        scroll.drawsBackground = false; scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false; scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay; scroll.documentView = grid
        scroll.wantsLayer = true
        scroll.contentView.wantsLayer = true
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        root.addSubview(scroll)
    }

    private func configureSymbolButton(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.imagePosition = .imageOnly; button.isBordered = false
        button.contentTintColor = .white.withAlphaComponent(0.7)
        button.target = self; button.action = action; button.toolTip = label; button.setAccessibilityLabel(label)
    }

    func toggle() { isVisible ? hide() : show() }
    func show() {
        guard !isVisible else { window.makeKeyAndOrderFront(nil); return }
        Probe.startStallWatch()
        Probe.memory("at show")
        store.refreshBadges()
        startBadgePolling()
        visibilityToken += 1
        let token = visibilityToken
        isPresenting = true
        openingSettings = false
        isVisible = true; folder = nil; selectedID = nil
        page = store.state.preferences.rememberPage ? store.state.lastPage : 0
        search.stringValue = ""; scrollDelta = 0
        clearApplicationLaunchAnimation()
        // Hiding the menu bar posts didChangeScreenParameters, which used to
        // drive a second configureWindow()/render() in the middle of show() --
        // a full duplicate layout, ~8 ms, on every single open. Set the
        // presentation options first so the one layout below sees the final
        // screen metrics, and suppress the notification for a window past the
        // end of this synchronous block: the notification is posted
        // asynchronously once the menu bar actually finishes auto-hiding,
        // which can land well after this function returns (worse, and more
        // noticeably, after sleep/wake or a Space change) -- a flag flipped
        // back off here would already be open by the time it arrives, letting
        // that stale-metrics notification drive a second, later relayout that
        // reads as the folder grid's icon size/spacing jumping a second or so
        // after it first appeared.
        if !window.isVisible { priorPresentation = NSApp.presentationOptions }
        suppressScreenRelayoutUntil = CACurrentMediaTime() + Self.screenRelayoutSuppressWindow
        if !store.state.preferences.windowed { NSApp.presentationOptions = [.autoHideMenuBar] }
        configureWindow()
        render()
        flushStaleTiles()
        NSApp.activate(ignoringOtherApps: true)
        let alreadyOnscreen = window.isVisible
        if !alreadyOnscreen { window.alphaValue = 0 }
        // Deliberately not the search field. Focusing a text field makes macOS
        // park its UIKit-hosted input companion (a TUINSWindow) beside it -- the
        // input companion can take key focus. Typing still
        // reaches the search box: handleKey() focuses it on the first printable
        // character and forwards the keystroke.
        search.refusesFirstResponder = true
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(root)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        animateLaunchSurface(showing: true, duration: reduced ? 0.12 : 0.28)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduced ? 0.12 : 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.2, 1)
            window.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.visibilityToken == token, self.isVisible else { return }
                self.isPresenting = false
                self.flushPendingRefresh()
                if Date().timeIntervalSince(self.store.lastScan) > 30 { self.store.scan() }
            }
        })
    }

    func hide(deactivate: Bool = true, launching appID: String? = nil) {
        guard isVisible else { return }
        badgeTimer?.invalidate(); badgeTimer = nil
        Probe.memory("at hide")
        if isDraggingItem { finishInterruptedDrag() }
        visibilityToken += 1
        let token = visibilityToken
        isVisible = false
        isPresenting = false
        if openingSettings {
            onDismissSettings?()
            openingSettings = false
        }
        gestureStartOffset = nil
        stopEdgePaging()
        store.state.lastPage = page; store.save()
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let appID {
            // hide() never touches folder/folderPath/cardCache -- only show()
            // resets folder to nil, and only for the root grid's own render.
            // So whatever folder was open when the app inside it launched is
            // still "open" as far as cardCache is concerned the next time
            // this same folder is reopened.
            Self.layoutLog.notice("hide(launching): appID=\(appID, privacy: .public), folder=\(self.folder ?? "nil", privacy: .public), folderPanelAnimating=\(self.folderPanel.layer?.animation(forKey: "folder-transition") != nil)")
            animateApplicationLaunch(appID, duration: reduced ? 0.10 : 0.24)
        }
        animateLaunchSurface(showing: false, duration: reduced ? 0.10 : 0.24, closingScale: appID == nil ? 1.045 : 1.09)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduced ? 0.10 : 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.visibilityToken == token, !self.isVisible else { return }
                self.window.orderOut(nil)
                self.clearApplicationLaunchAnimation()
                NSApp.presentationOptions = self.priorPresentation
                if deactivate { NSApp.hide(nil) }
            }
        })
    }

    private func animateLaunchSurface(showing: Bool, duration: TimeInterval, closingScale: CGFloat = 1.045) {
        for view in [rootScroll, cardScroll] {
            guard !view.isHidden else {
                // A view that is hidden right now still needs its previous
                // "launch-scale" cleared, not just skipped. hide(launching:)
                // scales cardScroll up to closingScale (1.09 for an app
                // launch) with isRemovedOnCompletion = false, so it survives
                // its own animation. show() always resets folder to nil
                // *before* calling this, so cardScroll is hidden at exactly
                // this moment every single time -- the old `where
                // !view.isHidden` filter skipped it here unconditionally,
                // meaning that leftover 109% scale was never actually
                // cleared. It sat dormant on cardScroll.layer until the same
                // folder was reopened and its own "folder-transition" spring
                // animation finished and got removed (~0.44 s later) --
                // uncovering the stale 1.09x transform underneath, which
                // reads as the icons/padding suddenly jumping about a second
                // after the folder appears to have opened normally. Resetting
                // unconditionally, even while hidden, means there is nothing
                // left to resurface.
                view.layer?.removeAnimation(forKey: "launch-scale")
                view.layer?.transform = CATransform3DIdentity
                continue
            }
            animateLaunchSurface(view, showing: showing, duration: duration, closingScale: closingScale)
        }
    }

    private func animateLaunchSurface(_ scroll: LauncherScrollView, showing: Bool, duration: TimeInterval, closingScale: CGFloat) {
        guard let layer = scroll.layer else { return }
        let current = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "launch-scale")
        let target = CATransform3DIdentity
        layer.transform = target
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Scale around the viewport's center, not the layer's top-left origin.
        func centeredScale(_ scale: CGFloat) -> CATransform3D {
            var transform = CATransform3DMakeTranslation(scroll.bounds.midX * (1 - scale), scroll.bounds.midY * (1 - scale), 0)
            transform = CATransform3DScale(transform, scale, scale, 1)
            return transform
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: showing && window.alphaValue == 0 ? centeredScale(1.07) : current)
        animation.toValue = NSValue(caTransform3D: showing ? target : centeredScale(closingScale))
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.75, 0.2, 1)
        animation.fillMode = .forwards; animation.isRemovedOnCompletion = showing
        layer.add(animation, forKey: "launch-scale")
    }

    private func animateApplicationLaunch(_ id: String, duration: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let tile = tiles.first(where: { $0.id == id }), let layer = tile.layer else {
            Self.layoutLog.notice("animateApplicationLaunch: no tile found for \(id, privacy: .public) in folder=\(self.folder ?? "nil", privacy: .public)")
            return
        }
        Self.layoutLog.notice("animateApplicationLaunch: tile=\(ObjectIdentifier(tile).hashValue), frame=\(NSStringFromRect(tile.frame), privacy: .public), folder=\(self.folder ?? "nil", privacy: .public)")
        clearApplicationLaunchAnimation()
        launchingTile = tile
        // Tile layers use AppKit's top-left geometry. Compensate explicitly so the
        // icon expands around its own center instead of drifting down and right.
        var enlarged = CATransform3DMakeTranslation(tile.bounds.midX * (1 - 1.42), tile.bounds.midY * (1 - 1.42), 0)
        enlarged = CATransform3DScale(enlarged, 1.42, 1.42, 1)
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        scale.toValue = NSValue(caTransform3D: enlarged)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0; fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]; group.duration = duration
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.18, 0.72, 0.22, 1)
        group.fillMode = .forwards; group.isRemovedOnCompletion = false
        layer.add(group, forKey: "application-launch")
    }

    private func clearApplicationLaunchAnimation() {
        if let tile = launchingTile {
            Self.layoutLog.notice("clearApplicationLaunchAnimation: tile=\(ObjectIdentifier(tile).hashValue), folder=\(self.folder ?? "nil", privacy: .public)")
        }
        launchingTile?.layer?.removeAnimation(forKey: "application-launch")
        launchingTile = nil
    }

    func configureWindow() {
        let prefs = store.state.preferences
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens[0]
        if prefs.windowed {
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.level = .normal; window.hasShadow = true
            window.minSize = NSSize(width: 780, height: 560)
            let size = NSSize(width: min(1100, screen.visibleFrame.width - 80), height: min(760, screen.visibleFrame.height - 80))
            window.setContentSize(size)
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.midY - size.height / 2))
        } else {
            window.styleMask = [.borderless]; window.level = .floating; window.hasShadow = false
            window.setFrame(screen.frame, display: true)
        }
        updateWallpaper(screen)
    }

    private func updateWallpaper(_ screen: NSScreen) {
        let prefs = store.state.preferences
        glass.isHidden = prefs.wallpaper
        wallpaperView.isHidden = !prefs.wallpaper
        guard prefs.wallpaper else { return }
        guard let url = WallpaperResolver.currentURL(for: screen) else { return }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let screenSize = screen.frame.size
        let backingScale = screen.backingScaleFactor
        let key = "\(url.path)-\(modified)-\(prefs.blur)-\(screenSize)-\(backingScale)"
        guard key != wallpaperKey else { return }
        wallpaperKey = key
        // The blur setting is in points, so the backdrop looks the same whatever
        // the source resolution happens to be. It used to be applied in the
        // decoded image's own pixels, which made the same setting mean wildly
        // different things for a 214 px aerial thumbnail and a 4K still.
        let effectiveRadius = prefs.blur * backingScale
        // A Gaussian blur destroys every detail finer than its radius, so once
        // the backdrop is blurred there is nothing to be gained from keeping it
        // at the display's full resolution -- and keeping it there cost about
        // 28 MB per copy, held three times over (CoreImage working buffer,
        // CGImage, layer contents). Working at an eighth of the blur radius is
        // indistinguishable (measured: at most a 7/255 channel difference at the
        // default setting) and drops that to well under a megabyte. An unblurred
        // wallpaper still decodes at full resolution, which is the whole point
        // of decoding it at the display's density in the first place.
        let reduction = max(1, effectiveRadius / 8)
        let radius = effectiveRadius / reduction
        let maxPixels = max(screenSize.width, screenSize.height) * backingScale * 1.5 / reduction
        let targetRatio = screenSize.width / screenSize.height
        wallpaperTask?.cancel()
        let context = wallpaperContext
        let task = DispatchWorkItem { [weak self] in
            let cg: CGImage?
            if WallpaperResolver.isVideo(url) {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                // Any frame will do; allowing the nearest keyframe keeps this to
                // about 120 ms instead of forcing an exact-time decode.
                generator.requestedTimeToleranceBefore = .positiveInfinity
                generator.requestedTimeToleranceAfter = .positiveInfinity
                generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
                cg = try? generator.copyCGImage(at: .zero, actualTime: nil)
            } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
            } else { cg = nil }
            guard let cg else { return }
            let ci = CIImage(cgImage: cg)
            let extent = ci.extent
            let crop: CGRect
            if extent.width / extent.height > targetRatio {
                let width = extent.height * targetRatio
                crop = CGRect(x: (extent.width - width) / 2, y: 0, width: width, height: extent.height)
            } else {
                let height = extent.width / targetRatio
                crop = CGRect(x: 0, y: (extent.height - height) / 2, width: extent.width, height: height)
            }
            let image: CGImage?
            if radius > 0 {
                let blurred = ci.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]).cropped(to: crop)
                image = context.createCGImage(blurred, from: crop)
            } else {
                // Nothing to filter, but cropping the decoded frame directly is a
                // trap: a cropped CGImage shares its parent's buffer, so the whole
                // frame stays alive, and an HDR aerial decodes at 16 bits per
                // channel. Together that more than doubled the cost of a sharp
                // wallpaper. Draw the crop into an 8-bit sRGB bitmap instead, which
                // lets the full frame go.
                let width = Int(crop.width.rounded()), height = Int(crop.height.rounded())
                if width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
                   let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                    bitmap.interpolationQuality = .high
                    bitmap.draw(cg, in: CGRect(x: -crop.origin.x, y: -crop.origin.y,
                                               width: CGFloat(cg.width), height: CGFloat(cg.height)))
                    image = bitmap.makeImage()
                } else {
                    image = cg.cropping(to: crop)
                }
            }
            guard let image else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wallpaperKey == key else { return }
                self.wallpaperView.image = NSImage(cgImage: image, size: screenSize)
            }
        }
        wallpaperTask = task
        wallpaperQueue.async(execute: task)
    }

    /// Resolves and blurs the wallpaper before the first open so show() finds
    /// it cached instead of decoding one mid-animation.
    func prewarm() {
        guard !isVisible, store.state.preferences.wallpaper,
              let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        updateWallpaper(screen)
    }

    func wallpaperChanged() {
        // Activation can generate Space notifications too. Keep the cached
        // image when its URL, modification date and display dimensions match.
        guard isVisible else { return }
        let screen = window.screen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let screen { updateWallpaper(screen) }
    }

    func refreshIcons(_ id: String) {
        pendingIconIDs.insert(id)
        scheduleTileRepaint()
    }

    /// A badge change repaints exactly the tiles that draw it -- including the
    /// folders that add it into their total -- through the same batching an
    /// arriving icon uses.
    func refreshBadges(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        pendingIconIDs.formUnion(ids)
        scheduleTileRepaint()
    }

    private func scheduleTileRepaint() {
        guard !iconRefreshScheduled else { return }
        iconRefreshScheduled = true
        // Icons arrive one at a time from the loading queue, and each wave
        // repaints every tile that draws one. A 50 ms window turned a cold
        // prewarm of ~146 icons into about twenty repaint waves in the first
        // second the launcher was on screen -- which is when it is most likely
        // to be clicked. A wider window merges them without a visible delay.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.iconRefreshScheduled = false
            let ids = self.pendingIconIDs
            self.pendingIconIDs.removeAll()
            guard !ids.isEmpty else { return }
            Probe.note("iconRefresh \(ids.count) ids")
            // While hidden nothing is on screen to repaint, but the tiles are
            // reused by the next show(), so record that they owe a redraw.
            let reach = self.isVisible ? self.tileInterestRect : .null
            // The other level is either off screen entirely or sitting behind an
            // open card, where every one of its tiles is in view; there is no
            // page to be off, so it has no reach test of its own.
            let otherReach: NSRect = self.isVisible && self.folder != nil ? .infinite : .null
            for (group, rect) in [(self.tiles, reach), (self.inactiveTiles, otherReach)] {
                for tile in group where tile.dependsOnIcon(in: ids) {
                    if tile.frame.intersects(rect) { tile.iconsAreStale = false; tile.needsDisplay = true }
                    else { tile.iconsAreStale = true }
                }
            }
        }
    }

    /// The current page plus one page either side. Icons that land outside it
    /// are repainted by `flushStaleTiles()` when that page comes into reach.
    private var tileInterestRect: NSRect {
        guard !vertical else { return scroll.documentVisibleRect.insetBy(dx: 0, dy: -scroll.contentSize.height) }
        let width = scroll.contentSize.width
        guard width > 0 else { return grid.bounds }
        return NSRect(x: CGFloat(activePage - 1) * width, y: 0, width: width * 3, height: max(grid.bounds.height, 1))
    }

    /// Rasterises the tiles just off the edge of the current page, a few at a
    /// time, while nothing else is happening. Without it the first turn of the
    /// wheel has to draw the whole incoming page inside the paging animation --
    /// measured at 85 ms on the folder card, which is the hitch on the first
    /// page change and only the first. Spread over run-loop turns it never lands
    /// as a single stall, and the reach is the same one page either side that
    /// the stale-icon flush already uses, so it costs no more memory than
    /// paging there would have.
    private func flushStaleTiles() {
        let reach = tileInterestRect
        for tile in tiles where tile.iconsAreStale && tile.frame.intersects(reach) {
            tile.iconsAreStale = false
            tile.needsDisplay = true
        }
        cullDistantTiles(reach)
    }

    /// AppKit repaints the whole document subtree on every frame of a paging
    /// animation, including the pages nowhere near the viewport -- all 62 tiles
    /// of a five-page folder, about 25 times, for a turn that shows 15 of them.
    /// None of the layer redraw policies stop it. A hidden view is not drawn at
    /// all, which does, and it costs nothing: the reach is the same page either
    /// side that the stale-icon flush already uses, so the incoming page is
    /// always visible before the animation starts.
    private func cullDistantTiles(_ reach: NSRect) {
        // Never while something is being dragged: a tile in flight sits wherever
        // the pointer is, including over a page it does not belong to yet, and
        // hiding it mid-drag would make it vanish from under the cursor.
        guard !vertical else { return }
        for tile in tiles {
            let wanted = tile.frame.intersects(reach)
            // While dragging only ever bring tiles back. Skipping the whole pass
            // also skipped this half of it, so an edge page-turn during a drag
            // arrived on a page whose tiles had been culled earlier and left it
            // empty, with nothing to show them again until the drag was over.
            if isDraggingItem {
                if wanted && tile.isHidden { tile.isHidden = false }
                continue
            }
            if tile.isHidden == wanted { tile.isHidden = !wanted }
        }
    }

    func refresh() {
        // A folder anywhere in the path may have collapsed or been dissolved.
        // Truncate before anything else, including the deferral below: leaving a
        // dead folder at the top of the path would render an empty grid until
        // the deferred refresh landed.
        if let broken = folderPath.firstIndex(where: { store.state.folders[$0] == nil }) {
            folderPath.removeSubrange(broken...)
        }
        if isPresenting || isPaging || gestureStartOffset != nil {
            Self.layoutLog.notice("refresh: DEFERRED isPresenting=\(self.isPresenting), isPaging=\(self.isPaging), gesture=\(self.gestureStartOffset != nil)")
            pendingRefresh = true; return
        }
        let preserveTiles = preserveTilesOnNextRefresh
        preserveTilesOnNextRefresh = false
        guard isVisible else { rootCache = GridCache(); cardCache = GridCache(); return }
        render(animateReorder: preserveTiles)
        // A rename, alias or folder-membership edit changes what existing tiles
        // draw without changing the item list. Repaint instead of rebuilding.
        if !preserveTiles {
            Probe.note("refresh: repainting \(rootTiles.count + cardTiles.count) tiles via refreshMetadata")
            for tile in rootTiles + cardTiles { tile.refreshMetadata() }
        }
    }

    private func flushPendingRefresh() {
        guard pendingRefresh, !isPresenting, !isPaging, gestureStartOffset == nil else { return }
        pendingRefresh = false; refresh()
    }

    func preferencesChanged() {
        if store.state.preferences.showBadges {
            store.refreshBadges()
            if isVisible { startBadgePolling() }
        } else {
            badgeTimer?.invalidate(); badgeTimer = nil
            store.forgetBadges()
        }
        if isVisible { configureWindow(); render() }
    }

    /// Badges change while the launcher is open -- mail arrives, an update
    /// finishes. The read itself runs off the main thread and only reports back
    /// when something actually differs, so a slow poll costs nothing visible.
    private func startBadgePolling() {
        badgeTimer?.invalidate()
        guard store.state.preferences.showBadges, BadgeReader.isTrusted else { return }
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.refreshBadges() }
        }
        RunLoop.main.add(timer, forMode: .common)
        badgeTimer = timer
    }

    func render(force: Bool = false, animateReorder: Bool = false) {
        renderToken += 1
        let size = root.bounds.size, prefs = store.state.preferences
        guard size.width > 0 else { return }
        wallpaperView.frame = root.bounds; glass.frame = root.bounds; shade.frame = root.bounds
        let top: CGFloat = prefs.windowed ? 30 : max(42, (window.screen?.safeAreaInsets.top ?? 0) + 24)
        search.frame = NSRect(x: (size.width - 280) / 2, y: top, width: 280, height: 30)
        search.isHidden = folder != nil
        folderTitle.isHidden = folder == nil; folderBack.isHidden = folder == nil
        folderTitle.title = folder.map { store.title($0) } ?? ""
        folderTitle.frame = NSRect(x: (size.width - 420) / 2, y: top - 4, width: 420, height: 42)
        folderBack.frame = NSRect(x: max(30, (size.width - 740) / 2), y: top, width: 32, height: 32)
        var availableWidth = min(size.width - (prefs.windowed ? 60 : 110), folder == nil ? 1360 : 840)
        let bottom: CGFloat = prefs.windowed ? 68 : 108
        var gridTop = top + 72
        var gridHeight = max(300, size.height - gridTop - bottom)
        folderPanel.isHidden = folder == nil
        cardScroll.isHidden = folder == nil
        // The level below stays on screen behind the card, dimmed, and must not
        // take the clicks, drags or scrolls that belong to the card or to the
        // background that dismisses it.
        rootScroll.alphaValue = folder == nil ? 1 : Self.backdropAlpha
        rootScroll.isInert = folder != nil
        setBackdropBlur(folder != nil, animated: false)
        if folder != nil {
            // The card is measured from its contents instead of being a fixed
            // box. A fixed box meant a larger folder grid just packed more into
            // the same space; now more rows or columns make the card grow, and
            // the insets below are what keeps the outermost names clear of its
            // edge rather than running into the corner radius.
            let cellWidth = CGFloat(prefs.iconSize) + 96
            let cellHeight = CGFloat(prefs.iconSize) + 70
            let panelWidth = min(size.width - 90, CGFloat(columns) * cellWidth + Self.folderInsetX * 2)
            let panelHeight = min(size.height - 110, CGFloat(rows) * cellHeight + Self.folderInsetTop + Self.folderInsetBottom)
            let panelY = (size.height - panelHeight) / 2
            let newPanelFrame = NSRect(x: (size.width - panelWidth) / 2, y: panelY, width: panelWidth, height: panelHeight)
            // Ground truth for the icon-to-edge gap the user actually measures
            // off a screenshot -- unlike cellWidth/cellHeight above (which the
            // outer render()-rebuild log tracks), this is the literal card
            // frame. Logged unconditionally whenever it moves so a mid-flight
            // collision with the open/close spring shows up even if it does
            // not change any cached size the rest of render() cares about.
            // isAnimating: a CAAnimation is still attached to this layer for
            // the "folder-transition" key -- render() setting a fresh model
            // frame while that key-framed transform is still playing (built
            // from the *old* bounds, see springIn()/centeredScale()) is
            // exactly the kind of collision that would show a stale-looking
            // padding for the remainder of that animation without ever
            // touching gridSize/cellWidth.
            if folder != nil, newPanelFrame != lastLoggedFolderPanelFrame, lastLoggedFolderPanelFrame != .zero {
                let isAnimating = folderPanel.layer?.animation(forKey: "folder-transition") != nil
                Self.layoutLog.notice("render: folderPanel frame \(NSStringFromRect(self.lastLoggedFolderPanelFrame), privacy: .public) -> \(NSStringFromRect(newPanelFrame), privacy: .public), mid-animation=\(isAnimating)")
            }
            lastLoggedFolderPanelFrame = newPanelFrame
            folderPanel.frame = newPanelFrame
            folderTitle.frame = NSRect(x: (size.width - 420) / 2, y: panelY + 24, width: 420, height: 40)
            folderBack.frame = NSRect(x: folderPanel.frame.minX + 26, y: panelY + 28, width: 32, height: 32)
            availableWidth = panelWidth - Self.folderInsetX * 2
            gridTop = panelY + Self.folderInsetTop
            gridHeight = panelHeight - Self.folderInsetTop - Self.folderInsetBottom
        }
        scroll.frame = NSRect(x: (size.width - availableWidth) / 2, y: gridTop, width: availableWidth, height: gridHeight)
        scroll.hasVerticalScroller = vertical
        scroll.pagingHandler = vertical ? nil : { [weak self] in self?.handleScroll($0) }
        let all = Probe.time("    items") { items }
        Probe.time("    pageClamp") { activePage = min(max(0, activePage), pageCount - 1) }
        let slots = Probe.time("    tileSlots") { tileSlots(for: all) }
        let cellWidth = availableWidth / CGFloat(columns)
        let cellHeight = max(80, gridHeight / CGFloat(rows))
        let contentHeight = vertical ? max(gridHeight, ceil(CGFloat(all.count) / CGFloat(columns)) * cellHeight) : gridHeight
        let contentWidth = vertical ? availableWidth : availableWidth * CGFloat(pageCount)
        let gridSize = NSSize(width: contentWidth, height: contentHeight)
        let canReuseTiles = Set(all) == Set(cachedItems) && folder == cachedFolder && prefs == cachedPreferences && gridSize == cachedGridSize
        let rebuild = force || (!canReuseTiles && all != cachedItems) || folder != cachedFolder || prefs != cachedPreferences || gridSize != cachedGridSize
        // Reopening a folder right after launching an app from inside it is a
        // reported repro for the padding/icon-size glitch. That path always
        // reuses whatever cardCache last held (hide() never touches folder,
        // folderPath, or cardCache -- only show() resets folder to nil, for
        // the *root* grid), so if this fires with rebuild=false the existing
        // TileView objects and their .frame values are carried over untouched
        // rather than recomputed. sameOrder specifically catches the case
        // where the item Set matches but the array order does not, which
        // takes the layoutTiles() reuse path (frameForTile() below) instead
        // of either a full rebuild or a true no-op.
        if folder != nil {
            Self.layoutLog.notice("render(folder): rebuild=\(rebuild), canReuseTiles=\(canReuseTiles), sameOrder=\(all == self.cachedItems), sameFolder=\(self.folder == self.cachedFolder), samePrefs=\(prefs == self.cachedPreferences), sameGridSize=\(gridSize == self.cachedGridSize), tileCount=\(self.tiles.count), itemCount=\(all.count)")
        }
        // Always-on, not just under LAUNCHBIT_PROBE: a cellWidth/cellHeight
        // change is exactly what makes an already-open folder's icon size
        // and padding jump (see the icon= calculation below), and it is the
        // one thing a report of "the folder grid jumped after a while" needs
        // a trace of after the fact. Guarded on the cell size specifically,
        // not just gridSize -- gridSize also changes on an ordinary page
        // count change (contentWidth = availableWidth * pageCount), which
        // has nothing to do with this and would otherwise drown it out.
        let cellSize = NSSize(width: cellWidth, height: cellHeight)
        if folder != nil, cellSize != lastLoggedCellSize, lastLoggedCellSize != .zero {
            Self.layoutLog.notice("render: folder cell size changed \(self.lastLoggedCellSize.width, format: .fixed(precision: 1))x\(self.lastLoggedCellSize.height, format: .fixed(precision: 1)) -> \(cellSize.width, format: .fixed(precision: 1))x\(cellSize.height, format: .fixed(precision: 1))")
        }
        if folder != nil { lastLoggedCellSize = cellSize }
        if rebuild {
            Probe.note("    render: rebuilding \(all.count) tiles for \(folder ?? "root")")
            pageAnimationToken += 1; isPaging = false; gestureStartOffset = nil
            scroll.contentView.layer?.removeAllAnimations()
            grid.subviews.forEach { $0.removeFromSuperview() }; tiles.removeAll()
        }
        grid.frame = NSRect(origin: .zero, size: gridSize)
        grid.wantsLayer = true
        if !vertical { setPageOffset(CGFloat(activePage) * availableWidth, animated: false) }
        let icon = min(CGFloat(prefs.iconSize), cellWidth - 32, cellHeight - 40)
        // The two sizes tiles actually paint: the icon itself, and the nine
        // small copies inside a folder's preview. Telling the store now means
        // the flattening happens while nothing is moving rather than inside the
        // first page turn. The geometry here matches TileView.draw.
        let tileIcon = max(40, icon)
        // Only what is on screen, plus the level underneath and everything the
        // folders here would show if they were opened. Flattening all 147
        // discovered apps instead cost 41 MB, most of it for icons that are
        // never drawn in the same breath.
        //
        // A folder tile paints nine of its members, so those count as on screen
        // too -- without them the prune dropped exactly the previews it had just
        // flattened, and they were rebuilt on the next draw.
        var working = Set(all).union(store.state.order)
        for id in working where store.state.folders[id] != nil {
            working.formUnion(store.visibleApps(in: id).prefix(9))
        }
        store.keepRasters(for: working)
        // Flattening every folder's contents ahead of time was tried and taken
        // out again: with most apps filed away it reached 43 MB, and the work it
        // saved is already covered by flushing during the open animation.
        store.prewarmRasters([(all, [tileIcon, tileIcon * 0.215])],
                             scale: window.backingScaleFactor)
        if rebuild {
            for (index, id) in all.enumerated() {
                // Load icons before movement begins, including the next page.
                if store.state.folders[id] != nil {
                    for member in store.visibleApps(in: id).prefix(9) { _ = store.icon(member) }
                } else { _ = store.icon(id) }
                let tile = TileView(id: id, store: store, iconSize: max(40, icon), showsName: prefs.showNames)
                tile.actions = self
                let slot = slots[id] ?? index
                let pageIndex = vertical ? 0 : slot / capacity
                let localIndex = vertical ? slot : slot % capacity
                tile.frame = NSRect(x: CGFloat(pageIndex) * availableWidth + CGFloat(localIndex % columns) * cellWidth, y: CGFloat(localIndex / columns) * cellHeight, width: cellWidth, height: cellHeight)
                grid.addSubview(tile); tiles.append(tile)
            }
            cachedItems = all; cachedFolder = folder; cachedPreferences = prefs; cachedGridSize = gridSize
        } else if all != cachedItems {
            layoutTiles(in: all, animated: animateReorder)
            cachedItems = all
        }
        Probe.time("    updateSelection") { updateSelection() }
        Probe.time("    updatePageDots") { updatePageDots(size: size, bottom: bottom) }
        empty.stringValue = store.isScanning && all.isEmpty ? "正在尋找應用程式⋯" : query.isEmpty ? "這裡還沒有應用程式" : "找不到「\(query)」"
        empty.frame = NSRect(x: 40, y: size.height / 2 - 15, width: size.width - 80, height: 32)
        empty.isHidden = !all.isEmpty
        settingsButton.frame = NSRect(x: size.width - 54, y: size.height - 47, width: 28, height: 28)
        // Tiles that were kept rather than rebuilt may owe a repaint from icons
        // that arrived while this level was not the one on screen.
        Probe.time("    flushStaleTiles") { flushStaleTiles() }
    }

    @objc private func dotClick(_ sender: NSButton) { changePage(to: sender.tag) }

    /// Tearing the dots down and re-creating them was the largest single cost in
    /// a render that changed nothing else -- around 2 ms of a 4 ms render, paid
    /// on every folder open and close. The row only has to be rebuilt when the
    /// number of pages changes.
    private var cachedDotCount = -1
    private func updatePageDots(size: NSSize? = nil, bottom: CGFloat? = nil) {
        let size = size ?? root.bounds.size
        let bottom = bottom ?? (store.state.preferences.windowed ? 68 : 108)
        let count = pageCount
        dots.isHidden = vertical || count <= 1
        let dotWidth = CGFloat(count) * PageDotsView.pitch + PageDotsView.padding * 2
        dots.frame = NSRect(x: (size.width - dotWidth) / 2, y: size.height - bottom + 24, width: dotWidth, height: 24)
        if folder != nil { dots.frame.origin.y = folderPanel.frame.maxY - 36 }
        if count != cachedDotCount {
            cachedDotCount = count
            dots.subviews.filter { $0 is PageDot }.forEach { $0.removeFromSuperview() }
            dots.onSelect = { [weak self] page in self?.changePage(to: page) }
            for index in 0..<count {
                let dot = PageDot(frame: NSRect(x: PageDotsView.padding + CGFloat(index) * PageDotsView.pitch, y: 0, width: PageDotsView.pitch, height: 24))
                dot.tag = index; dot.target = self; dot.action = #selector(dotClick(_:))
                dot.setAccessibilityLabel("第 \(index + 1) 頁，共 \(count) 頁")
                dots.addSubview(dot)
            }
        }
        for case let dot as PageDot in dots.subviews { dot.current = dot.tag == activePage }
    }
    private func changePage(to value: Int, animate: Bool = true, preserveSelection: Bool = false) {
        let value = min(max(0, value), pageCount - 1)
        activePage = value
        if !preserveSelection { selectedID = nil }
        updateSelection()
        for case let dot as PageDot in dots.subviews { dot.current = dot.tag == value }
        flushStaleTiles()
        lastPageChange = Date()
        setPageOffset(CGFloat(value) * scroll.contentSize.width, animated: animate)
    }

    private func updateSelection() {
        for tile in rootTiles + cardTiles { tile.selected = tile.id == selectedID }
    }

    private func tileSlots(for displayOrder: [String]) -> [String: Int] {
        guard usesPersistedPages else {
            return Dictionary(uniqueKeysWithValues: displayOrder.enumerated().map { ($0.element, $0.offset) })
        }
        let normal = PagedLayout.slots(order: store.state.order, visible: items, capacity: capacity)
        guard displayOrder != items else { return normal }
        // During a drag, retain the persisted page gaps while assigning the
        // reordered apps to those slots. This is what lets neighbours move aside
        // without jumping to a different coordinate system.
        var available = items.compactMap { normal[$0] }.sorted()
        var next = (available.last ?? -1) + 1
        while available.count < displayOrder.count { available.append(next); next += 1 }
        return Dictionary(uniqueKeysWithValues: zip(displayOrder, available).map { ($0.0, $0.1) })
    }

    private func frameForTile(at slot: Int) -> NSRect {
        let cellWidth = tiles.first?.frame.width ?? scroll.contentSize.width / CGFloat(columns)
        let cellHeight = tiles.first?.frame.height ?? max(80, scroll.bounds.height / CGFloat(rows))
        let pageWidth = scroll.contentSize.width
        let pageIndex = vertical ? 0 : slot / capacity
        let localIndex = vertical ? slot : slot % capacity
        return NSRect(
            x: CGFloat(pageIndex) * pageWidth + CGFloat(localIndex % columns) * cellWidth,
            y: CGFloat(localIndex / columns) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
    }

    private func layoutTiles(in order: [String], animated: Bool = true) {
        let byID = Dictionary(uniqueKeysWithValues: tiles.map { ($0.id, $0) })
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let slots = tileSlots(for: order)
        let placements: [(TileView, NSRect)] = order.enumerated().compactMap { index, id in
            byID[id].map { ($0, frameForTile(at: slots[id] ?? index)) }
        }
        dragLayoutAnimationToken += 1
        let token = dragLayoutAnimationToken
        guard animated, !reduceMotion else {
            for (tile, destination) in placements { tile.frame = destination }
            return
        }

        // Animate the AppKit frames themselves. Animating CALayer.position here used
        // Core Animation's unflipped coordinates while the grid is flipped, which
        // made tiles travel toward a visually offset row during rapid retargeting.
        // The old pairing -- 0.16 s on a curve that covered 77% of the distance in
        // its first 40 ms -- moved a displaced tile up to 44 px per frame, so
        // neighbours appeared to jump aside rather than make way. Measured over
        // the same drag, this pairing keeps the largest step to about 17 px.
        // (AppKit clamps an animator() timing function to 0...1, so a control
        // point past 1 buys a softer landing but no actual overshoot.)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.26
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.34, 0.78, 0.28, 1.07)
            for (tile, destination) in placements where tile.frame != destination {
                tile.animator().frame = destination
            }
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, token == self.dragLayoutAnimationToken else { return }
                // Snap only the newest requested layout to exact cell boundaries.
                // This prevents interrupted animations from retaining sub-pixel drift.
                for (tile, destination) in placements { tile.frame = destination }
            }
        })
    }

    private func previewDropOnBlank(at point: NSPoint) {
        guard let source = dragSourceID, let base = dragBaseItems, !base.isEmpty,
              point.x >= 0, point.y >= 0, point.x <= grid.bounds.maxX, point.y <= grid.bounds.maxY else { return }
        let cellWidth = scroll.contentSize.width / CGFloat(columns)
        let cellHeight = max(80, scroll.bounds.height / CGFloat(rows))
        let dropPage = vertical ? 0 : Int(point.x / scroll.contentSize.width)
        let localX = vertical ? point.x : point.x.truncatingRemainder(dividingBy: scroll.contentSize.width)
        let slot = max(0, dropPage * capacity + Int(point.y / cellHeight) * columns + Int(localX / cellWidth))
        let rootPoint = root.convert(point, from: grid)
        if dragNewPage && (dropPage >= basePageCount || rootPoint.x > scroll.frame.maxX - Self.dragEdgeWidth) {
            if dragPreviewItems != nil {
                dragPreviewItems = nil
                layoutTiles(in: base)
            }
            return
        }
        var preview = base
        preview.removeAll { $0 == source }
        let slots = tileSlots(for: base)
        if let first = base.filter({ $0 != source && (slots[$0] ?? .max) >= slot }).min(by: { (slots[$0] ?? .max) < (slots[$1] ?? .max) }),
           let index = preview.firstIndex(of: first) {
            preview.insert(source, at: index)
        } else {
            preview.append(source)
        }
        guard preview != dragPreviewItems else { return }
        dragPreviewItems = preview
        layoutTiles(in: preview)
    }

    private var pageAnimationDuration: TimeInterval {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.28
    }

    /// Paging moves the clip view, and that is not an accident of the old code.
    ///
    /// Driving it through NSClipView's animator redraws the document's whole
    /// subtree on every frame -- measured at 415 tile repaints for one swipe --
    /// so it is tempting to hold the viewport still and carry the grid across on
    /// its layer instead, which the compositor does for nothing. Recorded at
    /// 60 fps, that turns out to be unusable: AppKit does not render the part of
    /// the document outside the viewport, so the outgoing page slides away over
    /// an empty card for about 230 ms and the incoming one appears in place with
    /// no motion at all. Committing the scroll first has the mirror problem.
    /// Continuous motion here needs a continuously moving viewport.
    private func setPageOffset(_ offset: CGFloat, animated: Bool) {
        pageAnimationToken += 1
        let token = pageAnimationToken
        let clip = scroll.contentView
        let origin = NSPoint(x: offset, y: 0)
        let duration = pageAnimationDuration
        isPaging = animated && duration > 0 && abs(clip.bounds.origin.x - offset) > 0.5
        store.rasterDripPaused = isPaging
        guard isPaging else {
            clip.scroll(to: origin); scroll.reflectScrolledClipView(clip)
            return
        }
        // Both outgoing and incoming pages stay in the same layer-backed document.
        // AppKit interpolates its viewport; no icon loading or view replacement occurs here.
        // The curve matters as much as the frame rate here: the previous one
        // covered 73% of the page in the first quarter of the duration (up to
        // 128 px in a single frame) and then crawled through the last 1%, which
        // reads as a snap followed by a stall. This one spreads the travel out,
        // roughly halving the largest per-frame step.
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
            clip.animator().setBoundsOrigin(origin)
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, token == self.pageAnimationToken else { return }
                self.isPaging = false
                self.store.rasterDripPaused = false
                self.scroll.reflectScrolledClipView(self.scroll.contentView)
                self.flushPendingRefresh()
            }
        })
    }

    private func pageDrag(_ delta: CGFloat, ended: Bool) {
        guard !vertical else { return }
        settleFolderTransition()
        let now = ProcessInfo.processInfo.systemUptime
        if gestureStartOffset == nil {
            gestureStartOffset = scroll.contentView.bounds.origin.x
            gestureStartPage = activePage
            gestureLastDistance = 0; gestureLastTime = now; gestureVelocity = 0
            flushStaleTiles()
            pageAnimationToken += 1; isPaging = false
            scroll.contentView.layer?.removeAllAnimations()
        }
        let elapsed = now - gestureLastTime
        if elapsed > 0.001 && delta != gestureLastDistance {
            gestureVelocity = (delta - gestureLastDistance) / elapsed
        } else if elapsed > 0.12 { gestureVelocity = 0 }
        gestureLastDistance = delta; gestureLastTime = now
        if ended {
            let target = PageMotion.target(start: gestureStartPage, distance: Double(delta), velocity: Double(gestureVelocity), width: Double(scroll.contentSize.width), count: pageCount)
            gestureStartOffset = nil
            changePage(to: target)
            flushPendingRefresh()
        } else if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let offset = PageMotion.offset(start: Double(gestureStartOffset!), distance: Double(delta), width: Double(scroll.contentSize.width), count: pageCount)
            scroll.contentView.scroll(to: NSPoint(x: offset, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func handleScroll(_ event: NSEvent) {
        guard !vertical, !isDraggingItem, event.momentumPhase.isEmpty else { return }
        settleFolderTransition()
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        if !event.phase.isEmpty {
            if event.phase.contains(.began) { scrollDelta = 0 }
            scrollDelta += delta
            if event.phase.contains(.cancelled) {
                let originPage = gestureStartOffset == nil ? activePage : gestureStartPage
                gestureStartOffset = nil; scrollDelta = 0
                changePage(to: originPage)
            } else if event.phase.contains(.ended) {
                pageDrag(scrollDelta, ended: true); scrollDelta = 0
            } else { pageDrag(scrollDelta, ended: false) }
        } else {
            // A wheel has no gesture phase, so every burst has to stand on its own.
            // What made this feel unresponsive was not the trigger threshold but
            // the lock-out: every event arriving in the 0.38 s after a page turn
            // was thrown away rather than queued. Recording an MX Master showed
            // 299 of 337 events discarded that way during ordinary scrolling, so
            // a continuous scroll kept losing input. Now a pause starts a fresh
            // burst, everything else accumulates, and the only limit is that one
            // page finishes animating before the next one starts.
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastScrollTime > 0.2 { scrollDelta = 0 }
            lastScrollTime = now
            scrollDelta += delta
            let step = event.hasPreciseScrollingDeltas ? wheelStepPoints : wheelStepLines
            if abs(scrollDelta) >= step, Date().timeIntervalSince(lastPageChange) >= pageAnimationDuration {
                changePage(to: activePage + (scrollDelta < 0 ? 1 : -1))
                scrollDelta = 0
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        // Half-typed 注音 is not a search term. Re-rendering on every keystroke
        // of a composition threw the grid away and back for symbols the user
        // never meant to search for; the commit fires this again with the real
        // characters.
        if isComposing { return }
        folder = nil; page = 0; selectedID = items.first
        render()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // AppKit only sends these once composition has committed, but a field
        // editor that still holds marked text would mean the input method is
        // mid-word -- leave it alone in that case too.
        if textView.hasMarkedText() { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) { activateSelection(); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { escape(); return true }
        return false
    }

    /// True while an input method is mid-composition in the search box -- 注音
    /// or pinyin keystrokes that have not been committed to a character yet.
    private var isComposing: Bool {
        (search.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        settleFolderTransition()
        // While an input method is composing, the keyboard belongs to it. This
        // monitor runs ahead of the field editor, so without this the Return
        // that commits a character was read as "launch the selected app" and the
        // launcher opened whatever the grid happened to be highlighting. The
        // arrows, Escape and the number keys pick candidates and cancel
        // composition, so the whole keyboard has to go through, not just Return.
        if isComposing { return false }
        let command = event.modifierFlags.contains(.command)
        if openingSettings {
            if event.keyCode == 53 || (command && event.charactersIgnoringModifiers == ",") {
                onDismissSettings?(); return true
            }
            return false
        }
        if command && event.charactersIgnoringModifiers == "," { settings(); return true }
        if command && event.charactersIgnoringModifiers == "f" { focusSearch(); return true }
        if command && event.charactersIgnoringModifiers == "r" { store.scan(); return true }
        if event.keyCode == 53 { escape(); return true }
        if event.keyCode == 36 || event.keyCode == 76 { activateSelection(); return true }
        if event.keyCode == 116 { changePage(to: activePage - 1); return true }
        if event.keyCode == 121 { changePage(to: activePage + 1); return true }
        if [123, 124, 125, 126].contains(event.keyCode) {
            if command && (event.keyCode == 123 || event.keyCode == 124) {
                changePage(to: activePage + (event.keyCode == 124 ? 1 : -1)); return true
            }
            if !query.isEmpty && (event.keyCode == 123 || event.keyCode == 124) && window.firstResponder is NSTextView { return false }
            let offset = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : event.keyCode == 125 ? columns : -columns
            let all = items
            guard !all.isEmpty else { return true }
            let old = selectedID.flatMap { all.firstIndex(of: $0) }
            let next = old.map { min(all.count - 1, max(0, $0 + offset)) } ?? min(activePage * capacity, all.count - 1)
            selectedID = all[next]
            if !vertical { changePage(to: next / capacity, preserveSelection: true) }
            else { updateSelection() }
            if vertical, let tile = tiles.first(where: { $0.id == selectedID }) { grid.scrollToVisible(tile.frame) }
            return true
        }
        if !command && !event.modifierFlags.contains(.control), let chars = event.characters, !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }), !(window.firstResponder is NSTextView) {
            if folder != nil { folder = nil; render() }
            focusSearch()
            window.firstResponder?.keyDown(with: event)
            return true
        }
        return false
    }

    private func activateSelection() {
        if let id = selectedID ?? items.dropFirst(activePage * capacity).first { activate(id) }
    }
    /// Escape steps back out one layer at a time rather than doing one thing.
    /// With a search running the arrow keys belong to the field editor -- they
    /// move the caret through what was typed -- so there has to be a way out of
    /// the box that does not also throw the results away. The first Escape hands
    /// the keyboard back to the grid with the results still up, and only the
    /// second clears the search.
    private func escape() {
        if folder != nil { closeFolder(); return }
        if !query.isEmpty && window.firstResponder is NSTextView { leaveSearch(); return }
        if !query.isEmpty { search.stringValue = ""; selectedID = nil; page = 0; render(); return }
        hide()
    }

    /// Hands the keyboard back to the grid, leaving the query and its results
    /// alone. Restoring the refusal matters: without it the box takes focus back
    /// the moment anything makes it first responder again.
    private func leaveSearch() {
        window.makeFirstResponder(root)
        search.refusesFirstResponder = true
        if selectedID == nil { selectedID = items.first }
        updateSelection()
    }
    /// `insideFolder` is true for the grid itself, which while a folder is open
    /// lives inside the card.
    /// Gives the search box focus on purpose, lifting the refusal that keeps it
    /// from being focused automatically.
    private func focusSearch() {
        search.refusesFirstResponder = false
        window.makeFirstResponder(search)
    }

    private func blankClick(_ event: NSEvent, insideFolder: Bool) {
        Probe.note("blank click insideFolder \(insideFolder) clickCount \(event.clickCount) folder \(folder ?? "none")")
        // Any new input wins over the current visual transition immediately.
        settleFolderTransition()
        // Empty space inside an open folder's card belongs to the folder. Closing
        // on that meant a folder with a half-empty last row shut itself the
        // moment you clicked one of its gaps.
        if folder != nil && insideFolder { return }
        // Only the first click of a rapid burst does anything. The card opens
        // centred, so the rest of a burst aimed at a folder icon lands out here:
        // gating dismissal alone still let those clicks close the folder again,
        // which is the "it bounces back to the grid" complaint. Gating both keeps
        // a hammered folder open, while a new single click still closes the
        // folder, and the one after that still dismisses Launchbit.
        guard event.clickCount == 1 else { Probe.note("  IGNORED: click burst"); return }
        guard folder == nil else { closeFolder(); return }
        hide()
    }

    func activate(_ id: String) {
        settleFolderTransition()
        if store.state.folders[id] != nil {
            // A second click on a folder that is already open would otherwise
            // rebuild the grid and replay the zoom from the start.
            guard folderPath.last != id else { return }
            let fromRoot = folder == nil
            Probe.note("activate folder \(id)")
            Probe.time("  openFolder") { openFolder(id); folderPage = 0; search.stringValue = ""; selectedID = nil }
            Probe.time("  render") { render() }
            Probe.time("  firstResponder") { window.makeFirstResponder(grid) }
            Probe.time("  animateOpen") { animateFolderOpen(fromRoot: fromRoot) }
        } else if let app = store.apps[id] {
            hide(deactivate: false, launching: id)
            let delay = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.path), configuration: configuration) { _, error in
                    if let error { DispatchQueue.main.async { self?.onError?("無法開啟 \(app.name)：\(error.localizedDescription)") } }
                }
            }
        }
    }


    /// Navigates to `id`, keeping `folderPath` a genuine root-to-leaf chain.
    /// Appending blindly would let the same folder appear twice -- reopening the
    /// current folder produced a path like [outer, outer], which then reported
    /// the wrong depth and could not be backed out of properly.
    private func openFolder(_ id: String) {
        if store.state.parent(of: id) == folderPath.last {
            folderPath.append(id)
            return
        }
        var path = [id]
        var current = id
        while let owner = store.state.parent(of: current), !path.contains(owner) {
            path.insert(owner, at: 0)
            current = owner
        }
        folderPath = path
    }

    @objc func closeFolder() {
        guard folder != nil else { return }
        settleFolderTransition()
        let outgoingCard = folderPanel.frame
        let hadFolder = folder != nil
        if !folderPath.isEmpty { folderPath.removeLast() }
        folderPage = 0; selectedID = nil
        Probe.note("closeFolder")
        Probe.time("  render") { render() }
        Probe.time("  firstResponder") { window.makeFirstResponder(folder == nil ? root : grid) }
        // Stepping from one folder up into its parent is still a folder view, so
        // only the last step out plays the closing animation; the rest reuse the
        // opening one so the levels read as going back up the stack.
        if hadFolder { animateFolderClose(card: outgoingCard) }
    }

    private static let folderCurve = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
    /// The card grows a little and fades in; closing is the same move reversed.
    /// Nothing waits on either: every click calls settleFolderTransition()
    /// first, so a hammered folder still responds on the frame it is clicked.
    private static let folderOpenDuration: CFTimeInterval = 0.36
    private static let folderCloseDuration: CFTimeInterval = 0.24
    private static let folderFadeDuration: CFTimeInterval = 0.17

    /// The card and the apps inside it scale together -- they have to, or the
    /// gap between the apps and the card's edge would move independently, which
    /// is the drift this used to have. That also means the travel here IS the
    /// padding swing: the card starting at 0.88 dragged the 46 pt inner padding
    /// down to 40 and back, and the 18% overshoot then pushed it past 47 before
    /// settling. Read as one block that is exactly the "the padding suddenly
    /// grows" people notice. The move it wants to be is a small grow and a fade,
    /// so the travel is short and the spring is damped nearly flat -- what is
    /// left of the overshoot is under a tenth of a point of padding.
    private static let folderOpenScale: CGFloat = 0.94
    private static let folderNestedOpenScale: CGFloat = 0.97
    /// nonisolated because the spring sampler below is a pure function and is
    /// not bound to the main actor.
    nonisolated private static let folderOpenDamping: CGFloat = 0.72

    /// Scaling a layer about its centre. AppKit keeps a backing layer's anchor
    /// point in the corner, so a plain `transform.scale` slides the card across
    /// the screen as it grows; each step carries its own centring translation
    /// instead.
    private static func centeredScale(_ scale: CGFloat, _ size: CGSize) -> CATransform3D {
        var transform = CATransform3DMakeTranslation(size.width * (1 - scale) / 2, size.height * (1 - scale) / 2, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return transform
    }

    /// A damped spring, sampled into keyframes. CASpringAnimation would cover a
    /// plain scalar, but the centring above means every step is a whole matrix,
    /// so the curve is evaluated here: the standard underdamped response, which
    /// at this damping overshoots by under 4% of the distance travelled and then
    /// settles -- enough to keep the arrival from reading as a hard stop,
    /// without the card visibly springing past its own edges.
    private static func springScales(from start: CGFloat, to end: CGFloat,
                                     damping: CGFloat = folderOpenDamping, frequency: CGFloat = 3.1,
                                     duration: CFTimeInterval) -> [CGFloat] {
        let steps = 48
        let omega = 2 * .pi * frequency
        let damped = omega * (1 - damping * damping).squareRoot()
        return (0...steps).map { step in
            guard step < steps else { return end }
            let t = CGFloat(step) / CGFloat(steps) * CGFloat(duration)
            let envelope = exp(-damping * omega * t) * (cos(damped * t) + (damping * omega / damped) * sin(damped * t))
            return end - (end - start) * envelope
        }
    }

    private static func springFrames(from start: CGFloat, to end: CGFloat, size: CGSize,
                                     damping: CGFloat = folderOpenDamping, frequency: CGFloat = 3.1,
                                     duration: CFTimeInterval) -> [NSValue] {
        springScales(from: start, to: end, damping: damping, frequency: frequency, duration: duration)
            .map { NSValue(caTransform3D: centeredScale($0, size)) }
    }

    /// A corner radius and a border width are layer properties, so a transform
    /// scales what they draw: at 0.86 the card's 32 pt corners came in at 27.5
    /// and its hairline at 0.86 px, and the overshoot pushed both the other way
    /// again. The outline breathing in and out is the twitch. Dividing the two
    /// through by the same spring keeps what lands on screen constant.
    private func counterScale(_ layer: CALayer, _ scales: [CGFloat], duration: CFTimeInterval) {
        for (key, value) in [("cornerRadius", layer.cornerRadius), ("borderWidth", layer.borderWidth)]
        where value > 0 {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = scales.map { value / max($0, 0.01) }
            animation.calculationMode = .cubic
            animation.duration = duration
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: "counter-" + key)
        }
    }

    private func clearCounterScale(_ layer: CALayer?) {
        layer?.removeAnimation(forKey: "counter-cornerRadius")
        layer?.removeAnimation(forKey: "counter-borderWidth")
    }

    /// The size the card was actually showing when a new click cut its animation
    /// short. Removing an animation snaps the layer back to its model value, so
    /// without this a folder closed 100 ms into its opening bounce would jump to
    /// full size and only then squash away. nil means nothing was interrupted.
    private var interruptedCardScale: CGFloat?

    private func springIn(_ view: NSView, from: CGFloat, delay: CFTimeInterval = 0) -> CAAnimation {
        let animation = CAKeyframeAnimation(keyPath: "transform")
        let scales = Self.springScales(from: from, to: 1, duration: Self.folderOpenDuration)
        if let layer = view.layer { counterScale(layer, scales, duration: Self.folderOpenDuration) }
        animation.values = scales.map { NSValue(caTransform3D: Self.centeredScale($0, view.bounds.size)) }
        animation.calculationMode = .cubic
        animation.duration = Self.folderOpenDuration
        animation.beginTime = delay
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }

    /// Closing is the opening read backwards: the card eases out a fraction and
    /// then fades away as it shrinks. The puff used to reach 1.035 and the drop
    /// used to go to 0.88, which pumped the inner padding by about 7 pt on the
    /// way out -- the same complaint as the opening, in reverse. Both ends are
    /// pulled in so the fade carries the exit instead.
    private func squashOut(_ view: NSView, from start: CGFloat) -> CAAnimation {
        let animation = CAKeyframeAnimation(keyPath: "transform")
        let scales: [CGFloat] = [start, min(1.012, start + 0.02), 0.95]
        if let layer = view.layer {
            clearCounterScale(layer)
            // The counterweights have to be interpolated exactly like the
            // transform they cancel -- same key times, same per-segment easing,
            // same calculation mode -- or the two curves part company between
            // keyframes and the outline drifts anyway.
            for (key, value) in [("cornerRadius", layer.cornerRadius), ("borderWidth", layer.borderWidth)]
            where value > 0 {
                let counter = CAKeyframeAnimation(keyPath: key)
                counter.values = scales.map { value / max($0, 0.01) }
                counter.keyTimes = [0, 0.3, 1]
                counter.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
                counter.calculationMode = .cubic
                counter.duration = Self.folderCloseDuration
                counter.fillMode = .forwards; counter.isRemovedOnCompletion = false
                layer.add(counter, forKey: "counter-" + key)
            }
        }
        animation.values = scales.map { NSValue(caTransform3D: Self.centeredScale($0, view.bounds.size)) }
        animation.keyTimes = [0, 0.3, 1]
        animation.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
        animation.calculationMode = .cubic
        animation.duration = Self.folderCloseDuration
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        return animation
    }

    /// Opacity never bounces. Carrying a fade on the spring made the card blink
    /// as the overshoot drove it past full; it rides its own short ease instead.
    private func folderFade(_ from: CGFloat, _ to: CGFloat, duration: CFTimeInterval? = nil, delay: CFTimeInterval = 0) -> CAAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from; animation.toValue = to
        animation.duration = duration ?? Self.folderFadeDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animation.beginTime = delay
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }


    /// How far the level below is dimmed while a folder card is over it, and
    /// how much it is blurred. The grid behind the card is a live view now, so
    /// its app names stayed perfectly legible right up to the card's edge, where
    /// the card sliced them in half -- which reads as a folder whose text is
    /// spilling out of it. Softening the level below puts it unmistakably
    /// behind, the way Launchpad does.
    static let backdropAlpha: CGFloat = 0.34
    static let backdropBlur: CGFloat = 9

    /// The space between the card's edge and the apps inside it.
    static let folderInsetX: CGFloat = 46
    static let folderInsetTop: CGFloat = 88
    static let folderInsetBottom: CGFloat = 74

    /// `nil` filters let the layer composite untouched; a zero-radius blur still
    /// routes it through Core Image, so the filter is removed rather than zeroed.
    private func setBackdropBlur(_ active: Bool, animated: Bool) {
        guard let layer = rootScroll.layer else { return }
        layer.removeAnimation(forKey: "backdrop-blur")
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        func ramp(_ from: CGFloat, _ to: CGFloat, _ duration: CFTimeInterval) {
            let animation = CABasicAnimation(keyPath: "filters.backdrop.inputRadius")
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: "backdrop-blur")
        }
        // Ramping the radius back to zero needs the filter attached for the
        // length of the animation, and render() has already taken it off by the
        // time the closing animation starts -- so put it back and let the
        // resting pass at the end of the transition remove it for good.
        guard active || (animated && !reduced) else { layer.filters = nil; return }
        guard let blur = CIFilter(name: "CIGaussianBlur") else { layer.filters = nil; return }
        blur.setValue(active ? Self.backdropBlur : 0, forKey: kCIInputRadiusKey)
        blur.name = "backdrop"
        layer.filters = [blur]
        guard animated, !reduced else { return }
        if active { ramp(0, Self.backdropBlur, Self.folderOpenDuration) }
        else { ramp(Self.backdropBlur, 0, Self.folderCloseDuration) }
    }

    private func animateFolderOpen(fromRoot: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let token = beginFolderTransition()
        folderPanel.layer?.removeAnimation(forKey: "folder-transition")
        // Stepping into a nested folder keeps the same card on screen, so it
        // starts closer still to full size -- there is no arrival to sell, only
        // a change of contents.
        let opening = interruptedCardScale ?? (fromRoot ? Self.folderOpenScale : Self.folderNestedOpenScale)
        // hasLaunchScale/launchScaleM11: whether a leftover "launch-scale"
        // animation (from hide(launching:)'s cardScroll zoom-out, see
        // animateLaunchSurface()) is still attached at this exact moment,
        // and what scale it is currently presenting. If this is non-nil and
        // != 1.0 here, it will resurface once this call's own
        // "folder-transition" animation finishes and is removed -- that is
        // the mechanism this whole investigation has been chasing.
        let launchScaleAnim = cardScroll.layer?.animation(forKey: "launch-scale") != nil
        let launchScaleM11 = cardScroll.layer?.presentation()?.transform.m11
        Self.layoutLog.notice("animateFolderOpen: token=\(token), fromRoot=\(fromRoot), opening=\(opening, format: .fixed(precision: 3)), interrupted=\(self.interruptedCardScale != nil), frame=\(NSStringFromRect(self.folderPanel.frame), privacy: .public), hasLaunchScale=\(launchScaleAnim), launchScaleM11=\(launchScaleM11 ?? -1, format: .fixed(precision: 4))")
        let rise = springIn(folderPanel, from: opening)
        folderPanel.layer?.add(group(rise, folderFade(0.1, 1)), forKey: "folder-transition")
        cardScroll.layer?.removeAnimation(forKey: "folder-transition")
        // The grid must ride the card's scale exactly. It is a sibling view, not
        // a child, so any difference between the two -- a head start, a lag --
        // shows up as the gap between the apps and the card's edge opening up
        // mid-flight and then closing again as they converge. At the overshoot
        // that was about 17 pt of padding appearing and disappearing. Only the
        // fade is still staggered; opacity costs no geometry.
        cardScroll.layer?.add(group(springIn(cardScroll, from: opening),
                                    folderFade(0, 1, delay: 0.035)), forKey: "folder-transition")
        for view in [folderTitle, folderBack, dots] as [NSView] where !view.isHidden {
            view.layer?.removeAnimation(forKey: "folder-transition")
            view.layer?.add(group(folderFade(0, 1, delay: 0.06)), forKey: "folder-transition")
        }
        // The level below dims but never scales. Scaling the background by even
        // 1.5% made the wallpaper and app grid visibly jump when the card
        // appeared. render() has already set its resting alpha, so the animation
        // only has to carry it down from fully opaque -- and only when that is
        // where it started. Opening a folder from inside another one leaves the
        // root grid already dimmed, and re-running this would flash it back to
        // full brightness first.
        if fromRoot {
            rootScroll.layer?.removeAnimation(forKey: "folder-transition")
            rootScroll.layer?.add(group(folderFade(1, Self.backdropAlpha, duration: 0.26)), forKey: "folder-transition")
            setBackdropBlur(true, animated: true)
        }
        // The card's travel is on the render server from here, so the main
        // thread is free for the length of the animation. Spend it flattening
        // this folder's icons, which is the work the first page turn would
        // otherwise have to do while it is trying to scroll.
        // Capped at the length of the animation. The card's travel is not
        // waiting on the main thread, and the alternative is leaving the
        // remainder for the first page turn -- which is, unlike this, a
        // main-thread animation that the user watches stutter.
        Probe.time("    flushRasters") { store.flushRasters(within: Self.folderOpenDuration) }
        finishFolderTransition(token, after: Self.folderOpenSettle)
    }

    private func animateFolderClose(card: NSRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let token = beginFolderTransition()
        // The revealed level stays at its final coordinates; only its opacity
        // changes while the outgoing card shrinks away. Going from one folder up
        // into its parent reveals a card rather than the root grid, so the level
        // that brightens is whichever one render() has just put back.
        scroll.layer?.removeAnimation(forKey: "folder-transition")
        scroll.layer?.add(group(folderFade(folder == nil ? Self.backdropAlpha : 0.45, scroll.alphaValue,
                                            duration: Self.folderCloseDuration)), forKey: "folder-transition")
        if folder == nil { setBackdropBlur(false, animated: true) }
        // Animate the real card and its real tiles rather than a picture of
        // them. Snapshotting meant rendering the view over the card's rect on
        // every close -- about 19 ms of synchronous drawing -- and because a
        // corner radius is a layer property that drawRect never produces, the
        // picture came out square, which is the hard-edged block that flashed at
        // the corners. render() has just hidden the card, so put it back for the
        // length of the animation.
        folderPanel.isHidden = false
        folderPanel.frame = card
        folderPanel.layer?.removeAnimation(forKey: "folder-transition")
        let closing = interruptedCardScale ?? 1
        folderPanel.layer?.add(group(squashOut(folderPanel, from: closing), folderFade(1, 0, duration: 0.2, delay: 0.05)), forKey: "folder-transition")
        if folder == nil {
            cardScroll.isHidden = false
            cardScroll.layer?.removeAnimation(forKey: "folder-transition")
            cardScroll.layer?.add(group(squashOut(cardScroll, from: closing), folderFade(1, 0, duration: 0.18, delay: 0.04)), forKey: "folder-transition")
        }
        finishFolderTransition(token, after: Self.folderCloseSettle)
    }

    private func beginFolderTransition() -> Int {
        folderTransitionToken += 1
        return folderTransitionToken
    }


    /// A new click settles the previous target immediately and starts a fresh
    /// transition. This keeps rapid open/close clicks responsive without leaving
    /// stale Core Animation snapshots over the live controls.
    private func settleFolderTransition() {
        // Read where the card is before the animation is torn off it.
        if let layer = folderPanel.layer, layer.animation(forKey: "folder-transition") != nil,
           !folderPanel.isHidden, let shown = layer.presentation()?.transform.m11, abs(shown - 1) > 0.01 {
            interruptedCardScale = shown
            Self.layoutLog.notice("settleFolderTransition: interrupted an in-flight animation at scale=\(shown, format: .fixed(precision: 3))")
        } else {
            interruptedCardScale = nil
        }
        folderTransitionToken += 1
        folderTransitionCleanupWorkItem?.cancel()
        folderTransitionCleanupWorkItem = nil
        for view in [folderPanel, cardScroll, rootScroll, folderTitle, folderBack, dots] as [NSView] {
            view.layer?.removeAnimation(forKey: "folder-transition")
            clearCounterScale(view.layer)
        }
        // Cancelling the cleanup leaves whatever the interrupted animation had
        // un-hidden on screen, so restore the resting state here as well.
        folderPanel.isHidden = folder == nil
        cardScroll.isHidden = folder == nil
        rootScroll.alphaValue = folder == nil ? 1 : Self.backdropAlpha
        setBackdropBlur(folder != nil, animated: false)
    }

    private func finishFolderTransition(_ token: Int, after duration: CFTimeInterval) {
        folderTransitionCleanupWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, token == self.folderTransitionToken else { return }
            Probe.note("transition cleanup")
            for view in [self.folderPanel, self.cardScroll, self.rootScroll, self.folderTitle,
                         self.folderBack, self.dots] as [NSView] {
                view.layer?.removeAnimation(forKey: "folder-transition")
                self.clearCounterScale(view.layer)
            }
            // The card and its grid were un-hidden to animate away; put them back
            // to whatever the current level calls for. The backdrop's blur is
            // held on through the close so it can ramp down, and comes off here.
            self.folderPanel.isHidden = self.folder == nil
            self.cardScroll.isHidden = self.folder == nil
            self.setBackdropBlur(self.folder != nil, animated: false)
        }
        folderTransitionCleanupWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// Runs the motion and the fade side by side. Members carry their own delay
    /// as an offset inside this group, so the group has to outlast the last one
    /// to finish or it clips them.
    private func group(_ animations: CAAnimation...) -> CAAnimation {
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = animations.map { $0.beginTime + $0.duration }.max() ?? 0
        group.fillMode = .both
        group.isRemovedOnCompletion = false
        return group
    }

    /// How long the layers stay animated, so the cleanup that strips them does
    /// not land while one is still running.
    private static let folderOpenSettle: CFTimeInterval = folderOpenDuration + 0.08
    private static let folderCloseSettle: CFTimeInterval = folderCloseDuration + 0.06

    @objc private func renameOpenFolder() { if let folder { rename(folder) } }
    @objc func settings() {
        guard !openingSettings else { return }
        settleFolderTransition()
        openingSettings = true; onSettings?()
    }

    func settingsDidClose() {
        openingSettings = false
        if isVisible { window.makeKeyAndOrderFront(nil); window.makeFirstResponder(root) }
    }

    func contextMenu(_ id: String) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("開啟 \(store.title(id))") { [weak self] in self?.activate(id) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("重新命名⋯") { [weak self] in self?.rename(id) })
        // Folders can be filed inside other folders now, so this applies to both
        // -- minus anything inside the folder being moved, which would detach it
        // from the grid entirely.
        let blocked = store.state.subtree(of: id)
        let moveMenu = NSMenu()
        for (key, value) in store.state.folders.sorted(by: { $0.value.name < $1.value.name })
        where !blocked.contains(key) && !value.apps.contains(id) {
            moveMenu.addItem(ActionMenuItem(value.name) { [weak self] in self?.store.change { _ = $0.group(id, onto: key) } })
        }
        if !moveMenu.items.isEmpty {
            let move = NSMenuItem(title: "移至資料夾", action: nil, keyEquivalent: ""); move.submenu = moveMenu; menu.addItem(move)
        }
        if store.state.parent(of: id) != nil {
            menu.addItem(ActionMenuItem("移出資料夾") { [weak self] in self?.store.change { $0.promote(id) } })
        }
        if store.state.folders[id] != nil {
            menu.addItem(ActionMenuItem("解散資料夾") { [weak self] in self?.store.change { $0.dissolve(id) } })
        } else {
            menu.addItem(ActionMenuItem("建立資料夾⋯") { [weak self] in self?.createFolder(with: id) })
            menu.addItem(ActionMenuItem("在 Finder 顯示") { [weak self] in
                guard let self, let app = self.store.apps[id] else { return }
                self.hide(deactivate: false); NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.path)])
            })
            menu.addItem(ActionMenuItem("隱藏 App") { [weak self] in self?.store.change { $0.hidden.insert(id) } })
            if let path = store.apps[id]?.path, !path.hasPrefix("/System/") {
                menu.addItem(.separator())
                menu.addItem(ActionMenuItem("將 App 移到垃圾桶⋯") { [weak self] in self?.trash(id) })
            }
        }
        return menu
    }

    func backgroundMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("Launchbit 設定⋯", key: ",") { [weak self] in self?.settings() })
        menu.addItem(ActionMenuItem("重新掃描應用程式", key: "r") { [weak self] in self?.store.scan() })
        menu.addItem(ActionMenuItem("按名稱排序") { [weak self] in
            guard let self else { return }
            let order = self.store.state.order.sorted { self.store.title($0).localizedStandardCompare(self.store.title($1)) == .orderedAscending }
            self.store.change { $0.order = order }
        })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("結束 Launchbit", key: "q") { NSApp.terminate(nil) })
        return menu
    }

    private func rename(_ id: String) {
        let alert = NSAlert(); alert.messageText = "重新命名"; alert.informativeText = "只變更 Launchbit 顯示的名稱。"
        let field = NSTextField(string: store.title(id)); field.frame = NSRect(x: 0, y: 0, width: 280, height: 26)
        alert.accessoryView = field; alert.addButton(withTitle: "儲存"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard response == .alertFirstButtonReturn, !name.isEmpty else { return }
            self?.store.change {
                if $0.folders[id] != nil { $0.folders[id]!.name = name }
                else { $0.aliases[id] = name }
            }
        }
    }

    private func createFolder(with id: String) {
        // Pair with something at the same level, so making a folder inside a
        // folder does not silently drag the app back out to the root.
        let siblings = store.state.parent(of: id).map { store.visibleApps(in: $0) } ?? store.state.order
        let candidates = siblings.filter { $0 != id && store.apps[$0] != nil && !store.state.hidden.contains($0) }
        guard !candidates.isEmpty else { return }
        let alert = NSAlert(); alert.messageText = "建立資料夾"
        alert.informativeText = "將「\(store.title(id))」與下列 App 放入同一個資料夾。"
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 72))
        let name = NSTextField(string: "資料夾"); name.frame = NSRect(x: 0, y: 42, width: 300, height: 26)
        name.setAccessibilityLabel("資料夾名稱")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        popup.addItems(withTitles: candidates.map { store.title($0) })
        popup.setAccessibilityLabel("另一個 App")
        view.addSubview(name); view.addSubview(popup); alert.accessoryView = view
        alert.addButton(withTitle: "建立"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, popup.indexOfSelectedItem >= 0 else { return }
            let target = candidates[popup.indexOfSelectedItem]
            let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            self.store.change {
                if let folder = $0.group(id, onto: target), !title.isEmpty { $0.folders[folder]?.name = title }
            }
        }
    }

    private func trash(_ id: String) {
        guard let app = store.apps[id], !app.path.hasPrefix("/System/") else { return }
        let alert = NSAlert(); alert.messageText = "將「\(store.title(id))」移到垃圾桶？"
        alert.informativeText = "會移動 \(app.path)。\n不會刪除你的文件、設定或其他支援檔案；可從垃圾桶復原。"
        alert.alertStyle = .warning; alert.addButton(withTitle: "移到垃圾桶"); alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: app.path), resultingItemURL: nil)
                self.store.change { $0.removeApp(id) }; self.store.scan()
            } catch { self.onError?(error.localizedDescription) }
        }
    }

    func drop(_ source: String, onto target: String, group: Bool, after: Bool) {
        guard query.isEmpty, store.apps[source] != nil || store.state.folders[source] != nil else { return }
        selectedID = nil
        dropCommitted = true
        discardDragNewPage(rendering: true)
        if group {
            animateIntoFolder(source: source, target: target)
            return
        }
        preserveTilesOnNextRefresh = true
        store.change { state in
            if after {
                let list = state.folders.first(where: { $0.value.apps.contains(target) })?.value.apps ?? state.order
                if let index = list.firstIndex(of: target), index + 1 < list.count {
                    state.move(source, before: list[index + 1])
                } else if let key = state.folders.first(where: { $0.value.apps.contains(target) })?.key,
                          !state.subtree(of: source).contains(key) {
                    state.detach(source); state.folders[key]?.apps.append(source); state.collapseFolders()
                } else { state.move(source, before: nil) }
            } else { state.move(source, before: target) }
        }
    }

    func previewDrop(_ source: String, around target: String, after: Bool) {
        guard query.isEmpty, let base = dragBaseItems, dragSourceID == source else { return }
        // An app carried up out of a folder is not among this level's items yet,
        // and DragLayout.preview hands the list back untouched for a source it
        // cannot find -- so nothing made room for it. Seeding it at the end gives
        // the preview something to move; layoutTiles() has no tile for it and
        // skips it, which leaves exactly the gap.
        let items = base.contains(source) ? base : base + [source]
        let preview = DragLayout.preview(items: items, source: source, around: target, after: after)
        guard preview != dragPreviewItems else { return }
        dragPreviewItems = preview
        layoutTiles(in: preview)
    }

    func cancelDropPreview() {
        guard let base = dragBaseItems, dragPreviewItems != nil else { return }
        dragPreviewItems = nil
        layoutTiles(in: base)
    }

    private func animateIntoFolder(source: String, target: String) {
        dropAnimationInProgress = true
        cancelDropPreview()
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            var destinationFolder: String?
            self.store.change { destinationFolder = $0.group(source, onto: target) }
            self.dropAnimationInProgress = false
            self.tiles.first(where: { $0.id == source })?.setDragSourceAppearance(false)
            self.clearDragState()
            if let destinationFolder { self.animateFolderArrival(destinationFolder) }
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let targetTile = tiles.first(where: { $0.id == target }) else {
            finish()
            return
        }

        let start = targetTile.convert(targetTile.iconRect, to: grid).insetBy(dx: targetTile.iconSize * 0.08, dy: targetTile.iconSize * 0.08)
        let overlay = NSImageView(frame: start)
        overlay.image = store.icon(source)
        overlay.imageScaling = .scaleProportionallyUpOrDown
        overlay.alphaValue = 0.92
        overlay.wantsLayer = true
        grid.addSubview(overlay, positioned: .above, relativeTo: nil)

        if let layer = targetTile.layer {
            let pulse = CAKeyframeAnimation(keyPath: "transform")
            func centered(_ scale: CGFloat) -> NSValue {
                var transform = CATransform3DMakeTranslation(targetTile.bounds.midX * (1 - scale), targetTile.bounds.midY * (1 - scale), 0)
                transform = CATransform3DScale(transform, scale, scale, 1)
                return NSValue(caTransform3D: transform)
            }
            pulse.values = [centered(1), centered(0.88), centered(1.06), centered(1)]
            pulse.keyTimes = [0, 0.35, 0.72, 1]
            pulse.duration = 0.24
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(pulse, forKey: "folder-accept")
        }

        let destination = NSRect(x: start.midX - start.width * 0.10, y: start.midY - start.height * 0.10,
                                 width: start.width * 0.20, height: start.height * 0.20)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.74, 0.28, 1)
            overlay.animator().frame = destination
            overlay.animator().alphaValue = 0
        }, completionHandler: {
            DispatchQueue.main.async {
                overlay.removeFromSuperview()
                finish()
            }
        })
    }

    private func animateFolderArrival(_ id: String) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let tile = tiles.first(where: { $0.id == id }), let layer = tile.layer else { return }
        func centered(_ scale: CGFloat) -> NSValue {
            var transform = CATransform3DMakeTranslation(tile.bounds.midX * (1 - scale), tile.bounds.midY * (1 - scale), 0)
            transform = CATransform3DScale(transform, scale, scale, 1)
            return NSValue(caTransform3D: transform)
        }
        let pop = CAKeyframeAnimation(keyPath: "transform")
        pop.values = [centered(0.72), centered(1.08), centered(1)]
        pop.keyTimes = [0, 0.7, 1]
        pop.duration = 0.25
        pop.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(pop, forKey: "folder-arrival")
    }

    private func dropOnBlank(_ source: String, point: NSPoint) -> Bool {
        guard query.isEmpty, store.apps[source] != nil || store.state.folders[source] != nil else { return false }
        dropCommitted = true
        let all = items
        let cellWidth = scroll.contentSize.width / CGFloat(columns)
        let cellHeight = scroll.bounds.height / CGFloat(rows)
        let dropPage = vertical ? 0 : Int(point.x / scroll.contentSize.width)
        let localX = vertical ? point.x : point.x.truncatingRemainder(dividingBy: scroll.contentSize.width)
        let localSlot = max(0, Int(point.y / cellHeight) * columns + Int(localX / cellWidth))
        let slot = dropPage * capacity + localSlot
        let rootPoint = root.convert(point, from: grid)
        if dragNewPage && usesPersistedPages && (dropPage >= basePageCount || rootPoint.x > scroll.frame.maxX - Self.dragEdgeWidth) {
            let destinationPage = basePageCount
            dragNewPage = false
            page = destinationPage
            preserveTilesOnNextRefresh = false
            store.change { $0.moveToNewPage(source) }
        } else {
            discardDragNewPage(rendering: false)
            let slots = tileSlots(for: all)
            // Limit blank-space placement to the page under the pointer. The old
            // global search could select the first app on the following page,
            // while an open folder treated blank space as "add to this folder"
            // and never changed the member's position at all.
            let candidates = all.filter {
                guard $0 != source, let candidateSlot = slots[$0] else { return false }
                return vertical || candidateSlot / capacity == dropPage
            }.sorted { (slots[$0] ?? .max) < (slots[$1] ?? .max) }
            if let target = candidates.first(where: { (slots[$0] ?? .max) >= slot }) {
                drop(source, onto: target, group: false, after: false)
            } else if let target = candidates.last {
                drop(source, onto: target, group: false, after: true)
            } else if folder != nil {
                // A page cannot normally contain only the dragged member, but
                // retain it in its current folder if a sparse imported layout
                // produces that case.
                preserveTilesOnNextRefresh = true
                store.change { state in
                    guard let folder = self.folder,
                          !state.subtree(of: source).contains(folder) else { return }
                    state.detach(source)
                    state.folders[folder]?.apps.append(source)
                    state.collapseFolders()
                }
            } else {
                preserveTilesOnNextRefresh = true
                store.change { $0.move(source, before: nil) }
            }
        }
        return true
    }

    func dragDidBegin(_ id: String) {
        Self.layoutLog.notice("dragDidBegin: id=\(id, privacy: .public), folder=\(self.folder ?? "nil", privacy: .public), page=\(self.activePage), tiles=\(self.tiles.count), isPaging=\(self.isPaging)")
        settleFolderTransition()
        isDraggingItem = true
        scrollDelta = 0
        dragSourceID = id
        dragBaseItems = items
        dragPreviewItems = nil
        dropCommitted = false
        guard let tile = tiles.first(where: { $0.id == id }) else { return }
        let iconFrame = tile.convert(tile.iconRect, to: root)
        let image: NSImage
        if store.state.folders[id] != nil,
           let bitmap = tile.bitmapImageRepForCachingDisplay(in: tile.iconRect) {
            tile.cacheDisplay(in: tile.iconRect, to: bitmap)
            image = NSImage(size: tile.iconRect.size)
            image.addRepresentation(bitmap)
        } else {
            image = store.icon(id)
        }
        let overlay = BackdropImageView(frame: iconFrame)
        overlay.image = image
        overlay.imageScaling = .scaleProportionallyUpOrDown
        overlay.alphaValue = 0.96
        overlay.wantsLayer = true
        overlay.layer?.shadowColor = NSColor.black.cgColor
        overlay.layer?.shadowOpacity = 0.28
        overlay.layer?.shadowRadius = 12
        overlay.layer?.shadowOffset = CGSize(width: 0, height: -4)
        root.addSubview(overlay, positioned: .above, relativeTo: nil)
        dragOverlay = overlay
        tile.setDragSourceAppearance(true)
    }

    func dragMoved(_ id: String, to windowPoint: NSPoint) {
        guard isDraggingItem, dragSourceID == id else { return }
        let rootPoint = root.convert(windowPoint, from: nil)
        if let overlay = dragOverlay {
            overlay.frame.origin = NSPoint(x: rootPoint.x - overlay.frame.width / 2,
                                           y: rootPoint.y - overlay.frame.height / 2)
        }
        trackDragEdge(rootPoint)
        dragLastWindowPoint = windowPoint
        if dragLeftFolderMidDrag { dragMovesAfterLeaving += 1 }
        updateFolderExitDwell(rootPoint)

        guard scroll.frame.contains(rootPoint) else {
            clearCustomDropTarget()
            cancelDropPreview()
            return
        }
        let gridPoint = dragGridPoint(for: rootPoint)
        if let target = tiles.first(where: { $0.id != id && $0.frame.contains(gridPoint) }) {
            updateCustomDropTarget(source: id, target: target, windowPoint: windowPoint)
        } else {
            clearCustomDropTarget()
            previewDropOnBlank(at: gridPoint)
        }
    }

    func dragDidEnd(_ id: String, at windowPoint: NSPoint) {
        // isDraggingItem: the release can now arrive twice (the tile's own
        // mouseUp and mouseUpMonitor); the first one clears it, the second must
        // not drop the same app again.
        guard isDraggingItem, dragSourceID == id else {
            Self.layoutLog.notice("dragDidEnd: IGNORED, dragSourceID=\(self.dragSourceID ?? "nil", privacy: .public) != id=\(id, privacy: .public)")
            return
        }
        cancelFolderExitDwell()
        let rootPoint = root.convert(windowPoint, from: nil)
        let viewport = scroll.frame
        let pagingEdgeDrop = edgeDirection != 0
            && rootPoint.y >= viewport.minY - 56 && rootPoint.y <= viewport.maxY + 56
        let insideGrid = viewport.contains(rootPoint) || pagingEdgeDrop
        // Releasing just beyond a horizontal edge belongs to the page we have
        // turned to, not to the canvas outside the folder. Clamp only for hit
        // testing; leaving through the top or bottom still promotes the app.
        let effectiveRootPoint = pagingEdgeDrop ? NSPoint(
            x: min(max(rootPoint.x, viewport.minX + 1), viewport.maxX - 1),
            y: min(max(rootPoint.y, viewport.minY + 1), viewport.maxY - 1)
        ) : rootPoint
        let gridPoint = dragGridPoint(for: effectiveRootPoint)
        let target = insideGrid
            ? tiles.first(where: { $0.id != id && $0.frame.contains(gridPoint) }) : nil
        let group = target.map { $0.id == dragHoverTarget && dragHoverGroupReady } ?? false
        let after = target.map { $0.convert(windowPoint, from: nil).x > $0.bounds.midX } ?? false

        dragOverlay?.removeFromSuperview()
        dragOverlay = nil
        clearCustomDropTarget()
        tiles.first(where: { $0.id == id })?.setDragSourceAppearance(false)
        isDraggingItem = false
        stopEdgePaging()
        let branch = target != nil ? "onto \(target!.id)" : insideGrid ? "blank" : "outer canvas"
        Self.layoutLog.notice("dragDidEnd: id=\(id, privacy: .public), folder=\(self.folder ?? "nil", privacy: .public), point=\(NSStringFromPoint(rootPoint), privacy: .public), viewport=\(NSStringFromRect(viewport), privacy: .public), insideGrid=\(insideGrid), edgeDirection=\(self.edgeDirection), branch=\(branch, privacy: .public), isPaging=\(self.isPaging), leftFolder=\(self.dragLeftFolderMidDrag), movesAfterLeaving=\(self.dragMovesAfterLeaving), viaMonitor=\(self.dragMovesViaMonitor), groupReady=\(group)")

        if let target {
            drop(id, onto: target.id, group: group, after: after)
        } else if insideGrid {
            _ = dropOnBlank(id, point: gridPoint)
        } else {
            _ = dropOnOuterCanvas(id, point: rootPoint)
        }

        guard !dropAnimationInProgress else { return }
        if !dropCommitted, let base = dragBaseItems { layoutTiles(in: base) }
        clearDragState()
    }

    /// Core Animation can still be presenting the outgoing page when mouse-up
    /// arrives. Coordinate conversion would then hit that old page even though
    /// `activePage` and the dots already show the destination. Anchor the drag
    /// to the logical page so the visual turn and persisted placement agree.
    private func dragGridPoint(for rootPoint: NSPoint) -> NSPoint {
        var point = grid.convert(rootPoint, from: root)
        guard !vertical else { return point }
        point.x = CGFloat(activePage) * scroll.contentSize.width + (rootPoint.x - scroll.frame.minX)
        return point
    }

    private func updateCustomDropTarget(source: String, target: TileView, windowPoint: NSPoint) {
        let local = target.convert(windowPoint, from: nil)
        let canGroup = target.iconRect.insetBy(dx: target.iconSize * 0.18, dy: target.iconSize * 0.18).contains(local)
            && store.state.folders[source] == nil
            && (store.state.order.contains(target.id) || store.state.folders[target.id] != nil)
        if canGroup {
            guard dragHoverTarget != target.id || !dragHoverGroupingCandidate else { return }
            clearCustomDropTarget()
            cancelDropPreview()
            dragHoverTarget = target.id
            dragHoverGroupingCandidate = true
            let timer = Timer(timeInterval: 0.20, repeats: false) { [weak self, weak target] _ in
                MainActor.assumeIsolated {
                    guard let self, let target, self.isDraggingItem,
                          self.dragHoverTarget == target.id else { return }
                    self.dragHoverGroupReady = true
                    target.setGroupTarget(true)
                }
            }
            dragHoverTimer = timer
            // A held mouse runs AppKit's event-tracking loop. Common mode keeps
            // this dwell active until the user releases the dragged app.
            RunLoop.main.add(timer, forMode: .common)
        } else {
            clearCustomDropTarget()
            previewDrop(source, around: target.id, after: local.x > target.bounds.midX)
        }
    }

    /// Dragging an app out of an open folder used to need the mouse released
    /// first: only then did the launcher step back up a level, and only after
    /// that could the app be picked up again and carried to another folder.
    /// Holding it outside the card for `folderExitDwell` now does the stepping up
    /// itself, with the button still down, so the app can go straight on to the
    /// level underneath -- onto another folder, or into a gap in the grid.
    private func updateFolderExitDwell(_ rootPoint: NSPoint) {
        guard isDraggingItem, folder != nil, !folderPanel.frame.contains(rootPoint) else {
            cancelFolderExitDwell()
            return
        }
        guard folderExitTimer == nil else { return }
        let timer = Timer(timeInterval: Self.folderExitDwell, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.leaveFolderWhileDragging() }
        }
        folderExitTimer = timer
        // A held mouse runs AppKit's event-tracking loop; only common mode keeps
        // this running while the button stays down.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelFolderExitDwell() {
        folderExitTimer?.invalidate()
        folderExitTimer = nil
    }

    private func leaveFolderWhileDragging() {
        folderExitTimer = nil
        guard isDraggingItem, folder != nil, let id = dragSourceID else { return }
        Self.layoutLog.notice("dragging out: leaving folder=\(self.folder ?? "nil", privacy: .public) with id=\(id, privacy: .public)")
        // The dimmed source tile belongs to the level being left. Left at 28%
        // opacity it would still be dim when this folder's card is reused as-is
        // the next time it opens.
        tiles.first(where: { $0.id == id })?.setDragSourceAppearance(false)
        clearCustomDropTarget()
        cancelDropPreview()
        stopEdgePaging()
        dragLeftFolderMidDrag = true
        dragMovesAfterLeaving = 0
        dragMovesViaMonitor = 0
        closeFolder()
        // The drag now belongs to the level above: positions are previewed and
        // restored against its items, not the folder's. The app itself is still
        // inside the folder until it is dropped.
        dragBaseItems = items
        dragPreviewItems = nil
        dropCommitted = false
        // Hit-test at the pointer straight away instead of waiting for the next
        // movement, so a folder under it starts to react at once.
        dragMoved(id, to: dragLastWindowPoint)
    }

    private func clearCustomDropTarget() {
        dragHoverTimer?.invalidate()
        dragHoverTimer = nil
        if let id = dragHoverTarget { tiles.first(where: { $0.id == id })?.setGroupTarget(false) }
        dragHoverTarget = nil
        dragHoverGroupReady = false
        dragHoverGroupingCandidate = false
    }

    private func dropOnOuterCanvas(_ id: String, point: NSPoint) -> Bool {
        guard store.apps[id] != nil || store.state.folders[id] != nil else { return false }
        if dragNewPage, usesPersistedPages,
           (activePage >= basePageCount || point.x > scroll.frame.maxX - Self.dragEdgeWidth) {
            let destinationPage = basePageCount
            dropCommitted = true
            dragNewPage = false
            page = destinationPage
            preserveTilesOnNextRefresh = false
            store.change { $0.moveToNewPage(id) }
            return true
        }
        let leftAFolder = folder != nil
        dropCommitted = true
        discardDragNewPage(rendering: false)
        preserveTilesOnNextRefresh = true
        Self.layoutLog.notice("dropOnOuterCanvas: id=\(id, privacy: .public), leftAFolder=\(leftAFolder), folderPath=\(self.folderPath.count), parentOfSource=\(self.store.state.parent(of: id) ?? "nil", privacy: .public)")
        if leftAFolder {
            // Move the visible level before the synchronous refresh so the app
            // immediately appears outside the folder where it was released.
            if !folderPath.isEmpty { folderPath.removeLast() }
            store.change { $0.promote(id) }
            Self.layoutLog.notice("dropOnOuterCanvas: promoted, folderPath=\(self.folderPath.count), parentOfSource=\(self.store.state.parent(of: id) ?? "nil", privacy: .public), pendingRefresh=\(self.pendingRefresh)")
        } else {
            store.change { $0.move(id, before: nil) }
        }
        if leftAFolder, let index = items.firstIndex(of: id) {
            selectedID = id
            changePage(to: index / max(1, capacity), preserveSelection: true)
        }
        return true
    }

    private func finishInterruptedDrag() {
        isDraggingItem = false
        stopEdgePaging()
        tiles.first(where: { $0.id == dragSourceID })?.setDragSourceAppearance(false)
        dragOverlay?.removeFromSuperview()
        dragOverlay = nil
        clearCustomDropTarget()
        let cancelledVirtualPage = dragNewPage && !dropCommitted
        if cancelledVirtualPage { discardDragNewPage(rendering: true) }
        else if !dropCommitted, let base = dragBaseItems { layoutTiles(in: base) }
        clearDragState()
    }

    /// The dimmed source tile lives in whichever level the drag began in, and
    /// carrying an app up out of a folder switches `tiles` to the other level
    /// mid-drag. Restoring only the tile found by id in the current level left
    /// the original one at 28% opacity, and it came back as the dropped app
    /// inside the destination folder. Clear both levels.
    private func restoreAllTileOpacity() {
        for tile in rootTiles + cardTiles {
            if tile.alphaValue != 1 { tile.setDragSourceAppearance(false) }
            tile.endDrag()
        }
    }

    private func clearDragState() {
        restoreAllTileOpacity()
        cancelFolderExitDwell()
        dragLeftFolderMidDrag = false
        dragMovesAfterLeaving = 0
        dragMovesViaMonitor = 0
        dragNewPage = false
        dragSourceID = nil
        dragBaseItems = nil
        dragPreviewItems = nil
        dropCommitted = false
    }
    private static let dragEdgeWidth: CGFloat = 92
    private static let dragImmediateEdgeWidth: CGFloat = 18
    private func trackDragEdge(_ point: NSPoint) {
        guard isDraggingItem, !vertical else { return }
        // A folder grid is much narrower than the full-screen window. Its own
        // visible edges are the paging targets, matching Launchpad behaviour.
        let viewport = scroll.frame
        let verticallyNearViewport = point.y >= viewport.minY - 56 && point.y <= viewport.maxY + 56
        let direction = verticallyNearViewport ? DragPaging.direction(
            x: Double(point.x),
            visibleMinX: Double(viewport.minX),
            visibleMaxX: Double(viewport.maxX),
            edgeWidth: Double(min(Self.dragEdgeWidth, max(48, viewport.width * 0.09)))
        ) : 0
        let immediateDirection = DragPaging.direction(
            x: Double(point.x),
            visibleMinX: Double(viewport.minX),
            visibleMaxX: Double(viewport.maxX),
            edgeWidth: Double(Self.dragImmediateEdgeWidth)
        )
        if direction != edgeDirection {
            stopEdgePaging()
            edgeDirection = direction
            immediateEdgeTurned = false
            guard direction != 0 else { return }
            let timer = Timer(timeInterval: 0.42, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.performDragEdgePageTurn()
                }
            }
            edgeTimer = timer
            // Default-mode timers pause during mouse tracking, which made edge
            // paging never fire while the app was actually being held.
            RunLoop.main.add(timer, forMode: .common)
        }

        // The pointer normally enters the wider dwell zone first. Do not return
        // early merely because its direction is unchanged when it later reaches
        // this outer strip.
        if immediateDirection == direction, direction != 0, !immediateEdgeTurned {
            immediateEdgeTurned = true
            performDragEdgePageTurn()
        }
    }

    private func performDragEdgePageTurn() {
        guard isDraggingItem, edgeDirection != 0 else { return }
        clearCustomDropTarget()
        cancelDropPreview()
        if edgeDirection > 0, usesPersistedPages,
           activePage == basePageCount - 1, !dragNewPage {
            presentDragNewPage()
            return
        }
        let destination = activePage + edgeDirection
        guard destination >= 0, destination < pageCount else { return }
        changePage(to: destination, preserveSelection: true)
    }

    /// Adds a temporary empty page without rebuilding the tile views currently
    /// participating in AppKit's drag session. Dropping there persists a page
    /// break; cancelling simply shrinks the document back.
    private func presentDragNewPage() {
        guard isDraggingItem, usesPersistedPages, !dragNewPage else { return }
        dragNewPage = true
        var frame = grid.frame
        frame.size.width = scroll.contentSize.width * CGFloat(pageCount)
        grid.frame = frame
        updatePageDots()
        changePage(to: basePageCount)
    }

    private func discardDragNewPage(rendering: Bool) {
        guard dragNewPage else { return }
        dragNewPage = false
        activePage = min(activePage, basePageCount - 1)
        if rendering, isVisible { render() }
    }
    private func stopEdgePaging() {
        edgeTimer?.invalidate()
        edgeTimer = nil
        edgeDirection = 0
        immediateEdgeTurned = false
    }
    /// Hands the search box a field editor with macOS's text services disabled;
    /// the flags on the NSSearchField itself do not reach the shared editor.
    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        guard client as AnyObject? === search else { return nil }
        // init(frame:) builds the whole text system; the designated
        // init(frame:textContainer:) with a nil container leaves the editor with
        // no layout manager, which silently swallows every keystroke.
        if plainFieldEditor == nil { plainFieldEditor = PlainFieldEditor(frame: .zero) }
        return plainFieldEditor
    }

    /// A second, independent path into render() that the screen-parameters
    /// suppression above does not touch: configureWindow() itself calls
    /// window.setFrame(screen.frame, ...) in borderless mode, and the system
    /// can also move/resize a borderless floating window on its own when a
    /// display reconfigures (sleep/wake, a Space change) -- neither goes
    /// through NSApplication.didChangeScreenParametersNotification. In
    /// windowed mode a resize is the user dragging the edge and must always
    /// be honoured immediately, so only borderless mode is ever suppressed.
    func windowDidResize(_ notification: Notification) {
        guard isVisible else { return }
        let frame = window.frame
        if !store.state.preferences.windowed, CACurrentMediaTime() < suppressScreenRelayoutUntil {
            Self.layoutLog.notice("windowDidResize: suppressed, frame=\(frame.width, format: .fixed(precision: 1))x\(frame.height, format: .fixed(precision: 1))")
            return
        }
        Self.layoutLog.notice("windowDidResize: relayout ran, frame=\(frame.width, format: .fixed(precision: 1))x\(frame.height, format: .fixed(precision: 1)), windowed=\(self.store.state.preferences.windowed), folder=\(self.folder ?? "nil", privacy: .public)")
        render()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
    func windowDidResignKey(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, !self.window.isKeyWindow, self.window.attachedSheet == nil,
                  !self.isDraggingItem, !self.openingSettings, !self.store.state.preferences.windowed else { return }
            // Losing key focus only means "the user went elsewhere" when the new
            // key window belongs to another app -- in which case this process has
            // none. A window of our own taking focus (macOS parks a UIKit-hosted
            // text-input host next to any focused text field, and it can take key)
            // must not dismiss the launcher out from under the user.
            if let key = NSApp.keyWindow, key !== self.window {
                return
            }
            self.hide(deactivate: false)
        }
    }
}
