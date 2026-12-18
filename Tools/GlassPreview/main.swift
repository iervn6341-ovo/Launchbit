import AppKit
import SwiftUI

// Use the property wrapper so the standalone build does not need a macro plugin.
typealias PreviewState<Value> = State<Value>

enum Page: Int, CaseIterable {
    case layout, appearance, components

    var title: String {
        switch self {
        case .layout: "版面配置"
        case .appearance: "外觀"
        case .components: "互動元件"
        }
    }
}

private struct PreviewSettings: Codable, Equatable {
    private static let storageKey = "glassPreview.settings.v1"

    var columns = 5.0
    var iconSize = 80.0
    var blur = 20.0
    var showNames = true
    var dimWallpaper = false
    var theme = WallpaperTheme.blue

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let saved = try? PropertyListDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return saved
    }

    func save() throws {
        let data = try PropertyListEncoder().encode(self)
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

private struct SampleApp: Identifiable {
    let name: String
    let icon: NSImage
    var id: String { name }

    init(_ name: String, _ bundleID: String, fallback: String) {
        self.name = name
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = NSImage(systemSymbolName: fallback, accessibilityDescription: nil) ?? NSImage()
        }
    }

    static let collection = [
        Self("Finder", "com.apple.finder", fallback: "face.smiling"),
        Self("Safari", "com.apple.Safari", fallback: "safari"),
        Self("訊息", "com.apple.MobileSMS", fallback: "message.fill"),
        Self("郵件", "com.apple.mail", fallback: "envelope.fill"),
        Self("相片", "com.apple.Photos", fallback: "photo"),
        Self("行事曆", "com.apple.iCal", fallback: "calendar"),
        Self("備忘錄", "com.apple.Notes", fallback: "note.text"),
        Self("地圖", "com.apple.Maps", fallback: "map"),
        Self("音樂", "com.apple.Music", fallback: "music.note"),
        Self("系統設定", "com.apple.systempreferences", fallback: "gearshape"),
        Self("計算機", "com.apple.calculator", fallback: "calculator"),
        Self("時鐘", "com.apple.clock", fallback: "clock"),
        Self("提醒事項", "com.apple.reminders", fallback: "list.bullet"),
        Self("天氣", "com.apple.weather", fallback: "cloud.sun"),
        Self("書籍", "com.apple.iBooksX", fallback: "book"),
        Self("終端機", "com.apple.Terminal", fallback: "terminal"),
        Self("字體簿", "com.apple.FontBook", fallback: "textformat"),
        Self("語音備忘錄", "com.apple.VoiceMemos", fallback: "waveform"),
        Self("捷徑", "com.apple.shortcuts", fallback: "square.on.square"),
        Self("Photo Booth", "com.apple.PhotoBooth", fallback: "camera"),
        Self("預覽程式", "com.apple.Preview", fallback: "photo.on.rectangle"),
        Self("股市", "com.apple.stocks", fallback: "chart.line.uptrend.xyaxis"),
        Self("家庭", "com.apple.Home", fallback: "house"),
        Self("FaceTime", "com.apple.FaceTime", fallback: "video")
    ]
}

@available(macOS 26, *)
private struct Workspace: View {
    @PreviewState private var page: Page = .components
    @PreviewState private var settings = PreviewSettings.load()
    @PreviewState private var savedSettings = PreviewSettings.load()
    @PreviewState private var showsCancelSheet = false
    @PreviewState private var showsSaveError = false
    @PreviewState private var savedConfirmation = false
    @PreviewState private var previewPage = 0
    @PreviewState private var menuOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 5) {
                Text("啟動台設定")
                    .font(.system(size: 32, weight: .semibold))
                Text("調整 App 網格與桌布，預覽會即時更新。")
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: 24) {
                LauncherPreview(settings: settings, previewPage: $previewPage)
                VStack(alignment: .leading, spacing: 14) {
                    Text(page.title)
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, 4)
                    GlassEffectContainer(spacing: 10) {
                        VStack(spacing: 14) {
                            switch page {
                            case .layout:
                                module("App 網格", symbol: "square.grid.3x2") {
                                    slider("每列欄數", value: $settings.columns, range: 4...6, step: 1, unit: "欄")
                                    Divider()
                                    slider("圖示大小", value: $settings.iconSize, range: 48...112, step: 4, unit: "pt")
                                }
                                module("圖示標籤", symbol: "textformat") {
                                    Toggle("顯示 App 名稱", isOn: $settings.showNames)
                                        .toggleStyle(.switch)
                                        .controlSize(.regular)
                                }
                            case .appearance:
                                module("預覽桌布", symbol: "photo") {
                                    slider("桌布模糊", value: $settings.blur, range: 0...60, step: 1, unit: "pt")
                                    Divider()
                                    Toggle("加深桌布", isOn: $settings.dimWallpaper)
                                        .toggleStyle(.switch)
                                        .controlSize(.regular)
                                }
                            case .components:
                                module("玻璃按鈕", symbol: "cursorarrow.click") {
                                    HStack(spacing: 14) {
                                        GlassAction(
                                            title: settings.showNames ? "隱藏名稱" : "顯示名稱", symbol: "textformat"
                                        ) {
                                            settings.showNames.toggle()
                                        }
                                        GlassAction(
                                            title: settings.dimWallpaper ? "還原桌布亮度" : "加深桌布",
                                            symbol: settings.dimWallpaper ? "sun.max" : "moon",
                                            iconOnly: true
                                        ) {
                                            settings.dimWallpaper.toggle()
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if page == .components {
                        WallpaperMenu(selection: $settings.theme, isOpen: $menuOpen)
                    }
                    Spacer(minLength: 0)
                    HStack {
                        Spacer()
                        GlassAction(title: "恢復預設", symbol: "arrow.counterclockwise") {
                            settings = PreviewSettings()
                            previewPage = 0
                            menuOpen = false
                        }
                        .disabled(settings == PreviewSettings() && previewPage == 0)
                    }
                }
                .frame(width: 302)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: page)
            }
            .frame(height: 426)

            HStack(spacing: 8) {
                if settings != savedSettings {
                    Text("尚未儲存").foregroundStyle(.secondary)
                } else if savedConfirmation {
                    Label("已儲存", systemImage: "checkmark").foregroundStyle(.secondary)
                }
                Spacer()
                SettingsButton("取消") {
                    menuOpen = false
                    showsCancelSheet = true
                }
                .disabled(settings == savedSettings)
                SettingsButton("儲存", kind: .primary, action: saveSettings)
                    .keyboardShortcut("s", modifiers: .command)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 23)
        .onChange(of: settings) { savedConfirmation = false }
        .sheet(isPresented: $showsCancelSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("要儲存變更嗎？")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("選擇「不儲存」會還原上次儲存的預覽設定。")
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Spacer()
                    SettingsButton("取消") {
                        showsCancelSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                    SettingsButton("不儲存", kind: .discard) {
                        settings = savedSettings
                        showsCancelSheet = false
                    }
                    SettingsButton("儲存", kind: .primary) {
                        showsCancelSheet = false
                        saveSettings()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 12)
            }
            .padding(24)
            .frame(width: 410)
        }
        .alert("無法儲存預覽設定", isPresented: $showsSaveError) {
            Button("好", role: .cancel) {}
        }
        .onChange(of: page) { menuOpen = false }
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            if #available(macOS 27, *) {
                NativeTabToolbar(selection: $page)
            }
        }
        .toolbar {
            if #unavailable(macOS 27) {
                ToolbarItem(placement: .principal) {
                    PageSwitcher(selection: $page)
                }
            }
        }
    }

    private func saveSettings() {
        do {
            try settings.save()
            savedSettings = settings
            savedConfirmation = true
        } catch {
            showsSaveError = true
        }
    }

    private func module<Content: View>(
        _ title: String, symbol: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private func slider(
        _ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, unit: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) \(unit)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Slider(value: value, in: range, step: step) { Text(title) }
                .labelsHidden()
                .controlSize(.regular)
                .accessibilityValue("\(Int(value.wrappedValue)) \(unit)")
        }
    }
}

@available(macOS 26, *)
private struct LauncherPreview: View {
    let settings: PreviewSettings
    @Binding var previewPage: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var columns: Int { Int(settings.columns) }
    private var pageCount: Int { 2 }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("即時預覽", systemImage: "macwindow")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(columns) 欄 × 2 列")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)

            VStack(spacing: 0) {
                Text("應用程式")
                    .font(.title3.weight(.semibold))
                    .padding(.top, 25)
                Spacer(minLength: 14)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 16) {
                    ForEach(SampleApp.collection.dropFirst(previewPage * 12).prefix(columns * 2)) { app in
                        VStack(spacing: 5) {
                            Image(nsImage: app.icon)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: settings.iconSize * 0.68, height: settings.iconSize * 0.68)
                                .shadow(color: .black.opacity(0.28), radius: 7, y: 4)
                                .frame(height: 76, alignment: .bottom)
                                .accessibilityHidden(true)
                            Text(app.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .opacity(settings.showNames ? 1 : 0)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(app.name)
                    }
                }
                .padding(.horizontal, 22)
                .id(previewPage)
                .transition(.opacity)

                Spacer(minLength: 14)
                pager.padding(.bottom, 18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .background { wallpaper }
            .clipped()
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(.rect(cornerRadius: 24))
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(.primary.opacity(0.10))
                .allowsHitTesting(false)
        }
    }

    private var wallpaper: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.04, green: 0.07, blue: 0.18), Color(red: 0.13, green: 0.08, blue: 0.26)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            GeometryReader { proxy in
                Ellipse()
                    .fill(.linearGradient(colors: [.indigo, settings.theme.tint.opacity(0.80)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: proxy.size.width * 1.22, height: proxy.size.height * 0.62)
                    .rotationEffect(.degrees(-25))
                    .offset(x: -proxy.size.width * 0.31, y: proxy.size.height * 0.48)

                Ellipse()
                    .fill(.linearGradient(colors: [.indigo, settings.theme.highlight.opacity(0.90)], startPoint: .top, endPoint: .bottomTrailing))
                    .frame(width: proxy.size.width, height: proxy.size.height * 0.40)
                    .rotationEffect(.degrees(26))
                    .offset(x: proxy.size.width * 0.42, y: -proxy.size.height * 0.12)
            }
            .blur(radius: settings.blur)
            Color.black.opacity(settings.dimWallpaper ? 0.42 : 0.14)
        }
        .accessibilityHidden(true)
    }

    private var pager: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 12) {
                GlassAction(title: "上一頁", symbol: "chevron.left", iconOnly: true) {
                    changePage(by: -1)
                }
                .disabled(previewPage == 0)
                Text("\(previewPage + 1) / \(pageCount)")
                    .font(.caption.monospacedDigit())
                    .accessibilityLabel("第 \(previewPage + 1) 頁，共 \(pageCount) 頁")
                GlassAction(title: "下一頁", symbol: "chevron.right", iconOnly: true) {
                    changePage(by: 1)
                }
                .disabled(previewPage == pageCount - 1)
            }
        }
    }

    private func changePage(by offset: Int) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            previewPage = min(max(previewPage + offset, 0), pageCount - 1)
        }
    }
}

@available(macOS 26, *)
private struct GlassAction: View {
    let title: String
    let symbol: String
    var iconOnly = false
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            if iconOnly {
                Label(title, systemImage: symbol)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 17)
            } else {
                Label(title, systemImage: symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
        .buttonStyle(.glass)
        .buttonBorderShape(iconOnly ? .circle : .capsule)
        .controlSize(.regular)
        .focused($focused)
        .focusEffectDisabled()
        .overlay {
            Capsule().strokeBorder(.primary.opacity(focused ? 0.72 : 0), lineWidth: 2)
                .padding(-3)
                .allowsHitTesting(false)
        }
        .help(title)
    }
}

@available(macOS 26, *)
private struct PageSwitcher: View {
    @Binding var selection: Page
    @PreviewState private var hover: Int?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let segmentWidth = 104.0
        ZStack(alignment: .leading) {
            if #unavailable(macOS 27) {
                Color.clear.glassEffect(in: .capsule)
            }
            if let hover, hover != selection.rawValue {
                Capsule()
                    .fill((colorScheme == .dark ? Color.white : Color.black).opacity(0.10))
                    .frame(width: segmentWidth - 6, height: 30)
                    .offset(x: Double(hover) * segmentWidth + 3)
                    .allowsHitTesting(false)
            }
            SegmentedTabs(selection: $selection, onPress: { hover = nil })
                .controlSize(.extraLarge)
        }
        .frame(width: segmentWidth * Double(Page.allCases.count), height: 36)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                if NSEvent.pressedMouseButtons == 0 {
                    hover = min(max(Int(point.x / segmentWidth), 0), Page.allCases.count - 1)
                }
            case .ended:
                hover = nil
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: hover)
    }
}

@available(macOS 26, *)
private struct SegmentedTabs: NSViewRepresentable {
    @Binding var selection: Page
    let onPress: () -> Void

    func makeNSView(context: Context) -> KeyboardFocusTabs {
        let control = KeyboardFocusTabs(
            labels: Page.allCases.map(\.title), trackingMode: .selectOne, target: context.coordinator,
            action: #selector(Coordinator.select(_:))
        )
        control.controlSize = .extraLarge
        control.segmentDistribution = .fillEqually
        control.focusRingType = .none
        control.cell?.focusRingType = .none
        if #available(macOS 27, *) { control.role = .tabs }
        control.sizeToFit()
        control.setAccessibilityLabel("設定分類")
        return control
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: KeyboardFocusTabs, context: Context
    ) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.fittingSize.width, height: 36)
    }

    func updateNSView(_ control: KeyboardFocusTabs, context: Context) {
        context.coordinator.selection = $selection
        control.onPress = onPress
        // Native mouse tracking drives both the lens and the selection transition.
        if !control.isTrackingPointer, control.selectedSegment != selection.rawValue {
            control.selectedSegment = selection.rawValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject {
        var selection: Binding<Page>

        init(selection: Binding<Page>) { self.selection = selection }

        @objc func select(_ sender: NSSegmentedControl) {
            if let page = Page(rawValue: sender.selectedSegment) {
                selection.wrappedValue = page
            }
        }
    }
}

private final class KeyboardFocusTabs: NSSegmentedControl {
    var onPress: (() -> Void)?
    private(set) var isTrackingPointer = false
    private var showsKeyboardFocus = false {
        didSet { needsDisplay = true }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { showsKeyboardFocus = NSApp.currentEvent?.type == .keyDown }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { showsKeyboardFocus = false }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        showsKeyboardFocus = false
        isTrackingPointer = true
        defer { isTrackingPointer = false }
        onPress?()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        showsKeyboardFocus = true
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsKeyboardFocus, window?.isKeyWindow == true else { return }

        let focusBounds = bounds.insetBy(dx: 2, dy: 2)
        let radius = focusBounds.height / 2
        NSColor.labelColor.withAlphaComponent(0.54).setStroke()
        let cue = NSBezierPath(roundedRect: focusBounds, xRadius: radius, yRadius: radius)
        cue.lineWidth = 1.5
        cue.stroke()
    }
}

@main
@available(macOS 26, *)
struct GlassPreviewApp: App {
    var body: some Scene {
        Window("Launchbit · 介面預覽", id: "preview") {
            Workspace()
                .frame(minWidth: 950, minHeight: 618)
        }
        .defaultSize(width: 1020, height: 630)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
    }
}
