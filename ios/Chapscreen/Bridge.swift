import SwiftUI
import UIKit
import WebKit

/// The link between the native bars and the page. The page posts its state on the "chapscreen"
/// message handler; the bars call `window.chapscreen` functions in the page.
/// A modifier key on the key bar. Tap once to hold it for the next key or click, again to lock it.
enum Mod: String, CaseIterable, Identifiable {
    case cmd, alt, ctrl, shift
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .cmd: "⌘"
        case .alt: "⌥"
        case .ctrl: "⌃"
        case .shift: "⇧"
        }
    }
    var name: String {
        switch self {
        case .cmd: "Command"
        case .alt: "Option"
        case .ctrl: "Control"
        case .shift: "Shift"
        }
    }
}

enum ModState { case off, once, locked }

/// What one finger does on the video.
enum InputMode: String, CaseIterable, Identifiable {
    case touch, drag, trackpad
    var id: String { rawValue }
    var name: String {
        switch self {
        case .touch: "Tap and scroll"
        case .drag: "Drag"
        case .trackpad: "Trackpad"
        }
    }
    var detail: String {
        switch self {
        case .touch: "Drag scrolls"
        case .drag: "Drag selects and moves"
        case .trackpad: "Drag moves the cursor"
        }
    }
    var symbol: String {
        switch self {
        case .touch: "hand.tap"
        case .drag: "hand.draw"
        case .trackpad: "rectangle.and.hand.point.up.left"
        }
    }
}

@MainActor @Observable
final class Bridge {
    struct Target: Identifiable, Hashable {
        let id: String
        let title: String
        /// An SF Symbol, for displays.
        var symbol: String?
        /// The app icon's URL, for windows.
        var icon: String?
    }

    var displays: [Target] = []
    var windows: [Target] = []
    var current: String?
    var status = "connecting"
    var zoomed = false
    /// Stream stats, once connected.
    var fps: Int?
    /// The Mac's load per core and free memory in GB, every 2 seconds.
    var load: Double?
    var memory: Double?
    var kbps: Int?
    var rtt: Int?
    var zoom: Double = 1
    /// The streamed window has been resized to the phone's shape.
    var fitted = false
    var mods: [Mod: ModState] = [:]
    var mode = InputMode(rawValue: UserDefaults.standard.string(forKey: "inputMode") ?? "") ?? .touch {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "inputMode")
            call("setMode", mode.rawValue)
        }
    }
    var message = ""
    /// Counts three-finger swipes on the video, which hide or show the bars.
    var barsToggles = 0
    @ObservationIgnored weak var web: WKWebView?
    /// App icons by URL, drawn at menu size.
    var icons: [String: UIImage] = [:]
    @ObservationIgnored private var loadingIcons: Set<String> = []
    @ObservationIgnored private var insets: (top: CGFloat, bottom: CGFloat, visible: CGFloat)?

    var currentTarget: Target? { (displays + windows).first { $0.id == current } }
    var showingWindow: Bool { current?.hasPrefix("w:") == true }

    var currentTitle: String {
        currentTarget?.title ?? (current == nil ? "Loading…" : "Window")
    }

    func iconImage(for target: Target) -> Image {
        if let url = target.icon, let image = icons[url] { return Image(uiImage: image) }
        return Image(systemName: target.symbol ?? "macwindow")
    }

    private func loadIcons() {
        for url in Set(windows.compactMap(\.icon)) where icons[url] == nil && !loadingIcons.contains(url) {
            guard let link = URL(string: url) else { continue }
            loadingIcons.insert(url)
            Task {
                defer { loadingIcons.remove(url) }
                guard let (data, _) = try? await URLSession.shared.data(from: link),
                      let image = UIImage(data: data) else { return }
                let size = CGSize(width: 22, height: 22)
                icons[url] = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                    .withRenderingMode(.alwaysOriginal)
            }
        }
    }

    func select(_ id: String) {
        current = id
        zoomed = false
        call("select", id)
    }

    // MARK: Keys

    private var activeMods: [String] { Mod.allCases.filter { (mods[$0] ?? .off) != .off }.map(\.rawValue) }

    /// Off, then held for the next key or click, then locked on, then off.
    func cycle(_ mod: Mod) {
        switch mods[mod] ?? .off {
        case .off: mods[mod] = .once
        case .once: mods[mod] = .locked
        case .locked: mods[mod] = .off
        }
        call("setMods", activeMods)
    }

    /// A key or click used the held modifiers: release the ones that were for one use.
    func consumeMods() {
        let once = mods.filter { $0.value == .once }.map(\.key)
        guard !once.isEmpty else { return }
        for mod in once { mods[mod] = .off }
        call("setMods", activeMods)
    }

    /// Presses a key with the held modifiers, plus any `extra` ones.
    func key(_ name: String, _ extra: [String] = []) {
        call("key", name, activeMods + extra)
        consumeMods()
    }

    /// Text from the keyboard or the clipboard. With a modifier held, a single character becomes a
    /// shortcut (⌘ then "c" is Command-C); otherwise it's typed as is, Return as the Return key.
    func type(_ text: String) {
        if !activeMods.isEmpty, text.count == 1, let ch = text.first {
            let name = ch == " " ? "space" : ch == "\n" ? "enter" : String(ch).lowercased()
            key(name, ch.isUppercase ? ["shift"] : [])
            return
        }
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { call("key", "enter", [String]()) }
            if !line.isEmpty { call("text", String(line)) }
        }
    }

    func fitWindow() { call("fitWindow") }
    func closeWindow() { call("closeWindow") }
    func refreshTargets() { call("refreshTargets") }

    func zoomOut() {
        zoomed = false
        call("zoomOut")
    }

    func fill() {
        zoomed = true
        call("fill")
    }

    /// `top` and `bottom` bound the space between the bars; `visible` is the top of the key bar,
    /// as far down as a filled video reaches.
    func setInsets(top: CGFloat, bottom: CGFloat, visible: CGFloat) {
        insets = (top, bottom, visible)
        call("setInsets", Double(top), Double(bottom), Double(visible))
    }

    /// A new page loaded: give it the bar positions and ask for the window list.
    func pageLoaded() {
        if let insets { call("setInsets", Double(insets.top), Double(insets.bottom), Double(insets.visible)) }
        call("setMode", mode.rawValue)
        call("setMods", activeMods)
        refreshTargets()
    }

    func reset() {
        displays = []
        windows = []
        current = nil
        status = "connecting"
        zoomed = false
        fps = nil
        fitted = false
        message = ""
    }

    func receive(_ body: Any) {
        guard let m = body as? [String: Any], let type = m["t"] as? String else { return }
        switch type {
        case "status":
            status = m["text"] as? String ?? ""
            zoomed = m["zoomed"] as? Bool ?? false
            fps = (m["fps"] as? NSNumber)?.intValue
            kbps = (m["kbps"] as? NSNumber)?.intValue
            rtt = (m["rtt"] as? NSNumber)?.intValue
            zoom = (m["zoom"] as? NSNumber)?.doubleValue ?? 1
        case "stats":
            load = (m["load"] as? NSNumber)?.doubleValue
            memory = (m["mem"] as? NSNumber)?.doubleValue
        case "fitted":
            fitted = m["on"] as? Bool ?? false
        case "modsUsed":
            consumeMods()
        case "swipe3":
            barsToggles += 1
        case "message":
            message = m["text"] as? String ?? ""
        case "paused":
            // A page paused for idleness lets the phone lock; a tap that resumes it keeps the screen on again.
            UIApplication.shared.isIdleTimerDisabled = !(m["on"] as? Bool ?? false)
        case "target":
            current = m["id"] as? String
        case "targets":
            displays = Self.targets(m["displays"])
            windows = Self.targets(m["windows"])
            loadIcons()
        default:
            break
        }
    }

    private static func targets(_ value: Any?) -> [Target] {
        (value as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String, let title = item["title"] as? String else { return nil }
            let icon = item["icon"] as? String
            return Target(id: id, title: title, symbol: item["symbol"] as? String, icon: icon?.isEmpty == false ? icon : nil)
        }
    }

    private func call(_ function: String, _ args: Any...) {
        let json = args.compactMap { arg -> String? in
            guard let data = try? JSONSerialization.data(withJSONObject: arg, options: .fragmentsAllowed) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        web?.evaluateJavaScript("window.chapscreen?.\(function)(\(json.joined(separator: ",")))", completionHandler: nil)
    }
}

struct PageView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    let bridge: Bridge
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "haptic")
        config.userContentController.add(context.coordinator, name: "chapscreen")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        // The page lays itself out and handles every touch; the web view shouldn't scroll or zoom.
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isInspectable = true
        web.navigationDelegate = context.coordinator
        bridge.web = web
        web.load(URLRequest(url: url))
        context.coordinator.loaded = (url, reloadToken)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loaded.url != url || context.coordinator.loaded.token != reloadToken {
            context.coordinator.loaded = (url, reloadToken)
            web.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: PageView
        var loaded: (url: URL?, token: Int) = (nil, 0)

        init(_ parent: PageView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loadError = nil
            parent.bridge.pageLoaded()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loadError = error.localizedDescription
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "haptic" {
                // The page posts "light" for a click and "medium" for a right-click.
                message.body as? String == "medium" ? Haptics.press() : Haptics.tap()
            } else {
                parent.bridge.receive(message.body)
            }
        }
    }
}

/// An invisible view that holds the keyboard open and forwards what's typed. Tapping the web view
/// would normally take the keyboard away, so it only gives up focus when the keyboard button asks.
struct KeyCatcher: UIViewRepresentable {
    @Binding var active: Bool
    let onText: (String) -> Void
    let onBackspace: () -> Void

    func makeUIView(context: Context) -> KeyInputView { KeyInputView() }

    func updateUIView(_ view: KeyInputView, context: Context) {
        view.onText = onText
        view.onBackspace = onBackspace
        DispatchQueue.main.async {
            if active, !view.isFirstResponder {
                view.becomeFirstResponder()
            } else if !active, view.isFirstResponder {
                view.allowResign = true
                view.resignFirstResponder()
                view.allowResign = false
            }
        }
    }
}

final class KeyInputView: UIView, UIKeyInput {
    var onText: (String) -> Void = { _ in }
    var onBackspace: () -> Void = {}
    var allowResign = false

    override var canBecomeFirstResponder: Bool { true }
    override var canResignFirstResponder: Bool { allowResign }

    var hasText: Bool { true }
    func insertText(_ text: String) { onText(text) }
    func deleteBackward() { onBackspace() }

    // Type exactly what was pressed: no autocorrect, capitals, smart quotes or dashes.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
}
