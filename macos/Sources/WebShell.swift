import AppKit
import WebKit

/*
 * Mahfin in the system's own WebKit, with the bridge to the player.
 *
 * Security, carried over from the Qt shell's 1.1.1 lock-down (and stricter):
 *  - The window stays on Mahfin's addresses. Anything else a link or redirect
 *    tries to load is refused; a link the person clicked opens in their
 *    browser (http/https only).
 *  - The bridge script is injected into the main frame only, and a message is
 *    answered only when it comes from the main frame on a trusted origin — so
 *    a frame, or a page the window was somehow pushed to, gets nothing.
 *  - mpv commands from the page are allowlisted (MpvPlayer.userCommand).
 */
final class WebShell: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    private let player: MpvPlayer
    /// AirPlay is a hand-over to an AVPlayer: mpv's picture cannot be sent.
    private var airplay: AirPlayCaster!
    private weak var window: NSWindow?
    private var cursorHidden = false
    private let content: WKUserContentController
    private let bridgeSource: String
    private let version: String
    private let deviceName: String
    /// The player page is showing: the title bar lies over the film and fades with its controls.
    private var onPlayerPage = false
    /// What the page last asked for: its controls (and so the title bar) hidden.
    private var pageChromeHidden = false
    private var titlebarWanted = true
    /// Native pages (Sources/Native): what the page reports, and its answers.
    var onNativeRoute: (([String: Any]) -> Void)?
    var onNativeOverlay: ((Bool) -> Void)?
    var onNativeLibraryChanged: (() -> Void)?

    static let startURL = URL(string: "https://mahfin.online/")!

    init(player: MpvPlayer, window: NSWindow) {
        self.player = player
        self.window = window

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.preferences.isFraudulentWebsiteWarningEnabled = true

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        // The update prompt picks the download from this: "Darwin" says Mac,
        // and x86_64 says Intel (anything else is Apple silicon). Set on the
        // configuration, which WebKit copies when the view is created.
        #if arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "arm64"
        #endif
        config.applicationNameForUserAgent = "Version/17.0 Safari/605.1.15 MahfinDesktop/\(version) (Darwin; \(arch))"

        let content = WKUserContentController()
        config.userContentController = content
        self.content = content
        self.version = version
        deviceName = Host.current().localizedName ?? "Mac"
        let bridgeURL = Bundle.main.url(forResource: "Bridge", withExtension: "js")
        bridgeSource = bridgeURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        installBridgeScript()
        content.add(WeakHandler(self), name: "mahfin")

        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Transparent, so the video drawn underneath shows through the player page.
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        if #available(macOS 13.3, *) { webView.isInspectable = true }
        webView.allowsBackForwardNavigationGestures = false

        player.onSignal = { [weak self] name, args in self?.emit("player", name, args) }
        airplay = AirPlayCaster(host: webView)
        airplay.onSignal = { [weak self] name, args in self?.emit("airplay", name, args) }
    }

    func start() {
        webView.load(URLRequest(url: WebShell.startURL))
    }

    /*
     * The bridge, with what the window is like *now*.
     *
     * Its `fullscreen` was the window's state at launch, handed to every page
     * after: the next episode is a page load, so a film watched fullscreen
     * opened its next episode in a page that believed the window was not
     * fullscreen. The button showed "enter", and Esc and the button did nothing
     * the first time. Rebuilt whenever the window changes, so the next document
     * starts with the truth.
     */
    private func installBridgeScript() {
        let info: [String: Any] = [
            "version": version,
            "deviceName": deviceName,
            "fullscreen": window?.styleMask.contains(.fullScreen) ?? false,
        ]
        let infoJSON = (try? JSONSerialization.data(withJSONObject: info)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        content.removeAllUserScripts()
        content.addUserScript(WKUserScript(
            source: "window.__mahfinInfo = \(infoJSON);\n\(bridgeSource)",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true))
    }

    // MARK: Trust

    static func isTrusted(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return false
        }
        let hosts: Set<String> = ["mahfin.online", "www.mahfin.online", "jf.mahfin.online"]
        switch scheme {
        case "https": return hosts.contains(host) && (url.port ?? 443) == 443
        // Plain http only as the way in; the edge redirects it to https.
        case "http":
            if hosts.contains(host) { return (url.port ?? 80) == 80 }
            return host == "192.168.29.96" && (url.port == 8096 || url.port == 8098)
        case "about": return url.absoluteString == "about:blank"
        default: return false
        }
    }

    private static func openExternally(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        if WebShell.isTrusted(url) || action.targetFrame?.isMainFrame == false && url?.scheme == "about" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        NSLog("Blocked navigation to %@", url?.host ?? "?")
        if action.navigationType == .linkActivated && action.targetFrame?.isMainFrame != false {
            WebShell.openExternally(url)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // Every page load stops playback: the player page's own `pagehide` stop
        // can be lost with the document (the Qt shell did the same). A film on
        // the television is left playing; only its menu, if open, goes.
        player.stop()
        setCursorVisible(true)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        let url = webView.url
        onPlayerPage = WebShell.isTrusted(url) && (url?.path.hasPrefix("/play/") ?? false)
        applyPlayerChrome()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Again once the document is complete: at commit it may not have its root yet.
        applyTitlebarInset()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showOffline(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    /// target=_blank and window.open: the browser, never a second window here.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        WebShell.openExternally(action.request.url)
        return nil
    }

    /*
     * The microphone, for a watch party's voice call.
     *
     * macOS asks the person itself, once, for the app; this only spares them
     * WebKit's second question about a website, in an app with one website.
     * The camera is refused: nothing in Mahfin uses it.
     */
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        var from = URLComponents()
        from.scheme = origin.protocol
        from.host = origin.host
        if origin.port != 0 { from.port = origin.port }
        let allowed = type == .microphone && frame.isMainFrame && WebShell.isTrusted(from.url)
        decisionHandler(allowed ? .grant : .deny)
    }

    private func showOffline(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
        html,body{margin:0;height:100%;background:#08080a;color:#e8e8ef;font:15px/1.5 -apple-system,sans-serif}
        main{display:grid;place-items:center;height:100%;text-align:center}
        button{margin-top:16px;padding:10px 18px;border-radius:10px;border:0;background:#e8b54a;color:#2a1e08;font-weight:600}
        </style></head><body><main><div><h2>Mahfin isn't answering</h2>
        <p>Check the internet connection and try again.</p>
        <button onclick="location.href='\(WebShell.startURL.absoluteString)'">Try again</button></div></main></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    // MARK: Bridge

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        let originURL = URL(string: "\(origin.protocol)://\(origin.host)\(origin.port > 0 ? ":\(origin.port)" : "")")
        guard frame.isMainFrame, WebShell.isTrusted(originURL) else {
            NSLog("Ignored a bridge message from %@", origin.host)
            return
        }
        guard let body = message.body as? [String: Any],
              let object = body["object"] as? String,
              let method = body["method"] as? String else { return }
        let args = body["args"] as? [Any] ?? []
        dispatch(object, method, args)
    }

    private func dispatch(_ object: String, _ method: String, _ a: [Any]) {
        func num(_ i: Int) -> Double { (a.count > i ? a[i] as? NSNumber : nil)?.doubleValue ?? 0 }
        func bool(_ i: Int) -> Bool { (a.count > i ? a[i] as? NSNumber : nil)?.boolValue ?? false }
        func str(_ i: Int) -> String { a.count > i ? (a[i] as? String ?? "") : "" }
        func any(_ i: Int) -> Any { a.count > i ? a[i] : NSNull() }

        switch (object, method) {
        case ("player", "load"):
            player.load(url: str(0),
                        options: (a.count > 1 ? a[1] as? [String: Any] : nil) ?? [:],
                        audio: any(3), subtitle: any(4))
        case ("player", "seekTo"): player.seekTo(ms: num(0))
        case ("player", "play"): player.play()
        case ("player", "pause"): player.pause()
        case ("player", "stop"): player.stop()
        case ("player", "setVolume"): player.setVolume(num(0))
        case ("player", "setMuted"): player.setMuted(bool(0))
        case ("player", "setPlaybackRate"): player.setPlaybackRate(num(0))
        case ("player", "setAudioStream"): player.setAudioStream(any(0))
        case ("player", "setSubtitleStream"): player.setSubtitleStream(any(0))
        case ("player", "userCommand"): player.userCommand(str(0))
        case ("player", "setVideoRectangle"): break   // always the whole window
        case ("airplay", "start"):
            airplay.start(url: str(0), startMs: num(1), title: str(2),
                          rect: (a.count > 3 ? a[3] as? [String: Any] : nil) ?? [:])
        case ("airplay", "play"): airplay.play()
        case ("airplay", "pause"): airplay.pause()
        case ("airplay", "seekTo"): airplay.seekTo(ms: num(0))
        case ("airplay", "stop"): airplay.stop()
        case ("system", "openExternalUrl"):
            let url = URL(string: str(0))
            // The update prompt's button. Anything else goes to the browser.
            if let url, Updater.shared.start(url, over: webView.window) { break }
            WebShell.openExternally(url)
        case ("window", "setCursorVisibility"): setCursorVisible(bool(0))
        case ("window", "setFullscreen"): setFullscreen(bool(0))
        case ("native", "route"): if let d = a.first as? [String: Any] { onNativeRoute?(d) }
        case ("native", "overlay"): onNativeOverlay?(bool(0))
        case ("native", "libraryChanged"): onNativeLibraryChanged?()
        default:
            NSLog("bridge: no %@.%@", object, method)
        }
    }

    private func emit(_ object: String, _ name: String, _ args: [Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: args),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__mahfinEmit && window.__mahfinEmit('\(object)','\(name)',\(json))")
    }

    /// `window.__mahfinNav[method](arg)` in the page; the argument is passed as
    /// JSON so no value can break out of the call.
    func callNav(_ method: String, _ arg: String?) {
        guard method.allSatisfy({ $0.isLetter }) else { return }
        var argJSON = ""
        if let arg {
            if arg == "true" || arg == "false" {
                argJSON = arg
            } else if let data = try? JSONSerialization.data(withJSONObject: [arg]),
                      let json = String(data: data, encoding: .utf8) {
                argJSON = String(json.dropFirst().dropLast())
            }
        }
        webView.evaluateJavaScript("window.__mahfinNav && window.__mahfinNav.\(method)(\(argJSON))")
    }

    // MARK: Window

    func fullscreenChanged(_ on: Bool) {
        webView.evaluateJavaScript("window.__mahfinFullscreen && window.__mahfinFullscreen(\(on))")
        installBridgeScript()
        // Fullscreen hides the title bar itself (and shows it with the menu
        // bar); back in a window, it follows the controls again.
        setTitlebarShown(on || !pageChromeHidden)
        applyTitlebarInset()
    }

    // MARK: Title bar over the film

    /*
     * On the player page the window's title bar lies over the film and fades
     * with the controls, as QuickTime and IINA do, so a film in a window fills
     * it like a fullscreen one (owner, 2026-12-08). Everywhere else the window
     * is the ordinary one, because the web app's top bar sits under the title
     * bar there. The page's top edge moves down by the bar's height through
     * `--safe-t`, the variable every top-anchored part of the player already
     * uses, so the Back button is never under the traffic lights.
     */
    private func applyPlayerChrome() {
        guard let window else { return }
        if onPlayerPage != window.styleMask.contains(.fullSizeContentView) {
            if onPlayerPage { window.styleMask.insert(.fullSizeContentView) } else { window.styleMask.remove(.fullSizeContentView) }
            window.titlebarAppearsTransparent = onPlayerPage
            window.titleVisibility = onPlayerPage ? .hidden : .visible
        }
        if !onPlayerPage {
            pageChromeHidden = false
            setTitlebarShown(true)
        }
        applyTitlebarInset()
    }

    private func applyTitlebarInset() {
        guard let window else { return }
        let overlaid = onPlayerPage && !window.styleMask.contains(.fullScreen)
        let inset = overlaid ? max(0, window.frame.height - window.contentLayoutRect.height) : 0
        let js = inset > 0
            ? "document.documentElement && document.documentElement.style.setProperty('--safe-t','\(Int(inset.rounded()))px')"
            : "document.documentElement && document.documentElement.style.removeProperty('--safe-t')"
        webView.evaluateJavaScript(js)
    }

    /// Faded, then hidden outright: a transparent close button would still take a click.
    private func setTitlebarShown(_ shown: Bool) {
        titlebarWanted = shown
        guard let bar = window?.standardWindowButton(.closeButton)?.superview else { return }
        if shown {
            bar.isHidden = false
            guard bar.alphaValue < 1 else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                bar.animator().alphaValue = 1
            }
        } else {
            guard !bar.isHidden, bar.alphaValue > 0 else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                bar.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                if self?.titlebarWanted == false { bar.isHidden = true }
            })
        }
    }

    private func setFullscreen(_ on: Bool) {
        guard let window, window.styleMask.contains(.fullScreen) != on else { return }
        window.toggleFullScreen(nil)
    }

    /// Hidden only while this window is in front; a hide never outlives the page.
    func setCursorVisible(_ visible: Bool) {
        // The page hides its pointer exactly when it hides its controls, so the
        // title bar goes with them (in a window; fullscreen has its own).
        pageChromeHidden = !visible
        if onPlayerPage, let window, !window.styleMask.contains(.fullScreen) {
            setTitlebarShown(visible)
        }
        if visible {
            if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        } else if !cursorHidden, window?.isKeyWindow == true {
            NSCursor.hide()
            cursorHidden = true
        }
    }
}

/// WKUserContentController keeps its handler alive; this keeps the shell from leaking.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}
