import AppKit
import Carbon

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var store: LauncherStore!
    var launcher: LauncherController!
    var settings: SettingsController!
    private var hotkeys: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var cornerTimer: Timer?
    private var cornerEntered: Date?
    private var cornerLatched = false
    private var lastHotkeyPreferences: Preferences?
    private var lastDockToggleTime: TimeInterval = -.infinity
    static let toggleNotification = Notification.Name("local.launchbit.launcher.toggle")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launchbit is a launcher, not a document app: it waits in the background to
        // be woken. Info.plist already carries LSUIElement, but LaunchServices
        // serves a cached registration for a bundle it has seen before, so set
        // the policy explicitly too. Without this Launchbit shows up in Cmd-Tab and
        // Mission Control like an ordinary app.
        NSApp.setActivationPolicy(.accessory)
        if !CommandLine.arguments.contains("--isolated"),
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: "local.launchbit.launcher").first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            // As a background agent Launchbit has no window to raise, so activating
            // the running copy is not enough to make the launcher appear. Ask it
            // to toggle before standing down, so a Dock click that starts a
            // second process still opens the launcher.
            other.activate(options: [.activateAllWindows])
            DistributedNotificationCenter.default().postNotificationName(Self.toggleNotification, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil); return
        }
        let isolatedURL = CommandLine.arguments.contains("--isolated")
            ? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Launchbit-UI-Test/layout.json") : nil
        store = LauncherStore(dataURL: isolatedURL)
        launcher = LauncherController(store: store)
        settings = SettingsController(store: store)
        store.onChange = { [weak self] in self?.launcher.refresh() }
        store.onIconChange = { [weak self] id in self?.launcher.refreshIcons(id) }
        store.onBadgeChange = { [weak self] ids in self?.launcher.refreshBadges(ids) }
        store.onError = { [weak self] in self?.showError($0) }
        launcher.onError = store.onError; settings.onError = store.onError
        launcher.onSettings = { [weak self] in
            guard let self else { return }
            self.settings.show(in: self.launcher.root, window: self.launcher.window)
        }
        launcher.onDismissSettings = { [weak self] in self?.settings.close() }
        settings.onOpen = { [weak self] in self?.launcher.settingsDidClose() }
        settings.onPreferences = { [weak self] in self?.configureTriggers(); self?.launcher.preferencesChanged() }
        buildMenu()
        installHotkeyHandler()
        configureTriggers()
        // A normal launch stays in the Dock without covering the desktop. The
        // launcher appears when the user clicks the Dock icon (reopen), a hotkey,
        // or another explicitly configured trigger. --show is only for UI tests.
        if CommandLine.arguments.contains("--show") { launcher.show() } else { store.scan() }
        // Decode the wallpaper while the launcher is still idle in the Dock.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.launcher.prewarm() }
        if let warning = store.loadWarning { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showError(warning) } }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(remoteToggle), name: Self.toggleNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshApps), name: NSWorkspace.didMountNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshApps), name: NSWorkspace.didUnmountNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wallpaperChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    private func buildMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem(); let appMenu = NSMenu(title: "Launchbit")
        appMenu.addItem(ActionMenuItem("關於 Launchbit") { [weak self] in self?.openSettings() })
        appMenu.addItem(ActionMenuItem("設定⋯", key: ",") { [weak self] in self?.openSettings() })
        appMenu.addItem(.separator())
        appMenu.addItem(ActionMenuItem("顯示／隱藏 Launchbit") { [weak self] in self?.launcher.toggle() })
        appMenu.addItem(.separator())
        appMenu.addItem(ActionMenuItem("結束 Launchbit", key: "q") { NSApp.terminate(nil) })
        appItem.submenu = appMenu; menu.addItem(appItem)
        let editItem = NSMenuItem(); let edit = NSMenu(title: "編輯")
        for (title, selector, key) in [("剪下", #selector(NSText.cut(_:)), "x"), ("複製", #selector(NSText.copy(_:)), "c"), ("貼上", #selector(NSText.paste(_:)), "v"), ("全選", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: selector, keyEquivalent: key)
        }
        editItem.submenu = edit; menu.addItem(editItem); NSApp.mainMenu = menu
    }

    private func openSettings() {
        if !launcher.isVisible { launcher.show() }
        launcher.settings()
    }
    @objc private func remoteToggle() { dockToggle() }
    @objc private func refreshApps() { store.scan() }
    @objc private func wallpaperChanged() { launcher.wallpaperChanged() }

    private func installHotkeyHandler() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData -> OSStatus in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { delegate.launcher.toggle() }
            return noErr
        }, 1, &eventType, context, &eventHandler)
    }

    private func configureTriggers() {
        let p = store.state.preferences
        if lastHotkeyPreferences?.shortcut != p.shortcut || lastHotkeyPreferences?.useF4 != p.useF4 {
            hotkeys.forEach { UnregisterEventHotKey($0) }; hotkeys.removeAll()
            let modifiers: [UInt32] = [UInt32(optionKey), UInt32(controlKey | optionKey), UInt32(cmdKey | shiftKey)]
            if p.shortcut < 3 { registerKey(code: UInt32(kVK_Space), modifiers: modifiers[p.shortcut], id: 1) }
            if p.useF4 { registerKey(code: UInt32(kVK_F4), modifiers: 0, id: 2) }
        }
        if lastHotkeyPreferences?.hotCorner != p.hotCorner {
            cornerTimer?.invalidate(); cornerTimer = nil; cornerEntered = nil; cornerLatched = false
            if p.hotCorner > 0 {
                cornerTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.checkCorner() }
                }
            }
        }
        lastHotkeyPreferences = p
    }
    private func registerKey(code: UInt32, modifiers: UInt32, id: UInt32) {
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(code, modifiers, EventHotKeyID(signature: 0x4F524254, id: id), GetApplicationEventTarget(), 0, &reference)
        if status == noErr, let reference { hotkeys.append(reference) }
        else { DispatchQueue.main.async { [weak self] in self?.showError("快捷鍵已被其他 App 佔用或無法註冊（\(status)）。請在 Launchbit 設定選擇其他組合。") } }
    }
    private func checkCorner() {
        let point = NSEvent.mouseLocation, setting = store.state.preferences.hotCorner
        let corners = NSScreen.screens.map { screen -> NSPoint in
            let r = screen.frame
            return NSPoint(x: setting == 1 || setting == 3 ? r.minX : r.maxX - 1, y: setting <= 2 ? r.maxY - 1 : r.minY)
        }
        let distance = corners.map { hypot(point.x - $0.x, point.y - $0.y) }.min() ?? 1000
        if distance > 24 { cornerEntered = nil; cornerLatched = false; return }
        guard distance < 5, !cornerLatched, !settings.isVisible else { return }
        if cornerEntered == nil { cornerEntered = Date() }
        if Date().timeIntervalSince(cornerEntered!) > 0.4 { cornerLatched = true; launcher.toggle() }
    }

    private func showError(_ message: String) {
        let alert = NSAlert(); alert.messageText = "Launchbit"; alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        if settings.isVisible, let host = settings.hostWindow { alert.beginSheetModal(for: host) }
        else if launcher.isVisible { alert.beginSheetModal(for: launcher.window) }
        else { alert.runModal() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // macOS can deliver more than one reopen event for a rapid Dock click
        // sequence. Coalesce that short burst so full-screen transitions cannot
        // pile up, while preserving click-to-open/click-to-close behavior.
        dockToggle()
        return true
    }

    private func dockToggle() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDockToggleTime >= 0.20 else { return }
        lastDockToggleTime = now
        launcher?.toggle()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        store?.save(); hotkeys.forEach { UnregisterEventHotKey($0) }; cornerTimer?.invalidate()
        if let eventHandler { RemoveEventHandler(eventHandler) }
        NSApp.presentationOptions = []
    }
}
