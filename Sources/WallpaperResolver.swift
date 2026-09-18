import AppKit
import CoreGraphics

enum WallpaperResolver {
    private struct Candidate {
        let choice: [String: Any]
        let score: Int
        let lastUse: Date
    }

    static func currentURL(for screen: NSScreen) -> URL? {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper")
        let index = support.appendingPathComponent("Store/Index.plist")
        if let data = try? Data(contentsOf: index),
           let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let choice = preferredChoice(in: root, displayUUID: displayUUID(for: screen)),
           let url = fileURL(for: choice, supportDirectory: support) {
            return url
        }
        return NSWorkspace.shared.desktopImageURL(for: screen)
    }

    private static func displayUUID(for screen: NSScreen) -> String? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let number = screen.deviceDescription[key] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(CGDirectDisplayID(number.uint32Value))?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private static func preferredChoice(in root: Any, displayUUID: String?) -> [String: Any]? {
        var candidates: [Candidate] = []
        func visit(_ value: Any, path: [String]) {
            if let dictionary = value as? [String: Any] {
                if let desktop = dictionary["Desktop"] as? [String: Any],
                   let content = desktop["Content"] as? [String: Any],
                   let choices = content["Choices"] as? [[String: Any]] {
                    let joined = path.joined(separator: "/").lowercased()
                    var score = 0
                    if let displayUUID, joined.contains(displayUUID.lowercased()) { score += 100 }
                    if joined.contains("spaces") && !joined.contains("allspaces") { score += 60 }
                    if joined.contains("allspacesanddisplays") { score += 50 }
                    if joined.contains("displays") { score += 20 }
                    if joined.contains("systemdefault") { score -= 100 }
                    let lastUse = desktop["LastUse"] as? Date ?? .distantPast
                    for choice in choices { candidates.append(Candidate(choice: choice, score: score, lastUse: lastUse)) }
                }
                for (key, child) in dictionary { visit(child, path: path + [key]) }
            } else if let array = value as? [Any] {
                for child in array { visit(child, path: path) }
            }
        }
        visit(root, path: [])
        return candidates.max {
            $0.score == $1.score ? $0.lastUse < $1.lastUse : $0.score < $1.score
        }?.choice
    }

    private static func fileURL(for choice: [String: Any], supportDirectory: URL) -> URL? {
        if let files = choice["Files"], let url = firstExistingFile(in: files) { return url }
        guard let configuration = choice["Configuration"] as? Data,
              let decoded = try? PropertyListSerialization.propertyList(from: configuration, options: [], format: nil) else { return nil }
        if let url = firstExistingFile(in: decoded) { return url }
        guard let dictionary = decoded as? [String: Any], let assetID = dictionary["assetID"] as? String else { return nil }
        // Prefer the aerial's own movie. Its still thumbnail is tiny -- 214x130
        // for the current asset -- so stretching it across a Retina display
        // leaves visible pixelation as soon as the blur is turned down. Pulling
        // one frame out of the movie costs ~120 ms once, on a background queue.
        let video = supportDirectory.appendingPathComponent("aerials/videos/\(assetID).mov")
        if FileManager.default.fileExists(atPath: video.path) { return video }
        let thumbnail = supportDirectory.appendingPathComponent("aerials/thumbnails/\(assetID).png")
        if FileManager.default.fileExists(atPath: thumbnail.path) { return thumbnail }
        return nil
    }

    /// Sources that have to be decoded as video rather than as a still image.
    static func isVideo(_ url: URL) -> Bool {
        ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased())
    }

    private static func firstExistingFile(in value: Any) -> URL? {
        if let string = value as? String {
            let url: URL?
            if string.hasPrefix("file:") { url = URL(string: string) }
            else if string.hasPrefix("/") { url = URL(fileURLWithPath: string) }
            else { url = nil }
            if let url, FileManager.default.fileExists(atPath: url.path) { return url }
        } else if let url = value as? URL, FileManager.default.fileExists(atPath: url.path) {
            return url
        } else if let dictionary = value as? [String: Any] {
            for child in dictionary.values { if let url = firstExistingFile(in: child) { return url } }
        } else if let array = value as? [Any] {
            for child in array { if let url = firstExistingFile(in: child) { return url } }
        }
        return nil
    }
}
