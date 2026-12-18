import SwiftUI

@available(macOS 26, *)
struct SettingsButton: View {
    enum Kind {
        case neutral, discard, primary
    }

    let title: String
    let kind: Kind
    let action: () -> Void
    @FocusState private var focused: Bool

    init(_ title: String, kind: Kind = .neutral, action: @escaping () -> Void) {
        self.title = title
        self.kind = kind
        self.action = action
    }

    var body: some View {
        Group {
            switch kind {
            case .neutral:
                button().buttonStyle(.glass)
            case .discard:
                button(role: .destructive).buttonStyle(.glass)
            case .primary:
                button().buttonStyle(.glassProminent).tint(.blue)
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .focused($focused)
        .focusEffectDisabled()
        .overlay {
            Capsule()
                .strokeBorder(.primary.opacity(focused ? 0.60 : 0), lineWidth: 1.5)
                .padding(-2)
                .allowsHitTesting(false)
        }
    }

    private func button(role: ButtonRole? = nil) -> some View {
        Button(role: role, action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(kind == .discard ? Color(nsColor: .systemRed) : .primary)
                .fixedSize()
                .frame(minWidth: 36)
        }
    }
}
