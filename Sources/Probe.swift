import AppKit
import QuartzCore

/// Opt-in timing for the interaction paths that users report as stuttering.
/// Enabled with LAUNCHBIT_PROBE=1; LAUNCHBIT_PROBE_LOG=<path> also appends to a file so
/// a real session can be measured rather than guessed at. Costs one environment
/// lookup when off.
enum Probe {
    static let enabled = ProcessInfo.processInfo.environment["LAUNCHBIT_PROBE"] != nil
        || ProcessInfo.processInfo.environment["ORBIT_PROBE"] != nil
    private static let path = ProcessInfo.processInfo.environment["LAUNCHBIT_PROBE_LOG"]
        ?? ProcessInfo.processInfo.environment["ORBIT_PROBE_LOG"]
    private static let start = CACurrentMediaTime()

    static func note(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        let line = String(format: "[%8.3f] %@", CACurrentMediaTime() - start, message())
        FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
        guard let path else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile(); handle.write((line + "\n").data(using: .utf8)!); try? handle.close()
        } else {
            try? (line + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// A 120 Hz heartbeat. Any gap longer than a couple of frames is main-thread
    /// work that the user sees as a stutter; the tile count says whether it was
    /// the grid repainting.
    private static var watching = false
    private static var lastTick = CACurrentMediaTime()
    private static var lastDraws = 0
    @MainActor static func startStallWatch() {
        guard enabled, !watching else { return }
        watching = true
        lastTick = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                let gap = (now - lastTick) * 1000
                lastTick = now
                let draws = TileView.drawCount
                if gap > 20 { note(String(format: "STALL %.0f ms (%d tile draws)", gap, draws - lastDraws)) }
                lastDraws = draws
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    @discardableResult
    static func time<T>(_ label: String, _ body: () -> T) -> T {
        guard enabled else { return body() }
        let t0 = CACurrentMediaTime()
        let result = body()
        let ms = (CACurrentMediaTime() - t0) * 1000
        if ms >= 1 { note(String(format: "%@ %.1f ms", label, ms)) }
        return result
    }
}
