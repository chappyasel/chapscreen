import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One still of the main display as JPEG, served at /peek.jpg?w=<width>&by=<who>. The `peek`
/// command reads it. It's one screenshot, not a stream, so it costs nothing
/// between requests. Every peek is logged to ~/.local/state/chapscreen/peeks.jsonl.
enum Peek {
    static let log = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/state/chapscreen/peeks.jsonl")

    struct Request {
        var width = 1600
        var by = "?"

        init(query: String) {
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { continue }
                let value = kv[1].removingPercentEncoding ?? kv[1]
                switch kv[0] {
                case "w": width = min(max(Int(value) ?? width, 160), 3200)
                case "by": by = String(value.prefix(80))
                default: break
                }
            }
        }
    }

    static func jpeg(width: Int) async throws -> (Data, Int, Int) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
        else { throw CaptureError(description: "no display") }
        let config = SCStreamConfiguration()
        // Never wider than the display's own pixels.
        let w = min(width, CGDisplayCopyDisplayMode(display.displayID)?.pixelWidth ?? width)
        config.width = w
        config.height = w * display.height / max(display.width, 1)
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CaptureError(description: "no JPEG encoder") }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CaptureError(description: "JPEG encoding failed") }
        return (out as Data, config.width, config.height)
    }

    static func record(_ r: Request, bytes: Int, ms: Int, error: String?) {
        var row: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "by": r.by, "w": r.width, "bytes": bytes, "ms": ms]
        if let error { row["error"] = error }
        guard var line = try? JSONSerialization.data(withJSONObject: row) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: log) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: log)
        }
    }
}
