import SwiftUI
import WebKit

/// Chapscreen: a Mac's screen in a web view, with native Liquid Glass controls over it.
/// Each Mac serves the page that decodes the video and handles touches on it; the app draws the
/// bars and the keyboard, and talks to the page through `Bridge`.
@main
struct ChapscreenApp: App {
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                // Keep the screen on while you're watching a Mac.
                .onChange(of: phase) { _, phase in
                    UIApplication.shared.isIdleTimerDisabled = phase == .active
                }
        }
    }
}

/// One Mac running the helper. The list comes from the page's macs.json, which scripts/mac.sh writes
/// from its config at each deploy, so a new Mac needs no new build of the app. Until a page has
/// answered once, the app asks for one Mac's URL.
struct Mac: Identifiable, Codable, Equatable {
    let name: String
    let url: String
    let symbol: String
    var id: String { url }

    static func decode(_ data: Data) -> [Mac]? {
        guard let macs = try? JSONDecoder().decode([Mac].self, from: data), !macs.isEmpty else { return nil }
        return macs
    }

    /// The list the Mac at `url` serves, or nil when it doesn't answer.
    static func fetch(from url: String) async -> [Mac]? {
        guard let base = URL(string: url) else { return nil }
        var request = URLRequest(url: base.appendingPathComponent("macs.json"), cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 8
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return nil }
        return decode(data)
    }
}

struct ContentView: View {
    @AppStorage("serverURL") private var serverURL = ""
    /// The last list of Macs a page served, as JSON.
    @AppStorage("macs") private var savedMacs = Data()
    private var macs: [Mac] { Mac.decode(savedMacs) ?? [] }
    @State private var bridge = Bridge()
    @State private var loadError: String?
    @State private var draftURL = ""
    @State private var reloadToken = 0
    @State private var typing = false
    /// The arrow pad shown above the key bar while the arrow key is touched: the last arrow pressed.
    @State private var arrowPad: String?
    /// The arrow pad stays open as four keys, after a tap on the arrow key.
    @State private var arrowsPinned = false
    @State private var topEdge: CGFloat = 0
    @State private var bottomEdge: CGFloat = 0
    /// The bars are hidden and the video can use the whole safe area.
    @State private var barsHidden = false
    /// The safe area, in the same coordinates as the edges.
    @State private var safeArea = CGRect.zero
    @State private var showHint = false
    @State private var hintTask: Task<Void, Never>?
    /// Every Mac at once, one live tile each, instead of one Mac with the bars.
    @AppStorage("showAll") private var showAll = false
    /// A link named a Mac the saved list doesn't have. The list of Macs shows while a fresh list is
    /// fetched, and the Mac opens if that list has it. Picking a Mac first drops the link.
    @State private var waitingLink: MacLink?

    var body: some View {
        Group {
            if showAll && !macs.isEmpty {
                AllMacsView(macs: macs) { mac in
                    showAll = false
                    open(mac.url, force: true)
                }
            } else {
                single
            }
        }
        .onOpenURL { follow($0) }
        .task(id: waitingLink) { await findLinkedMac() }
    }

    private var single: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url = URL(string: serverURL) {
                PageView(url: url, reloadToken: reloadToken, bridge: bridge, loadError: $loadError)
                    .ignoresSafeArea()
            }
            KeyCatcher(active: $typing, onText: { bridge.type($0) }, onBackspace: { bridge.key("backspace") })
                .frame(width: 1, height: 1)
                .opacity(0)
            if serverURL.isEmpty {
                connectView
            } else if let loadError {
                errorView(loadError)
            } else {
                controls
            }
        }
        // The page fits the video between the bars, in the same coordinates (the web view fills the window).
        .onChange(of: topEdge) { sendInsets() }
        .onChange(of: bottomEdge) { sendInsets() }
        .onChange(of: barsHidden) { sendInsets() }
        .onChange(of: safeArea) { sendInsets() }
        .task(id: serverURL) { await refreshMacs() }
        .task {
            // Keep the window list fresh, so new windows show up in the menu.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                bridge.refreshTargets()
            }
        }
    }

    // MARK: Bars

    private var controls: some View {
        ZStack {
            if barsHidden {
                if showHint {
                    hiddenHint
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            } else {
                bars
                    .transition(.opacity)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { safeArea = $0 }
        .animation(.easeOut(duration: 0.2), value: barsHidden)
        .animation(.easeOut(duration: 0.4), value: showHint)
        .onChange(of: bridge.barsToggles) { setBarsHidden(!barsHidden) }
    }

    private func setBarsHidden(_ hidden: Bool) {
        if hidden {
            typing = false
            arrowsPinned = false
        }
        barsHidden = hidden
        hintTask?.cancel()
        showHint = hidden
        guard hidden else { return }
        hintTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { showHint = false }
        }
    }

    /// Shown for a moment after the bars hide, so the way back is clear.
    private var hiddenHint: some View {
        Label("Swipe three fingers to show controls", systemImage: "hand.draw")
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .allowsHitTesting(false)
    }

    private var bars: some View {
        VStack(spacing: 8) {
            topBar
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { topEdge = $0 }
            if !bridge.message.isEmpty {
                Text(bridge.message)
                    .font(.footnote)
                    .foregroundStyle(Color(red: 1, green: 0.62, blue: 0.58))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .transition(.opacity)
            }
            Spacer()
            keyBar
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { bottomEdge = $0 }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .animation(.easeOut(duration: 0.2), value: bridge.message)
    }

    private var currentMac: Mac? { macs.first { $0.url == serverURL } }

    private var topBar: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 4) {
                macMenu
                targetMenu
                if bridge.showingWindow {
                    CircleButton(label: bridge.fitted ? "Restore window size" : "Resize window for the phone") {
                        Haptics.tap()
                        bridge.fitWindow()
                    } content: {
                        Image(systemName: bridge.fitted ? "macwindow" : "iphone")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .transition(.scale.combined(with: .opacity))
                }
                stats
                    .padding(.leading, 2)
                Spacer(minLength: 0)
                modeMenu
                CircleButton(label: bridge.zoomed ? "Zoom out" : "Fill screen") {
                    Haptics.tap()
                    if bridge.zoomed { bridge.zoomOut() } else { bridge.fill() }
                } content: {
                    Image(systemName: bridge.zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .animation(.spring(duration: 0.3), value: bridge.showingWindow)
        }
    }

    /// Hidden while things are fine; shows a lost connection, or a round trip slow enough to feel.
    @ViewBuilder
    private var stats: some View {
        if bridge.fps == nil {
            statsLabel(bridge.status, .orange)
        } else if let rtt = bridge.rtt, rtt > 300 {
            statsLabel("\(rtt) ms", .red)
        }
    }

    private func statsLabel(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .shadow(color: .black.opacity(0.8), radius: 3)
            .lineLimit(1)
    }

    private var modeMenu: some View {
        Menu {
            Picker("One finger", selection: $bridge.mode) {
                ForEach(InputMode.allCases) { mode in
                    Label {
                        Text(mode.name)
                        Text(mode.detail)
                    } icon: {
                        Image(systemName: mode.symbol)
                    }
                    .tag(mode)
                }
            }
            .pickerStyle(.inline)
            Button {
                Haptics.tap()
                setBarsHidden(true)
            } label: {
                Label {
                    Text("Hide Controls")
                    Text("Or swipe three fingers on the screen")
                } icon: {
                    Image(systemName: "rectangle.dashed")
                }
            }
        } label: {
            buttonFace {
                Image(systemName: bridge.mode.symbol)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .menuStyle(.button)
        .buttonStyle(PressStyle())
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Touch mode: \(bridge.mode.name)")
    }

    private var macMenu: some View {
        Menu {
            Picker("Mac", selection: macSelection) {
                ForEach(macs) { Label($0.name, systemImage: $0.symbol).tag($0.url) }
            }
            .pickerStyle(.inline)
            if macs.count > 1 {
                Button {
                    Haptics.tap()
                    showAll = true
                } label: {
                    Label("All Macs", systemImage: "rectangle.grid.1x2")
                }
            }
        } label: {
            buttonFace { Image(systemName: currentMac?.symbol ?? "desktopcomputer") }
        }
        .menuStyle(.button)
        .buttonStyle(PressStyle())
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(currentMac?.name ?? "Mac")
    }

    private var targetMenu: some View {
        Menu {
            Picker("Show", selection: targetSelection) {
                Section("Displays") {
                    ForEach(bridge.displays) { target in
                        Label(target.title, systemImage: target.symbol ?? "display").tag(target.id)
                    }
                }
                Section("Windows") {
                    ForEach(bridge.windows) { target in
                        Label { Text(target.title) } icon: { bridge.iconImage(for: target) }.tag(target.id)
                    }
                }
            }
            .pickerStyle(.inline)
            if bridge.showingWindow {
                Button("Close Window", systemImage: "xmark", role: .destructive) {
                    Haptics.press()
                    bridge.closeWindow()
                }
            }
        } label: {
            buttonFace {
                if let target = bridge.currentTarget {
                    bridge.iconImage(for: target).resizable().scaledToFit().padding(target.icon == nil ? 3 : 0)
                } else {
                    Image(systemName: "macwindow")
                }
            }
        }
        .menuStyle(.button)
        .buttonStyle(PressStyle())
        .glassEffect(.regular.interactive(), in: .circle)
        .simultaneousGesture(TapGesture().onEnded { bridge.refreshTargets() })
        .accessibilityLabel(bridge.currentTitle)
    }

    private var targetSelection: Binding<String> {
        Binding(get: { bridge.current ?? "" }, set: { id in
            Haptics.tap()
            bridge.select(id)
        })
    }

    /// One row in three glass sections. The ends stay put; the middle scrolls. Only keys the iOS
    /// keyboard can't type belong here. While it's open, the bar drops what typing doesn't need:
    /// the Mac-wide shortcuts, and Return, which the keyboard has.
    private var keyBar: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 4) {
                HStack(spacing: 0) {
                    KeyButton(symbol: typing ? "keyboard.chevron.compact.down" : "keyboard", label: "Keyboard") {
                        typing.toggle()
                    }
                    KeyButton(symbol: "clipboard", label: "Paste from iPhone") {
                        if let text = UIPasteboard.general.string { bridge.type(text) }
                    }
                }
                .keySection(keys: 2)

                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Mod.allCases) { mod in
                            ModifierKey(mod: mod, state: bridge.mods[mod] ?? .off) { bridge.cycle(mod) }
                        }
                        KeyButton(text: "esc") { bridge.key("escape") }
                        KeyButton(symbol: "arrow.right.to.line", label: "Tab") { bridge.key("tab") }
                        if !typing {
                            KeyButton(symbol: "square.on.square", label: "Switch app") { bridge.key("tab", ["cmd"]) }
                            KeyButton(symbol: "magnifyingglass", label: "Spotlight") { bridge.key("space", ["cmd"]) }
                            KeyButton(symbol: "rectangle.3.group", label: "Mission Control") { bridge.key("up", ["ctrl"]) }
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .scrollIndicators(.hidden)
                // Fade the ends, so it's clear there's more to scroll to.
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                             .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                     startPoint: .leading, endPoint: .trailing))
                .padding(.vertical, 3)
                .glassEffect(.regular, in: .capsule)

                HStack(spacing: 0) {
                    ArrowStick(send: { bridge.key($0) }, pad: $arrowPad, pinned: $arrowsPinned)
                    if !typing {
                        KeyButton(symbol: "return", label: "Return") { bridge.key("enter") }
                    }
                }
                .keySection(keys: typing ? 1 : 2)
            }
            .animation(.snappy(duration: 0.25), value: typing)
        }
        // Above the bar, over the arrow key's corner, so the finger on the key doesn't hide it.
        .overlay(alignment: .topTrailing) {
            if arrowsPinned || arrowPad != nil {
                ArrowPad(direction: arrowPad, send: arrowsPinned ? { bridge.key($0) } : nil)
                    .offset(y: -(ArrowPad.height + 8))
                    .padding(.trailing, typing ? 0 : KeyBar.key)
                    .transition(.scale(scale: 0.7, anchor: .bottom).combined(with: .opacity))
                    .allowsHitTesting(arrowsPinned)
            }
        }
        .animation(.snappy(duration: 0.15), value: arrowsPinned || arrowPad != nil)
    }

    // MARK: Actions

    private var macSelection: Binding<String> {
        Binding(get: { serverURL }, set: { open($0) })
    }

    /// The list of Macs: from this Mac's page, or from any other that answers.
    private func refreshMacs() async {
        for url in [serverURL] + macs.map(\.url) {
            if let fresh = await Mac.fetch(from: url) {
                if fresh != macs, let data = try? JSONEncoder().encode(fresh) { savedMacs = data }
                return
            }
        }
    }

    /// `chapscreen://mac?name=<name>` opens that Mac. A name the saved list lacks shows the list of
    /// Macs and waits for a fresh one; a link with no name, or a name no list has, stays on the list.
    private func follow(_ url: URL) {
        guard let link = MacLink(url) else { return }
        waitingLink = nil
        if let mac = macs.first(where: { link.names($0.name) }) {
            openLinked(mac)
        } else {
            showAll = true
            if link.name != nil { waitingLink = link }
        }
    }

    private func findLinkedMac() async {
        guard let link = waitingLink else { return }
        await refreshMacs()
        guard !Task.isCancelled, waitingLink == link else { return }
        waitingLink = nil
        if let mac = macs.first(where: { link.names($0.name) }) { openLinked(mac) }
    }

    /// Leaving the list starts the single view over, so it resets as a tile tap does. A link to the
    /// Mac already showing keeps its stream.
    private func openLinked(_ mac: Mac) {
        let fromList = showAll
        showAll = false
        open(mac.url, force: fromList)
    }

    private func open(_ url: String, force: Bool = false) {
        waitingLink = nil
        guard force || url != serverURL || loadError != nil else { return }
        Haptics.tap()
        serverURL = url
        loadError = nil
        bridge.reset()
        reloadToken += 1
    }

    private func sendInsets() {
        if barsHidden {
            bridge.setInsets(top: safeArea.minY, bottom: safeArea.maxY, visible: safeArea.maxY)
            return
        }
        // A filled video reaches down to the key bar, which rides above the keyboard.
        bridge.setInsets(top: topEdge + 8, bottom: bottomEdge - 8, visible: bottomEdge)
    }

    /// The first run, before any Mac's page has answered: one Mac's serve URL, after which the
    /// app reads the rest from that Mac's macs.json.
    private var connectView: some View {
        urlPanel(symbol: "laptopcomputer", title: "Connect to a Mac",
                 detail: "Enter a Mac's serve address, such as https://mymac.example.ts.net/. The app finds the rest of your Macs from there.",
                 button: "Connect")
    }

    private func errorView(_ message: String) -> some View {
        urlPanel(symbol: "laptopcomputer.trianglebadge.exclamationmark", title: "Can't reach the Mac",
                 detail: "\(message)\nCheck that Tailscale is connected on this phone.", button: "Retry")
    }

    private func urlPanel(symbol: String, title: String, detail: String, button: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    ForEach(macs) { mac in
                        Button(mac.name) { open(mac.url) }
                            .buttonStyle(.glass)
                    }
                }
            }
            TextField("Server URL", text: $draftURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.footnote.monospaced())
                .padding(10)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            Button(button) {
                let typed = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                serverURL = typed.isEmpty || typed.contains("://") ? typed : "https://" + typed
                loadError = nil
                bridge.reset()
                reloadToken += 1
            }
            .buttonStyle(.glassProminent)
        }
        .padding(24)
        .frame(maxWidth: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(20)
        .onAppear { draftURL = serverURL }
    }
}

/// The icon area shared by every top-bar button, so plain buttons and menus match in size.
func buttonFace<Face: View>(@ViewBuilder _ icon: () -> Face) -> some View {
    icon()
        .symbolVariant(.none)
        .font(.system(size: 16, weight: .medium))
        .frame(width: 26, height: 26)
        // The key bar is 46 points tall (40-point keys plus 3 points above and below); match it.
        .frame(width: 46, height: 46)
        .contentShape(.circle)
}

/// A small round glass button for the top bar.
struct CircleButton<Content: View>: View {
    let label: String
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        Button(action: action) { buttonFace(content) }
            .buttonStyle(PressStyle())
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(label)
    }
}

/// One key on the key bar: an icon or short label that sends a key to the Mac.
struct KeyButton: View {
    var symbol: String?
    var text: String?
    var label: String?
    let action: () -> Void

    init(symbol: String, label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    init(text: String, action: @escaping () -> Void) {
        self.text = text
        self.action = action
    }

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                } else if let text {
                    Text(text).font(.system(size: 15, weight: .semibold))
                }
            }
            .symbolVariant(.none)
            .frame(minWidth: KeyBar.key, maxWidth: .infinity, minHeight: 40)
            .contentShape(.rect)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label ?? text ?? "")
    }
}

enum KeyBar {
    /// Each key's width; a section is this per key plus 3 points of padding at each end.
    static let key: CGFloat = 36
}

extension View {
    /// A fixed-width glass section of the key bar. One key makes a circle the bar's height.
    func keySection(keys: Int) -> some View {
        frame(width: keys == 1 ? 40 : CGFloat(keys) * KeyBar.key)
            .padding(3)
            .glassEffect(.regular, in: .capsule)
    }
}

/// ⌘ ⌥ ⌃ ⇧: a light fill while held for the next key or click, solid white while locked.
struct ModifierKey: View {
    let mod: Mod
    let state: ModState
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Text(mod.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(state == .locked ? Color.black : .white)
                .frame(minWidth: KeyBar.key, minHeight: 40)
                .background {
                    if state != .off {
                        Circle()
                            .fill(.white.opacity(state == .locked ? 0.92 : 0.28))
                            .padding(3)
                    }
                }
                .contentShape(.rect)
                .animation(.snappy(duration: 0.15), value: state)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(mod.name)
        .accessibilityValue(state == .off ? "off" : state == .once ? "on for the next key" : "locked")
    }
}

/// The four arrow keys in one key, which works like the iOS keyboard's trackpad. Touching it shows
/// a pad of arrows above the bar. Each 16 points of sliding presses the arrow in that direction
/// once, so short moves step precisely. Sliding two steps out and holding still keeps pressing.
/// A tap pins the pad open.
/// The key sits near the bottom of the screen, so a slide down has only about 50 points of room.
struct ArrowStick: View {
    let send: (String) -> Void
    /// Set while touched, to the last arrow pressed ("" before the first). The key bar draws the pad.
    @Binding var pad: String?
    /// Tapping the key without sliding pins the pad open as four keys, or closes it.
    @Binding var pinned: Bool
    @State private var touching = false
    @State private var stepped = false
    /// Where the next step counts from, as a translation from the touch-down point.
    @State private var anchor = CGSize.zero
    @State private var repeating: Task<Void, Never>?

    private static let step: CGFloat = 16
    private static let repeatDistance: CGFloat = 2 * step

    var body: some View {
        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(pinned ? Color.black : .white)
            .frame(minWidth: KeyBar.key, maxWidth: .infinity, minHeight: 40)
            .background {
                if pinned { Circle().fill(.white).padding(3) }
                else if touching { Circle().fill(.white.opacity(0.2)).padding(3) }
            }
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !touching {
                            touching = true
                            anchor = .zero
                            stepped = false
                            pad = ""
                            Haptics.tap()
                        }
                        follow(drag.translation)
                    }
                    .onEnded { drag in
                        touching = false
                        pad = nil
                        let t = drag.translation
                        if !stepped, max(abs(t.width), abs(t.height)) < 10 {
                            pinned.toggle()
                            Haptics.press()
                        }
                        repeating?.cancel()
                        repeating = nil
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Arrow keys")
            .accessibilityAction(named: "Up") { send("up") }
            .accessibilityAction(named: "Down") { send("down") }
            .accessibilityAction(named: "Left") { send("left") }
            .accessibilityAction(named: "Right") { send("right") }
    }

    private func follow(_ t: CGSize) {
        var moved = false
        while true {
            let dx = t.width - anchor.width, dy = t.height - anchor.height
            guard max(abs(dx), abs(dy)) >= Self.step else { break }
            // One axis per step. The other axis starts over, so drift while sliding sideways
            // doesn't add up to a stray up or down.
            if abs(dx) >= abs(dy) {
                anchor.width += dx > 0 ? Self.step : -Self.step
                anchor.height = t.height
                press(dx > 0 ? "right" : "left")
            } else {
                anchor.height += dy > 0 ? Self.step : -Self.step
                anchor.width = t.width
                press(dy > 0 ? "down" : "up")
            }
            moved = true
            stepped = true
        }
        guard moved else { return }
        repeating?.cancel()
        repeating = nil
        // Far from where the finger went down: keep pressing while it holds still there.
        guard let d = pad else { return }
        let out = d == "up" ? -t.height : d == "down" ? t.height : d == "left" ? -t.width : t.width
        guard out >= Self.repeatDistance else { return }
        repeating = Task {
            try? await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled {
                send(d)
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    private func press(_ d: String) {
        pad = d
        Haptics.tap()
        send(d)
    }
}

/// The arrows shown above the arrow key while it's touched, with the last one pressed lit.
/// The arrows above the key bar. While the arrow key is touched they show which arrow it last
/// pressed. Pinned (`send` set), they are keys: tap for one press, hold to repeat.
struct ArrowPad: View {
    let direction: String?
    var send: ((String) -> Void)?
    static let cell: CGFloat = 42
    /// Three rows, two 2-point gaps and 8 points of padding at each end.
    static let height: CGFloat = 3 * cell + 2 * 2 + 16

    var body: some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            GridRow { gap; arrow("up"); gap }
            GridRow { arrow("left"); gap; arrow("right") }
            GridRow { gap; arrow("down"); gap }
        }
        .padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
    }

    private var gap: some View { Color.clear.frame(width: 1, height: 1) }

    private func arrow(_ d: String) -> some View {
        PadArrow(direction: d, lit: direction == d, send: send)
    }
}

struct PadArrow: View {
    let direction: String
    let lit: Bool
    let send: ((String) -> Void)?
    @State private var held = false
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        let on = lit || held
        Image(systemName: "arrow.\(direction)")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(on ? Color.black : .white)
            .frame(width: ArrowPad.cell, height: ArrowPad.cell)
            .background { if on { Circle().fill(.white) } }
            .contentShape(.circle)
            .animation(.snappy(duration: 0.1), value: on)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard let send, !held else { return }
                        held = true
                        Haptics.tap()
                        send(direction)
                        repeating = Task {
                            try? await Task.sleep(for: .milliseconds(420))
                            while !Task.isCancelled {
                                send(direction)
                                try? await Task.sleep(for: .milliseconds(90))
                            }
                        }
                    }
                    .onEnded { _ in
                        held = false
                        repeating?.cancel()
                        repeating = nil
                    },
                isEnabled: send != nil
            )
            .accessibilityLabel(direction.capitalized + " arrow")
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.spring(duration: 0.18), value: configuration.isPressed)
    }
}

enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    static func tap() { light.impactOccurred() }
    static func press() { medium.impactOccurred() }
}

/// Every Mac's screen at once: one column in portrait, where a 16:10 screen is widest, and side by
/// side in landscape, two to a row from four tiles up. Each tile is the Mac's own page in its own web
/// view, asking for the Mac's small stream of its main display (480 px at 5 fps), with its load per
/// core and free memory. A tap opens that Mac's full stream.
struct AllMacsView: View {
    let macs: [Mac]
    let onOpen: (Mac) -> Void

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let perRow = landscape ? (macs.count >= 4 ? 2 : max(1, macs.count)) : 1
            let rows = stride(from: 0, to: macs.count, by: perRow).map { Array(macs[$0..<min($0 + perRow, macs.count)]) }
            VStack(spacing: 6) {
                ForEach(rows, id: \.first?.id) { row in
                    HStack(spacing: 6) {
                        ForEach(row) { mac in
                            MacTile(mac: mac) { onOpen(mac) }
                        }
                    }
                }
            }
        }
        .padding(6)
        .background(Color.black.ignoresSafeArea())
    }
}

struct MacTile: View {
    let mac: Mac
    let onTap: () -> Void
    @State private var bridge = Bridge()
    @State private var loadError: String?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            if let url = URL(string: mac.url + "?thumb=1") {
                PageView(url: url, reloadToken: 0, bridge: bridge, loadError: $loadError)
                    .allowsHitTesting(false)
            }
            if let loadError {
                Text(loadError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 8) {
                Label(mac.name, systemImage: mac.symbol)
                    .font(.footnote.weight(.semibold))
                if let load = bridge.load {
                    Text(load, format: .number.precision(.fractionLength(1)))
                        .foregroundStyle(load >= 4 ? .red : load >= 2 ? .orange : .primary)
                }
                if let memory = bridge.memory {
                    Text("\(Int(memory.rounded())) GB")
                        .foregroundStyle(memory < 8 ? .red : memory < 16 ? .orange : .secondary)
                }
            }
            .font(.footnote.monospacedDigit())
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            .padding(8)
        }
        .clipShape(.rect(cornerRadius: 14))
        .contentShape(.rect)
        .onTapGesture {
            Haptics.tap()
            onTap()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Open \(mac.name)")
        .accessibilityAddTraits(.isButton)
    }
}
