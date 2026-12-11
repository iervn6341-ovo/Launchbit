import AppKit

let launchbitDragType = NSPasteboard.PasteboardType("local.launchbit.launcher.item")

// Decorative surfaces must not consume blank-area page gestures.
final class BackdropView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
final class BackdropImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
final class BackdropEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class ActionMenuItem: NSMenuItem {
    private let actionBlock: () -> Void
    init(_ title: String, key: String = "", action: @escaping () -> Void) {
        actionBlock = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func invoke() { actionBlock() }
}

@MainActor
protocol TileActions: AnyObject {
    func activate(_ id: String)
    func contextMenu(_ id: String) -> NSMenu
    func drop(_ source: String, onto target: String, group: Bool, after: Bool)
    func previewDrop(_ source: String, around target: String, after: Bool)
    func cancelDropPreview()
    func dragDidBegin(_ id: String)
    func dragMoved(_ id: String, to windowPoint: NSPoint)
    func dragDidEnd(_ id: String, at windowPoint: NSPoint)
}

final class TileView: NSView {
    let id: String
    let store: LauncherStore
    weak var actions: TileActions?
    static var drawCount = 0
    /// Probe only: how many times each tile has repainted, so a burst can be
    /// traced to the tiles involved rather than guessed at from a total.
    static var drawLog: [String: Int] = [:]
    var iconSize: CGFloat
    var showsName: Bool
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    /// Set when an icon this tile draws arrived while the tile was off the
    /// current page. Redrawing an off-screen tile still costs a full backing
    /// store paint, so the repaint waits until the page scrolls into reach.
    var iconsAreStale = false
    private var dragging = false
    private var passesDragThrough = false
    private var mouseStart = NSPoint.zero
    private var groupReady = false
    private var dropAfter = false
    private var groupTimer: Timer?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        passesDragThrough ? nil : super.hitTest(point)
    }

    init(id: String, store: LauncherStore, iconSize: CGFloat, showsName: Bool) {
        self.id = id; self.store = store; self.iconSize = iconSize; self.showsName = showsName
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        registerForDraggedTypes([launchbitDragType])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(store.title(id))
        setAccessibilityHelp(store.state.folders[id] == nil ? "開啟應用程式。拖曳以排序；停留在另一個圖示上以建立資料夾。" : "開啟資料夾")
        toolTip = store.title(id)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The display this tile is painted on, so a cached icon is rasterised at
    /// the pixel count actually used. Falls back to the main screen while the
    /// tile is not in a window yet.
    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    var iconRect: NSRect {
        NSRect(x: (bounds.width - iconSize) / 2, y: max(5, (bounds.height - iconSize - (showsName ? 30 : 0)) / 2), width: iconSize, height: iconSize)
    }

    /// The name label's frame when shown -- the icon is narrower than this
    /// (iconSize vs. up to 1.9x that), so the two rects sit one above the
    /// other with different widths. Shared with draw(_:), which draws the
    /// title in exactly this rect.
    var nameLabelRect: NSRect {
        let width = min(bounds.width - 6, max(iconSize * 1.9, 118))
        return NSRect(x: (bounds.width - width) / 2, y: iconRect.maxY + 7, width: width, height: 20)
    }

    /// What actually counts as hitting this tile for a click: the icon itself
    /// (its rounded-corner box, exactly -- no padding around it) or the name
    /// label underneath it when shown. The rest of the cell -- cellWidth/
    /// cellHeight are `iconSize + 96`/`+ 70` in LauncherController.render()
    /// -- is spacing that keeps neighbouring tiles apart. It reads as blank
    /// canvas, but a tile's frame fills its whole cell, so without this a
    /// click there still landed on the tile underneath and opened it.
    ///
    /// Deliberately two separate contains() checks rather than
    /// `iconRect.union(nameLabelRect)`: union() returns the bounding box of
    /// both rects, not their combined footprint, and the label is wider than
    /// the icon -- so a unioned rect stretched hit-testing out to the label's
    /// full width even at the icon's own (narrower) height. That let a click
    /// well to the side of the icon -- past the edge of the highlight
    /// draw(_:) paints around it -- still open it, which is the "選取框右邊
    /// 一點點一樣可以點開" complaint.
    func hitRect(contains point: NSPoint) -> Bool {
        iconRect.contains(point) || (showsName && nameLabelRect.contains(point))
    }

    /// True when any of `ids` is drawn by this tile, directly or as one of the
    /// nine members previewed inside a folder.
    func dependsOnIcon(in ids: Set<String>) -> Bool {
        if ids.contains(id) { return true }
        guard store.state.folders[id] != nil else { return false }
        // A folder draws nine previews but totals every badge beneath it, so a
        // change anywhere inside it still changes what this tile shows.
        let members = store.visibleApps(in: id)
        return members.prefix(9).contains { ids.contains($0) }
            || (store.state.preferences.showBadges && members.contains { ids.contains($0) })
    }

    /// Picks up a rename, alias or folder-membership change without rebuilding
    /// the tile. Cheaper than tearing the grid down and re-creating every view.
    func refreshMetadata() {
        let title = store.title(id)
        setAccessibilityLabel(title)
        toolTip = title
        iconsAreStale = false
        needsDisplay = true
    }

    private static let iconShadow: NSShadow = {
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 6; shadow.shadowOffset = NSSize(width: 0, height: -2)
        return shadow
    }()
    private static let nameAttributes: [NSAttributedString.Key: Any] = {
        let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byTruncatingTail
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.7)
        shadow.shadowBlurRadius = 3; shadow.shadowOffset = NSSize(width: 0, height: -1)
        return [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white,
                .paragraphStyle: style, .shadow: shadow]
    }()

    override func draw(_ dirtyRect: NSRect) {
        TileView.drawCount += 1
        if Probe.enabled { TileView.drawLog[id, default: 0] += 1 }
        let rect = iconRect
        if selected || groupReady {
            NSColor.white.withAlphaComponent(groupReady ? 0.26 : selected ? 0.19 : 0.065).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: -9, dy: -9), xRadius: 23, yRadius: 23).fill()
            if selected || groupReady {
                NSColor.white.withAlphaComponent(0.5).setStroke()
                let outline = NSBezierPath(roundedRect: rect.insetBy(dx: -9, dy: -9), xRadius: 23, yRadius: 23)
                outline.lineWidth = 1; outline.stroke()
            }
        }
        NSGraphicsContext.saveGraphicsState()
        Self.iconShadow.set()
        if store.state.folders[id] != nil {
            NSColor.white.withAlphaComponent(0.24).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: iconSize * 0.23, yRadius: iconSize * 0.23).fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.white.withAlphaComponent(0.28).setStroke()
            NSBezierPath(roundedRect: rect.insetBy(dx: 2.5, dy: 2.5), xRadius: iconSize * 0.23, yRadius: iconSize * 0.23).stroke()
            let small = iconSize * 0.215, gap = iconSize * 0.052, inset = (iconSize - small * 3 - gap * 2) / 2
            for (index, member) in store.visibleApps(in: id).prefix(9).enumerated() {
                let box = NSRect(x: rect.minX + inset + CGFloat(index % 3) * (small + gap), y: rect.minY + inset + CGFloat(index / 3) * (small + gap), width: small, height: small)
                if store.state.folders[member] != nil {
                    // A folder inside a folder has no icon of its own; show a tile
                    // so the nesting is visible in the preview.
                    NSColor.white.withAlphaComponent(0.38).setFill()
                    NSBezierPath(roundedRect: box, xRadius: small * 0.26, yRadius: small * 0.26).fill()
                    NSColor.white.withAlphaComponent(0.55).setStroke()
                    let outline = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: small * 0.26, yRadius: small * 0.26)
                    outline.lineWidth = 1; outline.stroke()
                } else {
                    drawIcon(member, in: box, fraction: 1)
                }
            }
        } else {
            drawIcon(id, in: rect, fraction: dragging ? 0.45 : 1)
            NSGraphicsContext.restoreGraphicsState()
        }
        if let badge = store.badge(id) { drawBadge(badge, over: rect) }
        if showsName {
            // The label used to span the whole cell, so two long names in
            // neighbouring columns ended up a few points apart and the grid read
            // as crowded. Tying the label to the icon keeps a visible gap
            // between them at any cell width.
            // The floor matters at the smallest icon sizes, where 1.9x would
            // leave barely a word visible.
            (store.title(id) as NSString).draw(in: nameLabelRect, withAttributes: Self.nameAttributes)
        }
    }

    /// Prefers the flattened copy, which is already at the exact pixel size and
    /// so needs no resampling. Until it exists the original is drawn, which is
    /// what the tile did before there was a cache at all -- same picture, just
    /// the slower way of getting it.
    private func drawIcon(_ id: String, in box: NSRect, fraction: CGFloat) {
        if let flat = store.flatIcon(id, points: box.width, scale: backingScale) {
            flat.draw(in: box, from: .zero, operation: .sourceOver, fraction: fraction,
                      respectFlipped: true, hints: [.interpolation: NSImageInterpolation.none])
        } else {
            store.icon(id).draw(in: box, from: .zero, operation: .sourceOver, fraction: fraction,
                                respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        }
    }

    /// The macOS badge: a red capsule overhanging the icon's top-right corner.
    /// This view is flipped, so the icon's top edge is `minY`.
    private func drawBadge(_ text: String, over rect: NSRect) {
        let height = max(18, iconSize * 0.32)
        let font = NSFont.systemFont(ofSize: height * 0.56, weight: .semibold)
        let style = NSMutableParagraphStyle(); style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: style]
        let measured = (text as NSString).size(withAttributes: attributes)
        let width = max(height, measured.width + height * 0.6)
        // The badge overhangs the icon's corner, but drawing is clipped to the
        // tile: at large icon sizes the icon nearly fills its cell and the
        // overhang fell outside, which cut the badge off with a flat edge.
        var box = NSRect(x: rect.maxX - width + height * 0.3, y: rect.minY - height * 0.3, width: width, height: height)
        box.origin.x = max(1, min(box.minX, bounds.width - width - 1))
        box.origin.y = max(1, box.minY)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 3; shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: box, xRadius: height / 2, yRadius: height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        // A hairline keeps the badge legible on a red or dark icon.
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let ring = NSBezierPath(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: height / 2, yRadius: height / 2)
        ring.lineWidth = 1.5; ring.stroke()
        let textBox = NSRect(x: box.minX, y: box.midY - measured.height / 2, width: box.width, height: measured.height)
        (text as NSString).draw(in: textBox, withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        Probe.note("tile down \(store.title(id)) clickCount \(event.clickCount)")
        mouseStart = convert(event.locationInWindow, from: nil); dragging = false
    }
    override func mouseUp(with event: NSEvent) {
        Probe.note("tile up \(store.title(id)) clickCount \(event.clickCount) dragging \(dragging)")
        if dragging { actions?.dragDidEnd(id, at: event.locationInWindow) }
        // Opening a folder replaces the grid before the rest of a rapid
        // double/triple-click arrives. Do not let that same physical click burst
        // activate whichever app has just appeared at the old coordinate.
        else if event.clickCount == 1, hitRect(contains: convert(event.locationInWindow, from: nil)) { actions?.activate(id) }
        else { Probe.note("  IGNORED: clickCount \(event.clickCount)") }
        dragging = false; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !dragging {
            guard hypot(point.x - mouseStart.x, point.y - mouseStart.y) > 5 else { return }
            Probe.note("tile drag begins \(store.title(id)) after \(Int(hypot(point.x - mouseStart.x, point.y - mouseStart.y))) pt")
            dragging = true; needsDisplay = true
            actions?.dragDidBegin(id)
        }
        actions?.dragMoved(id, to: event.locationInWindow)
    }
    override func rightMouseDown(with event: NSEvent) {
        if let menu = actions?.contextMenu(id) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }
    override func accessibilityPerformPress() -> Bool { actions?.activate(id); return true }

    /// `dragging` is what draws the icon at 45%. A tile whose card was hidden
    /// mid-drag never gets its own mouseUp, so the controller has to clear it.
    func endDrag() {
        guard dragging else { return }
        dragging = false
        needsDisplay = true
    }

    func setDragSourceAppearance(_ active: Bool) {
        passesDragThrough = false
        alphaValue = active ? 0.28 : 1
    }

    func setGroupTarget(_ active: Bool) {
        guard groupReady != active else { return }
        groupReady = active
        needsDisplay = true
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }
    private func updateDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let source = sender.draggingPasteboard.string(forType: launchbitDragType), source != id,
              store.apps[source] != nil || store.state.folders[source] != nil else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        dropAfter = point.x > bounds.midX
        let canGroup = iconRect.insetBy(dx: iconSize * 0.18, dy: iconSize * 0.18).contains(point)
            && store.state.folders[source] == nil
            && (store.state.order.contains(id) || store.state.folders[id] != nil)
        if canGroup && groupTimer == nil && !groupReady {
            actions?.cancelDropPreview()
            let timer = Timer(timeInterval: 0.20, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.groupReady = true; self?.needsDisplay = true }
            }
            groupTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !canGroup {
            groupTimer?.invalidate(); groupTimer = nil; groupReady = false
            actions?.previewDrop(source, around: id, after: dropAfter)
        }
        needsDisplay = true
        return .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearDrop() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let source = sender.draggingPasteboard.string(forType: launchbitDragType), source != id else { clearDrop(); return false }
        let group = groupReady, after = dropAfter
        clearDrop()
        actions?.drop(source, onto: id, group: group, after: after)
        return true
    }
    private func clearDrop() {
        groupTimer?.invalidate(); groupTimer = nil; groupReady = false; needsDisplay = true
    }
}

final class CanvasView: NSView {
    var onBlank: ((NSEvent) -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    var onPageDrag: ((CGFloat, Bool) -> Void)?
    var onDrop: ((String, NSPoint) -> Bool)?
    var onDragLocation: ((NSPoint) -> Void)?
    var makeMenu: (() -> NSMenu)?
    private var start = NSPoint.zero
    private var moved = false
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([launchbitDragType]) }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { start = event.locationInWindow; moved = false }
    override func mouseDragged(with event: NSEvent) {
        let delta = event.locationInWindow.x - start.x
        if abs(delta) > 6 { moved = true; onPageDrag?(delta, false) }
    }
    override func mouseUp(with event: NSEvent) {
        if moved { onPageDrag?(event.locationInWindow.x - start.x, true) } else { onBlank?(event) }
    }
    override func scrollWheel(with event: NSEvent) { if let onScroll { onScroll(event) } else { super.scrollWheel(with: event) } }
    override func magnify(with event: NSEvent) { if event.magnification > 0.15 { onBlank?(event) } }
    override func rightMouseDown(with event: NSEvent) {
        if let menu = makeMenu?() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 3 { onPageDrag?(200, true) }
        if event.buttonNumber == 4 { onPageDrag?(-200, true) }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .move }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        onDragLocation?(convert(sender.draggingLocation, from: nil)); return .move
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let id = sender.draggingPasteboard.string(forType: launchbitDragType) else { return false }
        return onDrop?(id, convert(sender.draggingLocation, from: nil)) ?? false
    }
}

final class LauncherScrollView: NSScrollView {
    var pagingHandler: ((NSEvent) -> Void)?
    /// The level behind an open folder card stays on screen, dimmed, but must
    /// not take clicks, drags or scrolls: those belong to the card, or to the
    /// background that dismisses it.
    var isInert = false
    override func hitTest(_ point: NSPoint) -> NSView? { isInert ? nil : super.hitTest(point) }
    override func scrollWheel(with event: NSEvent) {
        if let pagingHandler { pagingHandler(event) } else { super.scrollWheel(with: event) }
    }
}

/// The launcher's filter box must not pick up macOS's text services. Setting the
/// flags on the NSSearchField is not enough because completion and substitutions
/// live on the window's shared field editor. This editor disables those services
/// and exposes no contextual text-services menu.
final class PlainFieldEditor: NSTextView {
    /// Both initialisers must configure. `init(frame:)` is the one to construct
    /// with: it builds the layout manager and text container, whereas the
    /// designated initialiser with a nil container leaves the editor without a
    /// text system, which silently swallows every keystroke.
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }
    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configure() {
        isFieldEditor = true
        isAutomaticTextCompletionEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        usesFindPanel = false
        smartInsertDeleteEnabled = false
        isRichText = false
        importsGraphics = false
    }

    /// Search input is literal and never completed from external sources.
    override func complete(_ sender: Any?) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
}

final class LauncherWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class PageDot: NSButton {
    var current = false { didSet { if current != oldValue { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        (current ? NSColor.white : NSColor.white.withAlphaComponent(0.3)).setFill()
        NSBezierPath(ovalIn: NSRect(x: bounds.midX - 3.5, y: bounds.midY - 3.5, width: 7, height: 7)).fill()
    }
}

/// The page indicator: dots on a small glass capsule. A press or drag anywhere
/// on it picks the nearest page, so the selection can be scrubbed across pages
/// the way the system segmented control is. Each dot stays an NSButton so its
/// accessibility label and press action keep working.
final class PageDotsView: NSView {
    static let padding: CGFloat = 10
    static let pitch: CGFloat = 22
    var onSelect: ((Int) -> Void)?
    private let backdrop: NSView = {
        if #available(macOS 26.0, *) {
            return NSGlassEffectView()
        }
        let fallback = NSVisualEffectView()
        fallback.material = .hudWindow
        fallback.blendingMode = .withinWindow
        fallback.state = .active
        fallback.wantsLayer = true
        return fallback
    }()
    private var lastIndex: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(backdrop, positioned: .below, relativeTo: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        let radius = bounds.height / 2
        if #available(macOS 26.0, *), let glass = backdrop as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            backdrop.layer?.cornerRadius = radius
            backdrop.layer?.masksToBounds = true
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    private func index(at event: NSEvent) -> Int? {
        let dotCount = subviews.filter { $0 is PageDot }.count
        guard dotCount > 0 else { return nil }
        let x = convert(event.locationInWindow, from: nil).x - Self.padding
        return min(max(0, Int(floor(x / Self.pitch))), dotCount - 1)
    }
    private func select(_ event: NSEvent) {
        guard let index = index(at: event), index != lastIndex else { return }
        lastIndex = index
        onSelect?(index)
    }
    override func mouseDown(with event: NSEvent) { lastIndex = nil; select(event) }
    override func mouseDragged(with event: NSEvent) { select(event) }
    override func mouseUp(with event: NSEvent) { lastIndex = nil }
}
