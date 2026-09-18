import AppKit
import ApplicationServices

/// Notification counts for other applications.
///
/// macOS offers no public way to ask an application for its badge. The Dock
/// draws them, though, and publishes the text on each of its tiles through the
/// accessibility tree as `AXStatusLabel`. Reading another process's tree
/// requires this one to be trusted, so the feature is opt-in and asks for the
/// permission when it is switched on. Only apps that have a Dock tile -- kept in
/// the Dock, or currently running -- have a badge to read at all.
enum BadgeReader {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system's permission prompt the first time; afterwards macOS
    /// stays silent and the user has to grant it in System Settings, which is
    /// why the caller also offers to open that pane.
    @discardableResult
    static func requestTrust() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Badge labels by application path. Safe to call off the main thread, and
    /// meant to be: each attribute read is an IPC round trip to the Dock.
    static func read() -> [String: String] {
        guard isTrusted,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return [:] }
        let root = AXUIElementCreateApplication(dock.processIdentifier)
        // A wedged Dock must not hold this thread open indefinitely.
        AXUIElementSetMessagingTimeout(root, 1)
        var found: [String: String] = [:]
        walk(root, depth: 0, into: &found)
        return found
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> Any? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    /// Walks rather than indexing into a fixed shape: the Dock's tiles have been
    /// nested differently across releases, and a layout this does not recognise
    /// should come back empty instead of wrong.
    private static func walk(_ element: AXUIElement, depth: Int, into found: inout [String: String]) {
        guard depth < 5 else { return }
        if let label = attribute(element, "AXStatusLabel") as? String,
           !label.trimmingCharacters(in: .whitespaces).isEmpty,
           let url = attribute(element, kAXURLAttribute as String) as? URL {
            found[url.resolvingSymlinksInPath().path] = label.trimmingCharacters(in: .whitespaces)
        }
        guard let children = attribute(element, kAXChildrenAttribute as String) as? [AXUIElement] else { return }
        for child in children { walk(child, depth: depth + 1, into: &found) }
    }
}
