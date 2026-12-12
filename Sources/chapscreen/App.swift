import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Connects phone clients to the capturer and the input injector.
/// All state lives on `queue`; everyone watching sees the same target.
final class App {
    let options: Options
    let queue = DispatchQueue(label: "chapscreen.app")
    let server: HTTPServer
    let capturer: Capturer
    /// The small stream of the main display for All Macs tiles: 480 px on its long side at 5 fps.
    /// It runs beside the full stream, so a tile never changes what a full client sees.
    let thumb = Capturer(maxDimension: 480, bitrate: 300_000, fps: 5)
    let input = Input()

    private final class Client {
        let ws: WebSocket
        /// A client can't decode until it gets a keyframe, so it skips delta frames until then.
        var waitingForKey = true
        /// The page pings every second. A phone that locks or leaves the app freezes the page without
        /// closing its socket, and Tailscale's proxy keeps this end open, so silence is the only sign.
        var lastHeard = Date()
        init(ws: WebSocket) { self.ws = ws }
    }

    private var clients: [ObjectIdentifier: Client] = [:]
    /// Clients watching the small stream. They only watch: they send pings, never input.
    private var thumbClients: [ObjectIdentifier: Client] = [:]
    private var ticks = 0
    private var target: Target
    private var switching = false
    private var pendingTarget: Target?
    /// The window the phone just closed, whose stream ending is expected.
    private var closing: Target?
    private var lastKeyRequest = Date.distantPast
    private var sizeWatch: DispatchSourceTimer?
    /// Whether this login session owns the screen. With two accounts logged in, only the one on the
    /// console can be captured; the other one's helper waits and tells its pages so.
    private var onConsole = App.sessionOnConsole()

    static func sessionOnConsole() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info[kCGSessionOnConsoleKey as String] as? Bool ?? false
    }

    /// A helper running in another account (a launch agent, not Hammerspoon) has no permissions until
    /// that account grants them. macOS can only ask while the account is on the screen.
    private func askForPermissions() {
        guard onConsole else { return }
        if !CGPreflightScreenCaptureAccess() {
            log("asking for Screen Recording")
            _ = CGRequestScreenCaptureAccess()
        }
        if !AXIsProcessTrusted() {
            log("asking for Accessibility")
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
    }

    private var consoleMessage: [String: Any] { ["t": "console", "on": onConsole, "label": options.label] }

    /// Delta frames queued for one client before it skips ahead to the next keyframe.
    private let maxInflight = 6
    /// How long a client can stay silent before it counts as gone.
    private let silence: TimeInterval = 15

    init(options: Options) {
        self.options = options
        server = HTTPServer(queue: queue, webDir: options.webDir)
        capturer = Capturer(maxDimension: options.maxDimension, bitrate: options.bitrate)
        target = .display(CGMainDisplayID())
    }

    func start() throws {
        server.onWebSocket = { [weak self] ws, query in
            if query.split(separator: "&").contains("thumb=1") { self?.connectThumb(ws) } else { self?.connect(ws) }
        }
        server.icons = Icons.png(bundleID:)
        // Another account's session can't list windows, and listing them without Screen Recording
        // only returns macOS's raw TCC error, so both answer with an empty list or a plain message.
        server.routes["/targets"] = { reply in
            guard App.sessionOnConsole() else {
                reply(Data(#"{"displays":[],"windows":[]}"#.utf8))
                return
            }
            guard CGPreflightScreenCaptureAccess() else {
                let msg = "Allow Screen Recording for chapscreen in \(NSUserName())'s System Settings → Privacy & Security."
                reply((try? JSONSerialization.data(withJSONObject: ["displays": [], "windows": [], "error": msg])) ?? Data("{}".utf8))
                return
            }
            Task { reply(await Self.targetsJSON()) }
        }
        server.peek = { query, reply in
            let r = Peek.Request(query: query)
            guard App.sessionOnConsole() else {
                Peek.record(r, bytes: 0, ms: 0, error: "not on screen")
                return reply(nil, "\(NSUserName()) isn't on the screen; another account has it.")
            }
            guard CGPreflightScreenCaptureAccess() else {
                Peek.record(r, bytes: 0, ms: 0, error: "no Screen Recording")
                return reply(nil, "chapscreen has no Screen Recording permission.")
            }
            let start = Date()
            Task {
                do {
                    let (jpeg, _, _) = try await Peek.jpeg(width: r.width)
                    Peek.record(r, bytes: jpeg.count, ms: Int(Date().timeIntervalSince(start) * 1000), error: nil)
                    reply(jpeg, nil)
                } catch {
                    Peek.record(r, bytes: 0, ms: Int(Date().timeIntervalSince(start) * 1000), error: "\(error)")
                    reply(nil, "capture failed: \(error)")
                }
            }
        }
        server.routes["/stats"] = { [weak self] reply in
            var stats = Stats.read()
            stats["onConsole"] = App.sessionOnConsole()
            stats["label"] = self?.options.label ?? NSUserName()
            reply((try? JSONSerialization.data(withJSONObject: stats)) ?? Data("{}".utf8))
        }
        capturer.onPacket = { [weak self] p in self?.queue.async { self?.broadcast(p) } }
        thumb.onPacket = { [weak self] p in self?.queue.async { self?.broadcastThumb(p) } }
        thumb.onStopped = { [weak self] _ in
            self?.queue.async {
                guard let self, !self.thumbClients.isEmpty, self.onConsole else { return }
                Task { try? await self.thumb.start(.display(CGMainDisplayID())) }
            }
        }
        capturer.onStopped = { [weak self] error in
            self?.queue.async {
                guard let self else { return }
                // Leaving the console ends the stream too, and the console message already said so.
                guard self.onConsole else { return }
                // A window closed from the phone ends its stream too, and that isn't news.
                if self.closing != self.target {
                    let gone = self.input.frame(of: self.target) == nil
                    self.notifyAll(["t": "error", "msg": gone ? "That window closed." : "Capture stopped: \(error.localizedDescription)"])
                }
                self.closing = nil
                // Usually the streamed window closed. Fall back to the main display while anyone is watching.
                if !self.clients.isEmpty { self.select(.display(CGMainDisplayID())) }
            }
        }
        server.allow(origins: options.origins, port: options.port)
        try server.start(host: options.host, port: options.port)
        log(onConsole ? "session is on the console" : "session isn't on the console; waiting")
        askForPermissions()

        // Restart the capture when the streamed window changes shape, so taps keep mapping correctly.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.checkConsole()
            self.checkWindowSize()
            self.dropSilentClients()
            // Every 2 seconds, this Mac's load and free memory for the tiles and the bars.
            self.ticks += 1
            if self.ticks % 2 == 0, !(self.clients.isEmpty && self.thumbClients.isEmpty) {
                var stats = Stats.read()
                stats["t"] = "stats"
                self.notifyAll(stats)
            }
        }
        timer.resume()
        sizeWatch = timer
    }

    // MARK: Clients

    private func connect(_ ws: WebSocket) {
        let client = Client(ws: ws)
        let id = ObjectIdentifier(ws)
        clients[id] = client
        log("client connected (\(clients.count) total)")
        ws.onText = { [weak self] text in self?.receive(text, from: client) }
        ws.onClose = { [weak self] in
            guard let self else { return }
            self.clients[id] = nil
            log("client left (\(self.clients.count) total)")
            // Wait a little before stopping, so a phone that reconnects doesn't restart the capture.
            self.queue.asyncAfter(deadline: .now() + 10) {
                if self.clients.isEmpty && !self.switching { Task { await self.capturer.stop() } }
            }
        }
        send(["t": "hello", "target": target.description, "fitted": input.isFitted(target)], to: client)
        send(consoleMessage, to: client)
        guard onConsole else { return }
        if capturer.isRunning { requestKeyframe(force: true) } else { select(target) }
    }

    private func connectThumb(_ ws: WebSocket) {
        let client = Client(ws: ws)
        let id = ObjectIdentifier(ws)
        thumbClients[id] = client
        log("tile connected (\(thumbClients.count) total)")
        ws.onText = { [weak self] text in
            client.lastHeard = Date()
            guard let self, let data = text.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            switch msg["t"] as? String {
            case "ping": self.send(["t": "pong", "c": msg["c"] ?? 0], to: client)
            case "kf":
                client.waitingForKey = true
                self.thumb.requestKeyframe()
            default: break
            }
        }
        ws.onClose = { [weak self] in
            guard let self else { return }
            self.thumbClients[id] = nil
            log("tile left (\(self.thumbClients.count) total)")
            self.queue.asyncAfter(deadline: .now() + 10) {
                if self.thumbClients.isEmpty { Task { await self.thumb.stop() } }
            }
        }
        let main = Target.display(CGMainDisplayID())
        send(["t": "hello", "target": main.description, "fitted": false, "thumb": true], to: client)
        var stats = Stats.read()
        stats["t"] = "stats"
        send(stats, to: client)
        send(consoleMessage, to: client)
        guard onConsole else { return }
        if thumb.isRunning {
            thumb.requestKeyframe()
        } else {
            Task {
                do { try await thumb.start(main) } catch { log("small stream failed: \(error)") }
            }
        }
    }

    /// Stops capturing when another account takes the screen, and starts again when this one is back.
    private func checkConsole() {
        let now = App.sessionOnConsole()
        guard now != onConsole else { return }
        onConsole = now
        log(now ? "session is on the console again" : "session left the console; waiting")
        notifyAll(consoleMessage)
        if now {
            askForPermissions()
            if !clients.isEmpty { select(target) }
            if !thumbClients.isEmpty { Task { try? await thumb.start(.display(CGMainDisplayID())) } }
        } else {
            Task {
                await capturer.stop()
                await thumb.stop()
            }
        }
    }

    private func dropSilentClients() {
        for client in thumbClients.values where Date().timeIntervalSince(client.lastHeard) > silence {
            log("tile silent for \(Int(silence)) s, dropping it")
            client.ws.close()
        }
        for client in clients.values where Date().timeIntervalSince(client.lastHeard) > silence {
            log("client silent for \(Int(silence)) s, dropping it")
            client.ws.close()
        }
    }

    private func receive(_ text: String, from client: Client) {
        client.lastHeard = Date()
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = msg["t"] as? String else { return }
        switch type {
        case "select":
            if let s = msg["target"] as? String, let t = Target(s) { select(t) }
        case "kf":
            client.waitingForKey = true
            requestKeyframe(force: true)
        case "ping":
            send(["t": "pong", "c": msg["c"] ?? 0], to: client)
        case "fit":
            // The capture follows the new size on its own (the resize check restarts it).
            if let on = input.toggleFit(target, aspect: msg["aspect"] as? Double ?? 1.6) {
                notifyAll(["t": "fitted", "on": on])
            }
        case "close":
            if input.close(target) {
                closing = target
                queue.asyncAfter(deadline: .now() + 0.5) { self.checkWindowSize() }
            } else {
                send(["t": "error", "msg": "That window has no close button."], to: client)
            }
        case "refit":
            input.refit(target, aspect: msg["aspect"] as? Double ?? 1.6)
        default:
            input.handle(msg, target: target)
        }
    }

    private func select(_ newTarget: Target) {
        guard onConsole else { return }
        guard !switching else {
            // A switch is already starting; apply the latest request once it finishes.
            pendingTarget = newTarget
            return
        }
        switching = true
        Task {
            do {
                try await capturer.start(newTarget)
                queue.async {
                    self.target = newTarget
                    for c in self.clients.values { c.waitingForKey = true }
                    self.notifyAll(["t": "hello", "target": newTarget.description, "fitted": self.input.isFitted(newTarget)])
                    self.finishSwitch()
                }
            } catch {
                log("select \(newTarget) failed: \(error)")
                queue.async {
                    self.notifyAll(["t": "error", "msg": "\(error)"])
                    self.finishSwitch()
                    // A closed window or an unplugged display can't come back, so show the main
                    // display instead of nothing. The main display itself failing stops here.
                    let main = Target.display(CGMainDisplayID())
                    if newTarget != main, !self.capturer.isRunning, self.pendingTarget == nil {
                        self.select(main)
                    }
                }
            }
        }
    }

    private func finishSwitch() {
        switching = false
        if let next = pendingTarget {
            pendingTarget = nil
            if next != target || !capturer.isRunning { select(next) }
        }
    }

    private func checkWindowSize() {
        guard case .window = target, capturer.isRunning, !switching else { return }
        guard let now = input.frame(of: target)?.rect else {
            // The window closed. Show the main display rather than its last frame.
            log("window \(target) closed, showing the main display")
            if closing != target { notifyAll(["t": "error", "msg": "That window closed."]) }
            closing = nil
            select(.display(CGMainDisplayID()))
            return
        }
        let was = capturer.capturedRect
        if abs(now.width - was.width) > 2 || abs(now.height - was.height) > 2 {
            log("window resized from \(was.size) to \(now.size), restarting capture")
            select(target)
        }
    }

    // MARK: Video

    private func requestKeyframe(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastKeyRequest) > 0.5 else { return }
        lastKeyRequest = Date()
        capturer.requestKeyframe()
    }

    private func broadcast(_ p: Packet) {
        if send(p, to: clients.values) { requestKeyframe() }
    }

    private func broadcastThumb(_ p: Packet) {
        if send(p, to: thumbClients.values) { thumb.requestKeyframe() }
    }

    /// Sends a packet to each client that can decode it. True when a client fell behind and needs a keyframe.
    private func send(_ p: Packet, to targets: Dictionary<ObjectIdentifier, Client>.Values) -> Bool {
        var config: Data?
        if p.key, let avcC = p.avcC {
            var d = Data([1])
            d.append(contentsOf: [UInt8(p.width & 0xFF), UInt8(p.width >> 8), UInt8(p.height & 0xFF), UInt8(p.height >> 8)])
            d.append(avcC)
            config = d
        }
        var frame = Data([2, p.key ? 1 : 0])
        withUnsafeBytes(of: p.timestampMicros.bitPattern.littleEndian) { frame.append(contentsOf: $0) }
        frame.append(p.data)

        var behind = false
        for c in targets {
            if !p.key && (c.waitingForKey || c.ws.inflight > maxInflight) {
                if !c.waitingForKey { c.waitingForKey = true }
                behind = true
                continue
            }
            if p.key && c.ws.inflight > maxInflight * 3 { behind = true; continue }
            if let config { c.ws.sendBinary(config) }
            c.ws.sendBinary(frame)
            if p.key { c.waitingForKey = false }
        }
        return behind
    }

    // MARK: Messages

    private func send(_ obj: [String: Any], to client: Client) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        client.ws.sendText(String(decoding: data, as: UTF8.self))
    }

    private func notifyAll(_ obj: [String: Any]) {
        for c in clients.values { send(obj, to: c) }
        if ["stats", "console"].contains(obj["t"] as? String ?? "") { for c in thumbClients.values { send(obj, to: c) } }
    }

    /// The displays and normal app windows a phone can pick from.
    static func targetsJSON() async -> Data {
        var result: [String: Any] = ["displays": [], "windows": []]
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            var external = 0
            result["displays"] = content.displays.map { d in
                let builtin = CGDisplayIsBuiltin(d.displayID) != 0
                if !builtin { external += 1 }
                let name = builtin ? "Built-in display" : external == 1 ? "External display" : "External display \(external)"
                return ["id": "d:\(d.displayID)", "name": name, "builtin": builtin, "w": d.width, "h": d.height] as [String: Any]
            }
            let skip: Set<String> = ["com.apple.dock", "com.apple.WindowManager", "com.apple.controlcenter",
                                     "com.apple.systemuiserver", "com.apple.notificationcenterui"]
            result["windows"] = content.windows
                .filter { w in
                    w.windowLayer == 0 && w.frame.width >= 200 && w.frame.height >= 150
                        && !(skip.contains(w.owningApplication?.bundleIdentifier ?? ""))
                }
                .sorted { ($0.owningApplication?.applicationName ?? "") < ($1.owningApplication?.applicationName ?? "") }
                .map { w in
                    ["id": "w:\(w.windowID)", "app": w.owningApplication?.applicationName ?? "?",
                     "bundle": w.owningApplication?.bundleIdentifier ?? "",
                     "title": w.title ?? "", "w": Int(w.frame.width), "h": Int(w.frame.height)] as [String: Any]
                }
        } catch {
            result["error"] = "\(error)"
        }
        return (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
    }
}
