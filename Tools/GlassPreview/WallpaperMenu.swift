import AppKit
import SwiftUI

enum WallpaperTheme: Int, CaseIterable, Codable {
    case blue, green, violet

    var title: String {
        switch self {
        case .blue: "海藍"
        case .green: "松綠"
        case .violet: "暮紫"
        }
    }

    var tint: Color {
        switch self {
        case .blue: .cyan
        case .green: .mint
        case .violet: .pink
        }
    }

    var highlight: Color {
        switch self {
        case .blue: .purple
        case .green: .teal
        case .violet: .purple
        }
    }
}

@available(macOS 26, *)
struct WallpaperMenu: View {
    @Binding var selection: WallpaperTheme
    @Binding var isOpen: Bool
    @Namespace private var glass
    @FocusState private var triggerFocused: Bool
    @FocusState private var rowFocus: WallpaperTheme?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("下拉式選單")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 4)
            GlassEffectContainer(spacing: 10) {
                ZStack(alignment: .topLeading) {
                    if isOpen {
                        panel
                            .transition(.opacity)
                    } else {
                        trigger
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 170, alignment: .topLeading)
            }
        }
        .onChange(of: isOpen) {
            if isOpen { rowFocus = selection }
        }
    }

    private var trigger: some View {
        Button {
            setOpen(true)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "photo")
                Text("桌布色調")
                Text(selection.title).foregroundStyle(.secondary)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 13)
            .frame(height: 36)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .focused($triggerFocused)
        .focusEffectDisabled()
        .overlay {
            Capsule().strokeBorder(.primary.opacity(triggerFocused ? 0.65 : 0), lineWidth: 2)
                .padding(-3)
                .allowsHitTesting(false)
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        .glassEffectID("wallpaper", in: glass)
        .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
        .accessibilityLabel("桌布色調")
        .accessibilityValue(selection.title)
        .accessibilityHint("展開選單")
    }

    private var panel: some View {
        VStack(spacing: 4) {
            HStack {
                Text("桌布色調")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    setOpen(false, restoreFocus: true)
                } label: {
                    Image(systemName: "chevron.up")
                        .frame(width: 28, height: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收合桌布色調選單")
            }
            .padding(.leading, 9)

            ForEach(WallpaperTheme.allCases, id: \.self) { theme in
                WallpaperRow(theme: theme, selected: selection == theme, focused: rowFocus == theme) {
                    selection = theme
                    setOpen(false, restoreFocus: true)
                }
                .focused($rowFocus, equals: theme)
            }
        }
        .padding(8)
        .frame(width: 258)
        .background {
            OutsideClickObserver { setOpen(false) }
                .allowsHitTesting(false)
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .glassEffectID("wallpaper", in: glass)
        .glassEffectTransition(reduceMotion ? .materialize : .matchedGeometry)
        .onKeyPress(.downArrow) { moveFocus(by: 1); return .handled }
        .onKeyPress(.upArrow) { moveFocus(by: -1); return .handled }
        .onKeyPress(.return) {
            guard let rowFocus else { return .ignored }
            selection = rowFocus
            setOpen(false, restoreFocus: true)
            return .handled
        }
        .onExitCommand { setOpen(false, restoreFocus: true) }
    }

    private func moveFocus(by offset: Int) {
        let destination = (rowFocus ?? selection).rawValue + offset
        let last = WallpaperTheme.allCases.count - 1
        rowFocus = WallpaperTheme(rawValue: min(max(destination, 0), last))
    }

    private func setOpen(_ open: Bool, restoreFocus: Bool = false) {
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.83)) {
            isOpen = open
        }
        if restoreFocus { triggerFocused = true }
    }
}

@available(macOS 26, *)
private struct WallpaperRow: View {
    let theme: WallpaperTheme
    let selected: Bool
    let focused: Bool
    let action: () -> Void
    @PreviewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Circle()
                    .fill(theme.tint.gradient)
                    .frame(width: 13, height: 13)
                    .accessibilityHidden(true)
                Text(theme.title)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(.primary.opacity(selected ? 0.09 : hovered ? 0.05 : 0), in: .rect(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(.primary.opacity(selected ? 0.28 : hovered ? 0.12 : 0))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(.primary.opacity(focused ? 0.46 : 0), lineWidth: 1.5)
                    .padding(-1)
                    .allowsHitTesting(false)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct OutsideClickObserver: NSViewRepresentable {
    let dismiss: () -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView() }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.dismiss = dismiss
    }

    static func dismantleNSView(_ view: ObserverView, coordinator: ()) {
        view.stopObserving()
    }

    final class ObserverView: NSView {
        var dismiss: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard window != nil else { return }

            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if let self, let window,
                   event.window !== window || !bounds.contains(convert(event.locationInWindow, from: nil)) {
                    dismiss?()
                }
                return event
            }
        }

        func stopObserving() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
