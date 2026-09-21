import AppKit
import Darwin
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
    private static var lastMemoryReport = CACurrentMediaTime()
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
                if gap > 20 { note(String(format: "STALL %.0f ms (%d tile draws, %.0f MB)", gap, draws - lastDraws, footprintMB())) }
                lastDraws = draws
                if now - lastMemoryReport > 30 { lastMemoryReport = now; memory("heartbeat") }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The process's own physical footprint -- the number Activity Monitor
    /// shows -- so a report of "it is using 160 MB" can be tied to what the
    /// launcher was doing at the time.
    static func footprintMB() -> Double {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : -1
    }

    static func memory(_ label: String) {
        guard enabled else { return }
        note(String(format: "memory %@: %.1f MB", label, footprintMB()))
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
