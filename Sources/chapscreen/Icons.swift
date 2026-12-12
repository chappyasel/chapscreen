import AppKit

/// App icons for the window menu, as small PNGs, rendered once per app.
enum Icons {
    private static var cache: [String: Data] = [:]
    private static let lock = NSLock()

    static func png(bundleID: String) -> Data? {
        guard bundleID.range(of: "^[A-Za-z0-9.-]{1,200}$", options: .regularExpression) != nil else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let png = cache[bundleID] { return png }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        let px = 96
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        cache[bundleID] = png
        return png
    }
}
