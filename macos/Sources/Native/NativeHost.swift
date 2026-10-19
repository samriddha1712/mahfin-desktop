import AppKit
import Network
import WebKit

/*
 * Puts native pages and the web app in one window.
 *
 * Layers, bottom to top: the video (mpv), the native pages, the web view. On a
 * native route the web view is cut down to the top bar — transparent, so the
 * page's artwork runs under the bar as it does on the web — and the native page
 * fills the window. A dialog from the bar, or any web page, gets the web view
 * the whole window back.
 *
 * The web app owns navigation (see NativeRoute). A click on a native card shows
 * its page at once and asks the router to follow; a route report from before
 * the click is ignored, so the page never flickers back.
 *
 * The session is kept in the Keychain, so a cold launch can draw the home page
 * from its kept data straight away instead of waiting for the web app to boot.
 */
@MainActor
final class NativeHost {
    let root = NativeRootView()
    private weak var webView: WKWebView?
    private weak var container: NSView?
    private var ctx: NativeContext?
    private var session: NativeSession?
    /// The session as the web last reported it; `session` may be the same
    /// person on the configured address because the reported route did not
    /// answer (the home route, away from home).
    private var reported: NativeSession?
    private var routeCheck = 0
    private let pathMonitor = NWPathMonitor()
    private var current: ScreenView?
    private var cache: [NativeRoute: ScreenView] = [:]
    private var recent: [NativeRoute] = []
    private var barHeight: CGFloat = 64
    /// The web app's shell and theme ("topbar/goldenhour", "board/ios"), kept
    /// for the next launch so a kept session's first page is drawn in it.
    private var look = UserDefaults.standard.string(forKey: "mahfin.native.look") ?? "topbar/goldenhour"
    private var shell: String { String(look.split(separator: "/").first ?? "topbar") }
    private var webMode = WebMode.full
    private var overlay = false
    private var pending: (path: String, at: Date)?
    private let support = PillButton("Support", style: .glass, height: 44, fontSize: 14)
    /// The bar's glass. The web bar's own backdrop blur cannot reach the native
    /// page under it, so once the page scrolls the app blurs that strip itself.
    private let barBlur = NSVisualEffectView()
    /// Calls `window.__mahfinNav[method](arg)` in the page.
    var callNav: ((String, String?) -> Void)?
    /// The one host, for dev builds' scripted checks.
    static weak var shared: NativeHost?

    enum WebMode { case full, bar }

    init(container: NSView, webView: WKWebView) {
        self.container = container
        self.webView = webView
        root.isHidden = true
        root.frame = container.bounds
        root.autoresizingMask = [.width, .height]
        support.action = { [weak self] in self?.callNav?("openSupport", nil) }
        barBlur.material = .headerView
        barBlur.blendingMode = .withinWindow
        barBlur.state = .active
        barBlur.appearance = NSAppearance(named: .darkAqua)
        barBlur.alphaValue = 0
        root.addSubview(barBlur)
        root.addSubview(support)
        root.onLayout = { [weak self] in self?.layoutSupport() }
        root.onBack = { [weak self] in self?.callNav?("back", nil) }
        root.onForward = { [weak self] in self?.webView?.goForward() }
        Theme.registerFonts()
        NativeHost.shared = self
        // A kept session draws the home page before the web app has booted.
        Theme.use(String(look.split(separator: "/").last ?? "goldenhour"))
        if drawsNatively(look), let kept = Keychain.loadSession() {
            adoptReported(kept)
            show(.home, animated: false)
        }
        // Leaving the house (or coming back): the home route stops (or starts)
        // answering, so check again which one to use.
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.settleRoute() }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }

    // MARK: From the web app

    /// Whether `look`'s shell is one drawn natively.
    private func drawsNatively(_ look: String) -> Bool {
        WebRouteState.nativeShells.contains(String(look.split(separator: "/").first ?? ""))
    }

    /// The last report, for dev builds' theme-switch check (`debugLook`).
    private var lastState: WebRouteState?

    /// For dev builds: the last report again, under another shell and theme.
    func debugLook(_ look: String) {
        guard var s = lastState else { return }
        let parts = look.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return }
        s.shell = parts[0]
        s.theme = parts[1]
        s.barHeight = parts[0] == "board" ? 72 : 64
        route(s)
    }

    func route(_ state: WebRouteState) {
        lastState = state
        let look = state.shell + "/" + state.theme
        if look != self.look {
            // A new theme: every kept page was drawn in the old one's colours
            // (and the home page's top differs by shell), so build them again.
            self.look = look
            UserDefaults.standard.set(look, forKey: "mahfin.native.look")
            Theme.use(state.theme)
            ctx?.shell = state.shell
            if currentActive { current?.deactivate() }
            currentActive = false
            cache.values.forEach { $0.removeFromSuperview() }
            cache.removeAll()
            current = nil
            recent.removeAll()
            setBarGlass(false)
            root.needsLayout = true
        }
        barHeight = CGFloat(state.barHeight)
        if let s = state.session {
            if s != reported { adoptReported(s) }
            ctx?.downloadsConfigured = state.downloads
            Keychain.saveSession(state.rawSession)
        } else if state.path.hasPrefix("/login") {
            // Signed out: forget everything, show the web sign-in.
            Keychain.clearSession()
            session = nil
            reported = nil
            ctx = nil
            cache.values.forEach { $0.removeFromSuperview() }
            cache.removeAll()
            current = nil
        }
        if let p = pending {
            if state.path == p.path || Date().timeIntervalSince(p.at) > 3 {
                pending = nil
            } else {
                return   // a report from before the click that started `pending`
            }
        }
        if let r = state.nativeRoute {
            show(r, animated: true)
        } else {
            hideNative()
        }
    }

    /// Titles arrived or left (the web app heard Jellyfin say so): the page on
    /// screen reloads now. Kept pages reload anyway when they are shown again.
    func libraryChanged() {
        if currentActive { current?.libraryChanged() }
    }

    func overlayChanged(_ open: Bool) {
        overlay = open
        if open { Hover.endAll() }
        applyWebFrame()
    }

    // MARK: Navigation from native pages

    /// Goes to `path`: a native page at once, anything else when the web loads it.
    func open(_ path: String) {
        // The player takes the whole window at once: it is drawn by mpv under a
        // transparent web page, and nothing native may sit in between.
        if path.hasPrefix("/play/") {
            pending = (path, Date())
            hideNative()
        }
        if NativeRoute(path: path) != nil, session != nil {
            pending = (path, Date())
            if let r = NativeRoute(path: path) { show(r, animated: true) }
        }
        callNav?("push", path)
    }

    // MARK: Screens

    /// Takes the session the web reported, then makes sure its route answers.
    private func adoptReported(_ s: NativeSession) {
        reported = s
        adopt(s)
        settleRoute()
    }

    /// Uses the reported route if it answers, else the configured address —
    /// the home route only connects on the home network, and a session kept
    /// from home must not leave every page blank everywhere else.
    private func settleRoute() {
        guard let r = reported, r.server != r.configuredServer else { return }
        routeCheck += 1
        let token = routeCheck
        Task { @MainActor [weak self] in
            let ok = await NativeHost.answers(r.server)
            guard let self, token == self.routeCheck, self.reported == r else { return }
            let want = ok ? r : r.on(r.configuredServer)
            guard want != self.session else { return }
            NSLog("Mahfin: %@ %@, using %@", r.server.host ?? "?", ok ? "answers" : "does not answer", want.server.host ?? "?")
            let route = self.recent.last
            let showing = !self.root.isHidden
            self.adopt(want)
            if showing, let route { self.show(route, animated: false) }
        }
    }

    var debugContext: NativeContext? { ctx }

    /// For dev builds' checks: the route reported and the route in use.
    var debugRoute: String {
        "reported=\(reported?.server.host ?? "-") using=\(session?.server.host ?? "-") configured=\(session?.configuredServer.host ?? "-")"
    }

    /// One small public request, two seconds at most.
    private static func answers(_ server: URL) async -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 2
        config.waitsForConnectivity = false
        let net = URLSession(configuration: config)
        defer { net.finishTasksAndInvalidate() }
        guard let (_, response) = try? await net.data(from: server.appendingPathComponent("System/Info/Public")) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func adopt(_ s: NativeSession) {
        if currentActive { current?.deactivate() }
        currentActive = false
        session = s
        let ctx = NativeContext(session: s) { [weak self] path in self?.open(path) }
        ctx.shell = shell
        ctx.openDialog = { [weak self] spec in self?.callNav?("openDialog", spec) }
        self.ctx = ctx
        cache.values.forEach { $0.removeFromSuperview() }
        cache.removeAll()
        current = nil
        ctx.refreshShared()
    }

    private func screen(for r: NativeRoute) -> ScreenView? {
        if let s = cache[r] { return s }
        guard let ctx else { return nil }
        let s: ScreenView
        switch r {
        case .home: s = HomeScreen(ctx: ctx)
        case .item(let id): s = ItemScreen(id: id, ctx: ctx)
        case .browse(let feed): s = BrowseScreen(feed: feed, ctx: ctx)
        }
        s.onScrolled = { [weak self] scrolled in
            self?.callNav?("setScrolled", scrolled ? "true" : "false")
            self?.setBarGlass(scrolled)
        }
        cache[r] = s
        return s
    }

    /// Whether `current` is awake (activated and not since put to sleep).
    private var currentActive = false

    private func show(_ r: NativeRoute, animated: Bool) {
        guard let next = screen(for: r) else { return }
        let wasHidden = root.isHidden
        root.isHidden = false
        webMode = .bar
        applyWebFrame()
        defer { remember(r) }
        if next === current {
            // Back from a web page (the player, a mood page, sign-in at
            // launch): the page was put to sleep by `hideNative` and is still
            // `current`, so it has to be woken here — 1.3.2 returned early and
            // left the hero's trailer paused and its slides stopped for good.
            if !currentActive {
                next.activate()
                currentActive = true
            }
            return
        }
        // Back to a page still kept: it slides in from the left, like the web.
        let back = recent.contains(r)
        let previous = current
        previous?.deactivate()
        Hover.endAll()
        current = next
        next.frame = root.bounds
        next.autoresizingMask = [.width, .height]
        root.addSubview(next, positioned: .below, relativeTo: barBlur)
        next.activate()
        currentActive = true
        if animated && !wasHidden {
            next.markShown()
            slideIn(next, from: back ? -44 : 44)
        } else {
            next.fadeInIfFirst()
        }
        if let previous {
            previous.removeFromSuperview()
        }
        root.window?.makeFirstResponder(next.scroll)
    }

    private func slideIn(_ v: NSView, from dx: CGFloat) {
        guard let layer = v.layer else { return }
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = dx
        move.toValue = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let group = CAAnimationGroup()
        group.animations = [move, fade]
        group.duration = 0.34
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        layer.add(group, forKey: "slide")
    }

    /// Keeps the home page and the last few pages; drops the rest.
    private func remember(_ r: NativeRoute) {
        recent.removeAll { $0 == r }
        recent.append(r)
        while recent.count > 6 {
            let old = recent.removeFirst()
            if old != .home, cache[old] !== current { cache[old] = nil }
        }
        for key in cache.keys where key != .home && !recent.contains(key) { cache[key] = nil }
    }

    private func hideNative() {
        Hover.endAll()
        if currentActive { current?.deactivate() }
        currentActive = false
        root.isHidden = true
        webMode = .full
        applyWebFrame()
    }

    // MARK: Web view frame

    private func applyWebFrame() {
        guard let webView, let container else { return }
        let full = webMode == .full || overlay
        if full {
            webView.frame = container.bounds
            webView.autoresizingMask = [.width, .height]
        } else {
            // The bar strip at the top of a non-flipped container.
            webView.frame = NSRect(x: 0, y: container.bounds.height - barHeight, width: container.bounds.width, height: barHeight)
            webView.autoresizingMask = [.width, .minYMargin]
        }
    }

    /// The blur behind the web bar: once the page is scrolled under Golden
    /// Hour's bar, always under the board's (`.board-glass-bar` is frosted).
    private func setBarGlass(_ on: Bool) {
        let show = on || shell == "board"
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            barBlur.animator().alphaValue = show ? 1 : 0
        }
    }

    private func layoutSupport() {
        barBlur.frame = NSRect(x: 0, y: 0, width: root.bounds.width, height: barHeight)
        support.sizeToFit()
        support.frame = NSRect(x: root.bounds.width - support.frame.width - 24, y: root.bounds.height - 44 - 24,
                               width: support.frame.width, height: 44)
    }
}

/// The native layer; also catches back/forward from the keyboard and mouse.
final class NativeRootView: FlippedView {
    var onLayout: (() -> Void)?
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer?.backgroundColor = Theme.palette.void.cgColor
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func otherMouseUp(with event: NSEvent) {
        switch event.buttonNumber {
        case 3: onBack?()
        case 4: onForward?()
        default: super.otherMouseUp(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden, event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers {
        case "[": onBack?(); return true
        case "]": onForward?(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }
}

/// The signed-in session, kept for the next cold launch.
///
/// A file readable by this user only, not the Keychain. The builds are
/// ad-hoc signed (there is no paid developer identity), so the Keychain cannot
/// recognise a later launch or a new build as the same app and asked for access
/// on every start. The token is already on disk in WebKit's own storage for the
/// site, unencrypted, so a 0600 file beside it costs nothing in safety.
enum Keychain {
    private static var file: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("online.mahfin.mac", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("session.json")
    }

    static func saveSession(_ dict: [String: Any]?) {
        guard let dict, let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let url = file
        if let old = try? Data(contentsOf: url), old == data { return }
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    static func loadSession() -> NativeSession? {
        guard let data = try? Data(contentsOf: file),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return NativeSession(dict)
    }

    static func clearSession() {
        try? FileManager.default.removeItem(at: file)
    }
}
