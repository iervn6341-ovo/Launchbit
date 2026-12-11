import AppKit
import ServiceManagement
import UniformTypeIdentifiers

final class ActionButton: NSButton {
    var block: (() -> Void)?
    init(_ title: String, action: @escaping () -> Void) {
        block = action
        super.init(frame: .zero)
        self.title = title; bezelStyle = .rounded; target = self; self.action = #selector(invoke)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func invoke() { block?() }
}

final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

final class SettingsOverlayView: NSView {
    let panel = NSVisualEffectView()
    var onDismiss: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        panel.material = .hudWindow; panel.blendingMode = .withinWindow; panel.state = .active
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.wantsLayer = true; panel.layer?.cornerRadius = 24
        panel.layer?.borderWidth = 1; panel.layer?.borderColor = NSColor.white.withAlphaComponent(0.17).cgColor
        panel.layer?.shadowColor = NSColor.black.cgColor; panel.layer?.shadowOpacity = 0.42
        panel.layer?.shadowRadius = 28; panel.layer?.shadowOffset = NSSize(width: 0, height: -8)
        addSubview(panel)
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel("Launchbit 設定")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let width = min(640, max(520, bounds.width - 48))
        // Tall enough that the appearance tab -- the longest one, at 544 pt
        // since the grid settings were split into two groups -- fits without
        // scrolling. A tab that scrolls by only a few points is worse than one
        // that scrolls a lot: the rows shift under a pointer that has not moved,
        // and the click that follows lands on a slider's track and sets it.
        // Smaller screens still fall back to scrolling, which is why the scroll
        // views stay.
        let height = min(704, max(480, bounds.height - 48))
        panel.frame = NSRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
    }

    private var pressedOutsidePanel = false

    private func isOutsidePanel(_ event: NSEvent) -> Bool {
        // Convert directly into the panel's coordinate system. The overlay and
        // its flipped launcher parent use different Y axes, so comparing an
        // overlay-space point with panel.frame can misclassify its lower blank
        // area as outside the settings card.
        !panel.bounds.contains(panel.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        pressedOutsidePanel = isOutsidePanel(event)
    }

    override func mouseUp(with event: NSEvent) {
        // Dismiss on mouse-up rather than mouse-down. Tearing the overlay out of
        // the hierarchy mid-click handed the rest of the drag to the launcher
        // underneath, which is how a click on blank space could grab an app.
        let outside = pressedOutsidePanel && isOutsidePanel(event)
        pressedOutsidePanel = false
        if outside { onDismiss?() }
    }

    // A modal overlay must consume every event it does not act on. NSView's
    // default implementations forward to the next responder, which here is the
    // launcher's canvas -- that is what let clicks, drags, scrolls and
    // right-clicks reach the app grid behind the settings card.
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func magnify(with event: NSEvent) {}
    override func rotate(with event: NSEvent) {}
    override func swipe(with event: NSEvent) {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    // The card itself is decorative; without this, clicks landing on its blank
    // areas walk up the responder chain to the launcher as well.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) ?? (bounds.contains(convert(point, from: superview)) ? self : nil)
    }
}


/// The segmented control the system draws in a toolbar lights up the segment
/// under the pointer with a fainter copy of the selection pill. That hover
/// state does not appear when the control sits in an ordinary view, so the pill
/// is drawn here, behind the control, at the frame of the hovered segment. The
/// frames come from the control's accessibility children, which follow whatever
/// layout the system chose.
final class HoverTabControl: NSSegmentedControl {
    let hoverPill = NSView()
    private var hovered: Int?

    override init(frame: NSRect) { super.init(frame: frame); setUpPill() }
    required init?(coder: NSCoder) { super.init(coder: coder); setUpPill() }

    private func setUpPill() {
        hoverPill.wantsLayer = true
        hoverPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        hoverPill.alphaValue = 0
    }

    // A tracking area on the control never produced a single event here, so
    // follow the pointer with a local monitor while the control is in a window.
    private var moveMonitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor); self.moveMonitor = nil }
        guard window != nil else { setHovered(nil); return }
        moveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .mouseMoved { self.updateHover(at: event.locationInWindow) } else { self.setHovered(nil) }
            return event
        }
    }
    deinit { if let moveMonitor { NSEvent.removeMonitor(moveMonitor) } }

    override func mouseDown(with event: NSEvent) { setHovered(nil); super.mouseDown(with: event) }

    /// Segments are laid out with `.fillEqually`, so their frames follow from the
    /// control's own bounds; the accessibility tree reports no per-segment
    /// frames to read them from.
    private static let trackInset: CGFloat = 3

    private func updateHover(at windowPoint: NSPoint) {
        guard window != nil, let host = hoverPill.superview, segmentCount > 0 else { return }
        let point = convert(windowPoint, from: nil)
        let inner = bounds.insetBy(dx: Self.trackInset, dy: Self.trackInset)
        guard bounds.contains(point), inner.width > 0 else { setHovered(nil); return }
        let width = inner.width / CGFloat(segmentCount)
        let index = min(max(0, Int((point.x - inner.minX) / width)), segmentCount - 1)
        guard index != selectedSegment else { setHovered(nil); return }
        let rect = host.convert(NSRect(x: inner.minX + CGFloat(index) * width, y: inner.minY, width: width, height: inner.height), from: self)
            .insetBy(dx: 1, dy: 0)
        if hovered == nil { hoverPill.frame = rect }
        hoverPill.layer?.cornerRadius = rect.height / 2
        hovered = index
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            hoverPill.animator().frame = rect
            hoverPill.animator().alphaValue = 1
        }
    }

    private func setHovered(_ index: Int?) {
        guard hovered != index else { return }
        hovered = index
        guard index == nil else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            hoverPill.animator().alphaValue = 0
        }
    }
}

@MainActor
final class SettingsController: NSObject {
    let store: LauncherStore
    let overlay = SettingsOverlayView()
    let tabs = NSTabView()
    private var tabSwitcher: HoverTabControl?
    private var isClosing = false
    private var priorAcceptsMouseMoved: Bool?
    private static let fadeInDuration: TimeInterval = 0.2
    private static let fadeOutDuration: TimeInterval = 0.14
    var onPreferences: (() -> Void)?
    var onOpen: (() -> Void)?
    var onError: ((String) -> Void)?
    private(set) weak var hostWindow: NSWindow?
    private var valueLabels: [Int: NSTextField] = [:]
    var isVisible: Bool { overlay.superview != nil }

    init(store: LauncherStore) {
        self.store = store
        super.init()
        overlay.onDismiss = { [weak self] in self?.close() }
    }

    func show(in hostView: NSView, window: NSWindow) {
        hostWindow = window
        isClosing = false
        // Hover on the tab strip is driven by mouse-moved events, which a
        // window only delivers when it asks for them.
        if !window.acceptsMouseMovedEvents { priorAcceptsMouseMoved = false; window.acceptsMouseMovedEvents = true }
        let appearing = overlay.superview !== hostView
        overlay.layer?.removeAnimation(forKey: Self.fadeKey)
        if appearing {
            overlay.removeFromSuperview()
            overlay.frame = hostView.bounds; overlay.autoresizingMask = [.width, .height]
            hostView.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
        overlay.needsLayout = true; overlay.layoutSubtreeIfNeeded()
        build()
        // The overlay used to pop in and out instantly, which next to the
        // launcher's own fades read as a fade-out with no matching fade-in.
        // An explicit Core Animation fade: driving alphaValue through
        // animator() only worked the first time. After that the overlay was
        // re-added with its alpha already at the end value, so there was
        // nothing to animate from.
        let startAlpha = appearing ? 0 : (overlay.layer?.presentation()?.opacity ?? 1)
        overlay.alphaValue = 1
        if (appearing || startAlpha < 1), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            fade(from: Float(startAlpha), to: 1, duration: Self.fadeInDuration, curve: .easeOut)
        }
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(tabSwitcher ?? tabs)
    }

    func close() {
        guard isVisible, !isClosing else { return }
        isClosing = true
        let finish: () -> Void = { [weak self] in
            guard let self, self.isClosing else { return }
            self.isClosing = false
            self.overlay.layer?.removeAnimation(forKey: Self.fadeKey)
            self.overlay.removeFromSuperview(); self.overlay.alphaValue = 1
            if let window = self.hostWindow, let prior = self.priorAcceptsMouseMoved { window.acceptsMouseMovedEvents = prior }
            self.priorAcceptsMouseMoved = nil
            self.hostWindow = nil; self.onOpen?()
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { finish(); return }
        let from = overlay.layer?.presentation()?.opacity ?? 1
        overlay.alphaValue = 0
        fade(from: from, to: 0, duration: Self.fadeOutDuration, curve: .easeIn, completion: finish)
    }

    private static let fadeKey = "settings-fade"
    private func fade(from: Float, to: Float, duration: TimeInterval, curve: CAMediaTimingFunctionName,
                      completion: (() -> Void)? = nil) {
        guard let layer = overlay.layer else { completion?(); return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { completion?() }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from; animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: curve)
        layer.add(animation, forKey: Self.fadeKey)
        CATransaction.commit()
    }

    private func build() {
        let selected = tabs.indexOfTabViewItem(tabs.selectedTabViewItem ?? NSTabViewItem())
        tabs.tabViewItems.forEach { tabs.removeTabViewItem($0) }
        valueLabels.removeAll()
        overlay.panel.subviews.forEach { $0.removeFromSuperview() }
        let size = overlay.panel.bounds.size
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizingMask = [.width, .height]
        overlay.panel.addSubview(container)
        // NSTabView's own tab strip is small and fixed. A large segmented
        // control gives the tall system look (and, on macOS 26, its glass
        // selection), so the tab view only hosts the pages.
        let switcherHeight: CGFloat = 48
        tabs.tabViewType = .noTabsNoBorder
        tabs.frame = NSRect(x: 22, y: 72, width: size.width - 44, height: size.height - 96 - switcherHeight - 12)
        tabs.autoresizingMask = [.width, .height]
        container.addSubview(tabs)
        addTab("外觀與操作", contents: appearance())
        addTab("啟動方式", contents: triggers())
        addTab("App 管理", contents: management())
        addTab("備份與關於", contents: backup())
        if selected >= 0 && selected < tabs.numberOfTabViewItems { tabs.selectTabViewItem(at: selected) }
        let switcher = HoverTabControl(labels: tabs.tabViewItems.map(\.label), trackingMode: .selectOne,
                                       target: self, action: #selector(switchTab(_:)))
        // .extraLarge (macOS 26) is the height a toolbar page switcher has;
        // .large came out noticeably shorter.
        if #available(macOS 26.0, *) { switcher.controlSize = .extraLarge } else { switcher.controlSize = .large }
        switcher.segmentStyle = .automatic
        // The panel hands this control keyboard focus when it opens, which drew a
        // blue ring around the selected tab before anything was pressed.
        switcher.focusRingType = .none
        switcher.segmentDistribution = .fillEqually
        switcher.setAccessibilityLabel("設定分頁")
        switcher.selectedSegment = max(0, tabs.indexOfTabViewItem(tabs.selectedTabViewItem ?? NSTabViewItem()))
        switcher.sizeToFit()
        // macOS 27 added NSSegmentedControl.role. `.tabs` is what a toolbar page
        // switcher uses: a glass track with a neutral selection pill that turns
        // into a refracting lens while pressed or dragged. Compared against the
        // other configurations in a test window, only this one produced the lens;
        // `.large`, `borderShape = .capsule` and a glass view behind the control
        // all leave the flat accent-coloured selection.
        if #available(macOS 27.0, *) {
            switcher.role = .tabs
            switcher.sizeToFit()
            switcher.frame.origin = NSPoint(x: (size.width - switcher.frame.width) / 2,
                                            y: size.height - 22 - switcherHeight + (switcherHeight - switcher.frame.height) / 2)
            switcher.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
            container.addSubview(switcher.hoverPill)
            container.addSubview(switcher)
        } else {
            // Without `.tabs` the control has no track of its own on macOS 26;
            // give it a glass capsule instead. Older systems keep the plain control.
            switcher.sizeToFit()
            let inset = NSSize(width: 6, height: 4)
            let trackSize = NSSize(width: switcher.frame.width + inset.width * 2, height: switcher.frame.height + inset.height * 2)
            let trackFrame = NSRect(x: (size.width - trackSize.width) / 2,
                                    y: size.height - 22 - switcherHeight + (switcherHeight - trackSize.height) / 2,
                                    width: trackSize.width, height: trackSize.height)
            if #available(macOS 26.0, *) {
                let track = NSGlassEffectView(frame: trackFrame)
                track.cornerRadius = trackSize.height / 2
                let holder = NSView(frame: NSRect(origin: .zero, size: trackSize))
                switcher.frame.origin = NSPoint(x: inset.width, y: inset.height)
                holder.addSubview(switcher)
                track.contentView = holder
                track.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
                container.addSubview(track)
            } else {
                switcher.frame.origin = trackFrame.origin
                switcher.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
                container.addSubview(switcher)
            }
        }
        tabSwitcher = switcher
        let open = ActionButton("完成") { [weak self] in self?.close() }
        open.frame = NSRect(x: size.width - 145, y: 24, width: 120, height: 30)
        open.autoresizingMask = [.minXMargin]; container.addSubview(open)
    }

    @objc private func switchTab(_ sender: NSSegmentedControl) {
        guard sender.selectedSegment >= 0, sender.selectedSegment < tabs.numberOfTabViewItems else { return }
        tabs.selectTabViewItem(at: sender.selectedSegment)
    }

    /// Each tab scrolls. The contents used to be pinned to the top of a fixed
    /// panel, so a tab that grew past about 520 pt simply had its last rows cut
    /// off with no way to reach them -- and grouping the appearance settings
    /// adds exactly that much.
    private func addTab(_ name: String, contents: NSStackView) {
        let item = NSTabViewItem(identifier: name); item.label = name
        let view = NSView(); item.view = view
        let scroller = NSScrollView()
        scroller.hasVerticalScroller = true; scroller.drawsBackground = false
        scroller.autohidesScrollers = true; scroller.borderType = .noBorder
        scroller.translatesAutoresizingMaskIntoConstraints = false
        let document = SettingsDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroller.documentView = document
        contents.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(contents)
        view.addSubview(scroller)
        NSLayoutConstraint.activate([
            scroller.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroller.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroller.topAnchor.constraint(equalTo: view.topAnchor),
            scroller.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroller.widthAnchor),
            contents.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 22),
            contents.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor, constant: -22),
            contents.topAnchor.constraint(equalTo: document.topAnchor, constant: 22),
            contents.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -22)
        ])
        tabs.addTabViewItem(item)
    }

    /// A titled branch: the heading, then its rows indented under it. Only the
    /// two grid settings are grouped this way -- everything else applies
    /// everywhere, so putting it under a heading of its own would imply a
    /// distinction that is not there.
    private func group(_ title: String, _ rows: [NSView]) -> NSStackView {
        let container = NSStackView(); container.orientation = .vertical
        container.alignment = .leading; container.spacing = 9
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .secondaryLabelColor
        container.addArrangedSubview(label)

        let body = NSStackView(); body.orientation = .vertical
        body.alignment = .leading; body.spacing = 10
        body.edgeInsets = NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0)
        rows.forEach { body.addArrangedSubview($0) }
        container.addArrangedSubview(body)
        return container
    }
    private func stack() -> NSStackView {
        let view = NSStackView(); view.orientation = .vertical; view.alignment = .leading; view.spacing = 16
        return view
    }
    private func note(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text); field.font = .systemFont(ofSize: 12)
        field.textColor = .secondaryLabelColor
        field.preferredMaxLayoutWidth = 510
        return field
    }
    private func heading(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text); field.font = .systemFont(ofSize: 16, weight: .semibold); return field
    }
    private func checkbox(_ text: String, tag: Int, value: Bool) -> NSButton {
        let button = NSButton(checkboxWithTitle: text, target: self, action: #selector(checkChanged(_:)))
        button.tag = tag; button.state = value ? .on : .off
        return button
    }
    private func sliderRow(_ title: String, tag: Int, value: Double, min: Double, max: Double, ticks: Int, spoken: String? = nil) -> NSStackView {
        let row = NSStackView(); row.orientation = .horizontal; row.spacing = 12
        let label = NSTextField(labelWithString: title); label.widthAnchor.constraint(equalToConstant: 92).isActive = true
        // A plain NSSlider: it does not act on a scroll wheel, measured against
        // line and pixel deltas in both axes, delivered both directly and
        // through the window. What did move values by accident was the panel
        // scrolling a few points under a stationary pointer, so the next click
        // landed on a slider's track -- fixed by sizing the panel so no tab has
        // to scroll.
        let slider = NSSlider(value: value, minValue: min, maxValue: max, target: self, action: #selector(sliderChanged(_:)))
        slider.tag = tag; slider.numberOfTickMarks = ticks; slider.allowsTickMarkValuesOnly = ticks > 0
        slider.isContinuous = true; slider.widthAnchor.constraint(equalToConstant: 320).isActive = true
        slider.setAccessibilityLabel(spoken ?? title)
        let number = NSTextField(labelWithString: "\(Int(value))"); number.widthAnchor.constraint(equalToConstant: 45).isActive = true
        valueLabels[tag] = number
        row.addArrangedSubview(label); row.addArrangedSubview(slider); row.addArrangedSubview(number)
        return row
    }
    private func popupRow(_ title: String, tag: Int, items: [String], selected: Int) -> NSStackView {
        let row = NSStackView(); row.orientation = .horizontal; row.spacing = 12
        let label = NSTextField(labelWithString: title); label.widthAnchor.constraint(equalToConstant: 95).isActive = true
        let popup = NSPopUpButton(); popup.addItems(withTitles: items); popup.selectItem(at: selected)
        popup.tag = tag; popup.target = self; popup.action = #selector(popupChanged(_:))
        popup.widthAnchor.constraint(equalToConstant: 290).isActive = true
        row.addArrangedSubview(label); row.addArrangedSubview(popup); return row
    }

    private func appearance() -> NSStackView {
        let view = stack(), p = store.state.preferences
        view.addArrangedSubview(heading("熟悉的 Launchpad，照你的習慣排列"))
        // The grid settings come in two sets that happen to have the same names,
        // which read as one confusing list of six sliders. Splitting them by
        // where they apply is what makes "每頁欄數" mean something.
        view.addArrangedSubview(group("主畫面", [
            sliderRow("每頁欄數", tag: 0, value: Double(p.columns), min: 4, max: 10, ticks: 7, spoken: "主畫面每頁欄數"),
            sliderRow("每頁列數", tag: 1, value: Double(p.rows), min: 3, max: 7, ticks: 5, spoken: "主畫面每頁列數"),
            checkbox("垂直捲動（取代左右分頁）", tag: 3, value: p.vertical),
            checkbox("記住上次瀏覽的頁面", tag: 4, value: p.rememberPage)
        ]))
        view.addArrangedSubview(group("資料夾", [
            sliderRow("每頁欄數", tag: 4, value: Double(p.folderColumns), min: 3, max: 8, ticks: 6, spoken: "資料夾每頁欄數"),
            sliderRow("每頁列數", tag: 5, value: Double(p.folderRows), min: 2, max: 6, ticks: 5, spoken: "資料夾每頁列數"),
            note("資料夾卡片會隨著行列數一起變大，間距維持不變。")
        ]))
        view.addArrangedSubview(sliderRow("圖示大小", tag: 2, value: Double(p.iconSize), min: 48, max: 160, ticks: 29))
        view.addArrangedSubview(sliderRow("桌布模糊", tag: 3, value: p.blur, min: 0, max: 60, ticks: 0))
        view.addArrangedSubview(checkbox("顯示 App 與資料夾名稱", tag: 0, value: p.showNames))
        view.addArrangedSubview(checkbox("使用桌面背景圖片（關閉後改用半透明玻璃）", tag: 1, value: p.wallpaper))
        view.addArrangedSubview(checkbox("以視窗模式開啟", tag: 2, value: p.windowed))
        view.addArrangedSubview(checkbox("顯示通知數量（需要「輔助使用」權限，僅限 Dock 上的 App）", tag: 7, value: p.showBadges))
        view.addArrangedSubview(note("拖曳圖示可排序；拖到另一個圖示中央停留片刻可建立資料夾。Esc 返回或收起，⌘← / ⌘→ 換頁。設定會自動儲存。"))
        return view
    }

    private func triggers() -> NSStackView {
        let view = stack(), p = store.state.preferences
        view.addArrangedSubview(heading("隨手叫出你的應用程式"))
        view.addArrangedSubview(popupRow("全域快捷鍵", tag: 0, items: ["⌥ Space", "⌃ ⌥ Space", "⌘ ⇧ Space", "停用"], selected: p.shortcut))
        view.addArrangedSubview(checkbox("使用 F4 快捷鍵（部分鍵盤需要 Fn + F4）", tag: 5, value: p.useF4))
        view.addArrangedSubview(note("使用 macOS 標準快捷鍵 API。若 F4 本身已對應 Spotlight，請在系統設定調整功能鍵，或直接使用上方組合鍵。"))
        view.addArrangedSubview(popupRow("觸發角", tag: 1, items: ["停用", "左上角", "右上角", "左下角", "右下角"], selected: p.hotCorner))
        view.addArrangedSubview(note("指標停留在角落約半秒即可開啟或關閉。請避免與系統「觸發角」使用相同角落。支援多螢幕，Launchbit 會在指標所在螢幕開啟。"))
        view.addArrangedSubview(checkbox("登入後啟動 Launchbit", tag: 6, value: SMAppService.mainApp.status == .enabled))
        view.addArrangedSubview(note("登入啟動建議先將 Launchbit.app 放入「應用程式」。如系統要求允許背景項目，可在系統設定確認。"))
        view.addArrangedSubview(heading("Dock 常駐"))
        view.addArrangedSubview(note("Launchbit 會顯示在 Dock，且不建立選單列圖示。啟動後預設不覆蓋桌面；點 Dock 圖示、使用全域快捷鍵或觸發角即可顯示應用集。\n\n全域三／四指捏合尚未實作；在 Launchbit 內可用觸控板左右滑動換頁。"))
        return view
    }

    private func management() -> NSStackView {
        let view = stack()
        view.addArrangedSubview(heading("應用程式來源"))
        view.addArrangedSubview(note("預設掃描系統與使用者的「應用程式」。同一個 App 的重複副本只顯示一個，並略過 App 套件內的輔助程式。"))
        let sourceList = stack(); sourceList.spacing = 8
        if store.state.preferences.sources.isEmpty { sourceList.addArrangedSubview(note("尚未加入其他資料夾")) }
        for path in store.state.preferences.sources {
            let row = NSStackView(); row.orientation = .horizontal
            let label = NSTextField(labelWithString: path); label.lineBreakMode = .byTruncatingMiddle
            label.widthAnchor.constraint(equalToConstant: 395).isActive = true
            let remove = ActionButton("移除") { [weak self] in
                self?.store.change { $0.preferences.sources.removeAll { $0 == path } }; self?.store.scan(); self?.build()
            }
            row.addArrangedSubview(label); row.addArrangedSubview(remove); sourceList.addArrangedSubview(row)
        }
        view.addArrangedSubview(scrollList(sourceList, height: 95))
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 10
        buttons.addArrangedSubview(ActionButton("加入資料夾⋯") { [weak self] in self?.addSource() })
        buttons.addArrangedSubview(ActionButton("重新掃描") { [weak self] in self?.store.scan() })
        view.addArrangedSubview(buttons)
        view.addArrangedSubview(heading("隱藏的 App"))
        let hidden = stack(); hidden.spacing = 8
        let ids = store.state.hidden.sorted { store.title($0) < store.title($1) }
        if ids.isEmpty { hidden.addArrangedSubview(note("沒有隱藏的 App。可在圖示上按右鍵 → 隱藏 App。")) }
        for id in ids {
            let row = NSStackView(); row.orientation = .horizontal
            let label = NSTextField(labelWithString: store.title(id)); label.widthAnchor.constraint(equalToConstant: 395).isActive = true
            row.addArrangedSubview(label)
            row.addArrangedSubview(ActionButton("顯示") { [weak self] in self?.store.change { $0.hidden.remove(id) }; self?.build() })
            hidden.addArrangedSubview(row)
        }
        view.addArrangedSubview(scrollList(hidden, height: 145))
        return view
    }

    private func scrollList(_ list: NSStackView, height: CGFloat) -> NSScrollView {
        let scroller = NSScrollView(); scroller.hasVerticalScroller = true; scroller.drawsBackground = false
        scroller.autohidesScrollers = true
        let document = SettingsDocumentView(); scroller.documentView = document
        list.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: document.topAnchor, constant: 6),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 4),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -4),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -6),
            document.widthAnchor.constraint(equalTo: scroller.widthAnchor, constant: -18)
        ])
        document.translatesAutoresizingMaskIntoConstraints = false
        scroller.widthAnchor.constraint(equalToConstant: 518).isActive = true
        scroller.heightAnchor.constraint(equalToConstant: height).isActive = true
        return scroller
    }

    private func backup() -> NSStackView {
        let view = stack()
        view.addArrangedSubview(heading("把版面一起帶走"))
        view.addArrangedSubview(note("備份包含排序、資料夾、隱藏清單、別名與偏好設定，不包含 App 本身。匯入前會自動保留目前版面的副本。"))
        let row = NSStackView(); row.orientation = .horizontal; row.spacing = 12
        row.addArrangedSubview(ActionButton("匯出版面⋯") { [weak self] in self?.exportLayout() })
        row.addArrangedSubview(ActionButton("匯入 Launchbit 版面⋯") { [weak self] in self?.importLayout() })
        view.addArrangedSubview(row)
        view.addArrangedSubview(ActionButton("在 Finder 顯示設定檔") { [weak self] in
            guard let self else { return }; self.store.save(); NSWorkspace.shared.activateFileViewerSelecting([self.store.dataURL])
        })
        view.addArrangedSubview(heading("Launchbit"))
        view.addArrangedSubview(note("為熟悉的 Launchpad 操作習慣製作的獨立原生 App。\n\n不需帳號、無廣告、無分析追蹤，也不包含第三方注入元件。App 圖示直接取自你安裝的應用程式。\n\n此版本支援 Apple Silicon，最低 macOS 14。採本機 ad-hoc 簽章，尚未經 Apple 公證。"))
        view.addArrangedSubview(note("LaunchOS 版面可使用隨附遷移工具轉成 Launchbit JSON 後匯入。目前不包含原生 Launchpad 匯入、全域多指捏合、清除解除安裝殘留檔，以及原廠自動更新服務。"))
        return view
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        let value = sender.integerValue
        valueLabels[sender.tag]?.stringValue = "\(value)"
        store.change {
            switch sender.tag {
            case 0: $0.preferences.columns = value
            case 1: $0.preferences.rows = value
            case 2: $0.preferences.iconSize = value
            case 4: $0.preferences.folderColumns = value
            case 5: $0.preferences.folderRows = value
            default: $0.preferences.blur = Double(value)
            }
        }
        onPreferences?()
    }
    @objc private func checkChanged(_ sender: NSButton) {
        let value = sender.state == .on
        if sender.tag == 6 {
            do { if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { sender.state = SMAppService.mainApp.status == .enabled ? .on : .off; onError?("登入啟動設定失敗：\(error.localizedDescription)") }
            return
        }
        // Asking before the preference is stored: if the permission is refused
        // the checkbox goes back off, rather than sitting on and showing nothing.
        if sender.tag == 7, value, !BadgeReader.isTrusted {
            BadgeReader.requestTrust()
            if !BadgeReader.isTrusted {
                sender.state = .off
                onError?("請在「系統設定 → 隱私權與安全性 → 輔助使用」中允許 Launchbit，才能讀取通知數量。")
                BadgeReader.openPrivacySettings()
                return
            }
        }
        store.change {
            switch sender.tag {
            case 0: $0.preferences.showNames = value
            case 1: $0.preferences.wallpaper = value
            case 2: $0.preferences.windowed = value
            case 3: $0.preferences.vertical = value
            case 4: $0.preferences.rememberPage = value
            case 5: $0.preferences.useF4 = value
            case 7: $0.preferences.showBadges = value
            default: break
            }
        }
        onPreferences?()
    }
    @objc private func popupChanged(_ sender: NSPopUpButton) {
        store.change {
            if sender.tag == 0 { $0.preferences.shortcut = sender.indexOfSelectedItem }
            else { $0.preferences.hotCorner = sender.indexOfSelectedItem }
        }
        onPreferences?()
    }

    private func addSource() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = true; panel.prompt = "加入"
        guard let hostWindow else { return }
        panel.beginSheetModal(for: hostWindow) { [weak self] result in
            guard let self, result == .OK else { return }
            self.store.change { $0.preferences.sources += panel.urls.map(\.path); $0.preferences.validate() }
            self.store.scan(); self.build()
        }
    }
    private func exportLayout() {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "Launchbit-layout.json"
        guard let hostWindow else { return }
        panel.beginSheetModal(for: hostWindow) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do { try self.store.state.encoded().write(to: url, options: .atomic) }
            catch { self.onError?(error.localizedDescription) }
        }
    }
    private func importLayout() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]
        guard let hostWindow else { return }
        panel.beginSheetModal(for: hostWindow) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                let imported = try LayoutState.decode(Data(contentsOf: url))
                let backup = self.store.dataURL.deletingLastPathComponent().appendingPathComponent("before-import-\(Int(Date().timeIntervalSince1970)).json")
                try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                try self.store.state.encoded().write(to: backup, options: .atomic)
                self.store.state = imported
                self.store.change { $0.reconcile(appIDs: self.store.apps.keys.sorted()) }
                self.store.scan(); self.onPreferences?(); self.build()
            } catch { self.onError?(error.localizedDescription) }
        }
    }
}
