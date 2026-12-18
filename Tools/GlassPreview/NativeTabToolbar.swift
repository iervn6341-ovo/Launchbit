import AppKit
import SwiftUI

@available(macOS 27, *)
struct NativeTabToolbar: NSViewRepresentable {
    @Binding var selection: Page

    func makeNSView(context: Context) -> ToolbarAnchor {
        let anchor = ToolbarAnchor()
        anchor.coordinator = context.coordinator
        return anchor
    }

    func updateNSView(_ anchor: ToolbarAnchor, context: Context) {
        context.coordinator.selection = $selection
    }

    static func dismantleNSView(_ anchor: ToolbarAnchor, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    final class ToolbarAnchor: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { coordinator?.attach(to: window) }
        }
    }

    final class Coordinator: NSObject, NSToolbarDelegate {
        private let itemID = NSToolbarItem.Identifier("LaunchbitPreview.PageTabs")
        private let toolbar = NSToolbar(identifier: "LaunchbitPreview.Toolbar")
        private weak var window: NSWindow?
        private var monitor: Any?
        private let focusCue = FocusCue()
        var selection: Binding<Page>

        init(selection: Binding<Page>) {
            self.selection = selection
        }

        func attach(to window: NSWindow) {
            guard self.window !== window else { return }
            detach()
            self.window = window
            toolbar.delegate = self
            toolbar.centeredItemIdentifiers = [itemID]
            window.toolbarStyle = .unified
            window.toolbar = toolbar
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let frame = window?.contentView?.superview else { return }
                frame.layoutSubtreeIfNeeded()
                if let control = tabControl(in: frame) {
                    installFocusCue(on: control)
                }
            }

            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                let viaKeyboard = event.type == .keyDown
                updateFocusCue(viaKeyboard: viaKeyboard)
                DispatchQueue.main.async { [weak self] in
                    self?.updateFocusCue(viaKeyboard: viaKeyboard)
                }
                return event
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if window?.toolbar === toolbar { window?.toolbar = nil }
            window = nil
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [itemID]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [itemID]
        }

        func toolbar(
            _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar: Bool
        ) -> NSToolbarItem? {
            guard itemIdentifier == itemID else { return nil }
            let group = NSToolbarItemGroup(
                itemIdentifier: itemID, titles: Page.allCases.map(\.title), selectionMode: .selectOne,
                labels: nil, target: self, action: #selector(select(_:))
            )
            group.role = .tabs
            group.controlRepresentation = .expanded
            group.selectedIndex = selection.wrappedValue.rawValue
            if willBeInsertedIntoToolbar, let control = group.view as? NSSegmentedControl {
                installFocusCue(on: control)
            }
            return group
        }

        private func tabControl(in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl, control.role == .tabs { return control }
            for child in view.subviews {
                if let control = tabControl(in: child) { return control }
            }
            return nil
        }

        private func updateFocusCue(viaKeyboard: Bool) {
            // AppKit can create the group's control after the delegate returns the item.
            guard let control = window?.firstResponder as? NSSegmentedControl, control.role == .tabs else {
                focusCue.isHidden = true
                return
            }
            installFocusCue(on: control)
            focusCue.isHidden = !viaKeyboard
        }

        private func installFocusCue(on control: NSSegmentedControl) {
            guard focusCue.superview !== control else { return }
            control.focusRingType = .none
            control.cell?.focusRingType = .none
            control.setAccessibilityLabel("設定分類")
            focusCue.removeFromSuperview()
            focusCue.isHidden = true
            focusCue.frame = control.bounds
            focusCue.autoresizingMask = [.width, .height]
            control.addSubview(focusCue)
            control.noteFocusRingMaskChanged()
            control.needsDisplay = true
        }

        @objc private func select(_ group: NSToolbarItemGroup) {
            if let page = Page(rawValue: group.selectedIndex) {
                selection.wrappedValue = page
            }
        }
    }

    private final class FocusCue: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            let focusBounds = bounds.insetBy(dx: 2, dy: 2)
            let radius = focusBounds.height / 2
            let ring = NSBezierPath(roundedRect: focusBounds, xRadius: radius, yRadius: radius)
            NSColor.labelColor.withAlphaComponent(0.54).setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }
}
