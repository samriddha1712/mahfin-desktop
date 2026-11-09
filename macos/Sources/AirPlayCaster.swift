import AppKit
import AVFoundation
import AVKit

/*
 * AirPlay for the player page (`api.airplay`).
 *
 * mpv draws into our own OpenGL layer, and nothing drawn that way can leave over
 * AirPlay short of mirroring the whole screen. So casting is a hand-over: the
 * page passes an HLS address (H.264/AAC, which every Apple TV plays), and an
 * AVPlayer of our own sends it to the television, which then streams it from
 * Mahfin itself. The page pauses mpv and becomes a remote for this player.
 *
 *   start(url, startMs, title, {x, y, width, height})   rect in page points
 *   play() pause() seekTo(ms) stop()
 *
 *   signals: state(active, deviceName)   active false before any route = closed
 *            progress(ms, paused, ended)
 *
 * The route menu is the system's own (AVRoutePickerView), opened in a popover
 * at the page's button. The AVPlayer is muted until it is actually on a
 * television, so choosing nothing never plays the film out of the Mac.
 */
final class AirPlayCaster: NSObject, AVRoutePickerViewDelegate {
    var onSignal: ((String, [Any]) -> Void)?
    private weak var host: NSView?

    private var player: AVPlayer?
    private var popover: NSPopover?
    private var startSeconds: Double = 0
    private var active = false
    private var externalObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var giveUp: DispatchWorkItem?

    init(host: NSView) {
        self.host = host
    }

    func start(url: String, startMs: Double, title: String, rect: [String: Any]) {
        teardown()
        guard let u = URL(string: url), u.scheme == "https", WebShell.isTrusted(u), let host else {
            emit("state", [false, ""])
            return
        }
        startSeconds = max(0, startMs / 1000)

        let item = AVPlayerItem(url: u)
        let p = AVPlayer(playerItem: item)
        p.allowsExternalPlayback = true
        p.isMuted = true
        player = p
        externalObservation = p.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] p, _ in
            let on = p.isExternalPlaybackActive
            DispatchQueue.main.async { self?.externalChanged(on) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            self?.emitProgress(ended: true)
            self?.teardown()
            self?.emit("state", [false, ""])
        }

        // The menu, in a popover at the page's cast row.
        let picker = AVRoutePickerView(frame: NSRect(x: 0, y: 0, width: 44, height: 44))
        picker.player = p
        picker.delegate = self
        picker.isRoutePickerButtonBordered = false
        let label = NSTextField(labelWithString: title.isEmpty ? "Choose a TV" : "Choose a TV for \(title)")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [picker, label])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 14)
        let content = NSViewController()
        content.view = stack
        let pop = NSPopover()
        pop.contentViewController = content
        pop.behavior = .transient
        popover = pop

        func num(_ k: String) -> CGFloat { CGFloat((rect[k] as? NSNumber)?.doubleValue ?? 0) }
        let w = max(1, num("width")), h = max(1, num("height"))
        let y = host.isFlipped ? num("y") : host.bounds.height - num("y") - h
        let anchor = NSRect(x: num("x"), y: y, width: w, height: h)
        pop.show(relativeTo: anchor, of: host, preferredEdge: host.isFlipped ? .minY : .maxY)

        // Straight into the system menu when the picker's button can be reached;
        // otherwise the popover's AirPlay button is one more click.
        if let button = firstButton(in: picker) { button.performClick(nil) }

        // Nobody chose anything: the popover closes and the page is told.
        scheduleGiveUp(after: 60)
    }

    func play() { player?.play() }
    func pause() { player?.pause() }

    func seekTo(ms: Double) {
        player?.seek(to: CMTime(seconds: max(0, ms / 1000), preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stop() {
        teardown()
    }

    // MARK: AVRoutePickerViewDelegate

    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        guard let player, !active else { return }
        // A route only carries a player that is playing, so start it (muted) and
        // see whether it lands on a television within a few seconds.
        player.seek(to: CMTime(seconds: startSeconds, preferredTimescale: 600)) { _ in player.play() }
        scheduleGiveUp(after: 8)
    }

    // MARK: Internals

    private func externalChanged(_ on: Bool) {
        guard let player else { return }
        if on && !active {
            active = true
            giveUp?.cancel()
            popover?.close()
            player.isMuted = false
            if player.timeControlStatus != .playing {
                player.seek(to: CMTime(seconds: startSeconds, preferredTimescale: 600)) { _ in player.play() }
            }
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 1, preferredTimescale: 10), queue: .main
            ) { [weak self] _ in self?.emitProgress(ended: false) }
            emit("state", [true, "AirPlay"])
        } else if !on && active {
            // The television was let go from elsewhere (Control Center, its remote).
            emitProgress(ended: false)
            teardown()
            emit("state", [false, ""])
        }
    }

    private func scheduleGiveUp(after seconds: Double) {
        giveUp?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.active else { return }
            self.teardown()
            self.emit("state", [false, ""])
        }
        giveUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func emitProgress(ended: Bool) {
        guard let player else { return }
        let seconds = player.currentTime().seconds
        emit("progress", [((seconds.isFinite ? seconds : 0) * 1000).rounded(),
                          player.timeControlStatus == .paused, ended])
    }

    private func teardown() {
        giveUp?.cancel()
        giveUp = nil
        popover?.close()
        popover = nil
        externalObservation = nil
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        active = false
    }

    private func firstButton(in view: NSView) -> NSButton? {
        for sub in view.subviews {
            if let b = sub as? NSButton { return b }
            if let b = firstButton(in: sub) { return b }
        }
        return nil
    }

    private func emit(_ name: String, _ args: [Any]) {
        onSignal?(name, args)
    }
}
