import AppKit

if CommandLine.arguments.contains("--diagnose") {
    let records = LauncherStore.discover(sources: LauncherStore.defaultSources)
    let output: [String: Any] = ["appCount": records.count, "os": ProcessInfo.processInfo.operatingSystemVersionString, "apps": records.map { ["id": $0.id, "name": $0.name, "path": $0.path, "bundleID": $0.bundleID] }]
    let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
