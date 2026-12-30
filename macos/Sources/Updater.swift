import AppKit
import CryptoKit
import Security

/*
 * Updates Mahfin from inside Mahfin.
 *
 * A browser marks what it downloads as coming from the internet, and macOS
 * asks about every app that carries the mark: System Settings, Open Anyway, the
 * password, at each new version. A file the app fetches itself carries none, so
 * those steps are for the first install only.
 *
 * That also means macOS no longer looks at the update, so this does. Every
 * update has a note beside it (Mahfin-<version>-<arch>.update.json) with its
 * size and SHA-256, signed with a key that is on neither the download server
 * nor GitHub (scripts/publish-mac-update.sh in the web repository). Nothing is
 * unpacked unless it is what was signed, for this chip, and newer than this app.
 *
 * The old app is kept until the new one has opened. If that does not happen,
 * it is put back and opened again.
 */
@MainActor
final class Updater {
    static let shared = Updater()

    private static let origin = "https://download.mahfin.online/apps/"
    private static let publicKey = "RPOMVD8vgz7lW2828OrZKiXs8MsY2tszXvMXGg1TBvU="
    #if arch(arm64)
    private static let arch = "arm64"
    #else
    private static let arch = "x86_64"
    #endif

    private struct Note: Decodable {
        let version: String
        let arch: String
        let size: Int
        let sha256: String
        let signature: String

        /// What was signed. The version and chip are in it so that a genuine
        /// but older file cannot be passed off as the new one.
        var signed: Data { Data("mahfin-mac-update\n\(version)\n\(arch)\n\(size)\n\(sha256)\n".utf8) }
    }

    private struct Problem: LocalizedError {
        let errorDescription: String?
        /// The update is not what Mahfin signed. The browser is not offered
        /// then: it would fetch from the same place, and check nothing.
        let refused: Bool
        init(_ text: String, refused: Bool = false) {
            errorDescription = text
            self.refused = refused
        }
    }

    private var work: Task<Void, Never>?
    private var download: URLSessionDownloadTask?
    private var panel: UpdatePanel?

    // MARK: Starting

    /// Takes over the download of a Mahfin installer for this Mac. False for
    /// any other address, and where the app cannot replace itself (opened from
    /// the disk image, or a folder this person may not write to): the browser
    /// then gets it, as before.
    func start(_ url: URL, over window: NSWindow?) -> Bool {
        let text = url.absoluteString
        guard text.hasPrefix(Self.origin) else { return false }
        let file = String(text.dropFirst(Self.origin.count))
        let tail = "-\(Self.arch).dmg"
        guard file.hasPrefix("Mahfin-"), file.hasSuffix(tail) else { return false }
        let version = String(file.dropFirst("Mahfin-".count).dropLast(tail.count))
        return start(version: version, page: url, over: window)
    }

    /// `Mahfin --update-to 1.3.24-beta.2`: for trying an update nobody has
    /// been offered yet. It has to be signed like any other.
    func startFromArguments(over window: NSWindow?) {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--update-to"), args.count > i + 1,
              let page = URL(string: "\(Self.origin)Mahfin-\(args[i + 1])-\(Self.arch).dmg") else { return }
        _ = start(version: args[i + 1], page: page, over: window)
    }

    private func start(version: String, page: URL, over window: NSWindow?) -> Bool {
        guard Version(version) != nil, Self.canReplaceItself, let window else { return false }
        guard work == nil else { return true }
        let panel = UpdatePanel(version: version) { [weak self] in self?.cancel() }
        self.panel = panel
        window.beginSheet(panel.window)
        work = Task {
            do {
                try await update(to: version, panel: panel)
            } catch {
                close(panel, on: window)
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    NSLog("update: %@", error.localizedDescription)
                    explain(error, page: page, on: window)
                }
            }
            work = nil
        }
        return true
    }

    private func cancel() {
        work?.cancel()
        download?.cancel()
    }

    private func close(_ panel: UpdatePanel, on window: NSWindow) {
        window.endSheet(panel.window)
        self.panel = nil
    }

    private func explain(_ error: Error, page: URL, on window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "Mahfin could not update itself"
        if (error as? Problem)?.refused == true {
            alert.informativeText = "\(error.localizedDescription)\n\nNothing has changed: you still have the version you had. Please try again later."
            alert.addButton(withTitle: "OK")
            alert.beginSheetModal(for: window)
            return
        }
        alert.informativeText = "\(error.localizedDescription)\n\nNothing has changed: you still have the version you had. You can also download the update and drag it into Applications."
        alert.addButton(withTitle: "Download in Browser")
        alert.addButton(withTitle: "Not Now")
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(page) } }
    }

    private static var canReplaceItself: Bool {
        let app = Bundle.main.bundleURL
        let files = FileManager.default
        // macOS runs a freshly downloaded app from a hidden read-only copy
        // until it has been moved, and that copy is not the one to replace.
        return app.pathExtension == "app" && !app.path.contains("/AppTranslocation/")
            && files.isWritableFile(atPath: app.path)
            && files.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    // MARK: The update

    private func update(to version: String, panel: UpdatePanel) async throws {
        let name = "Mahfin-\(version)-\(Self.arch)"
        let note = try await self.note(name, version: version)

        // On the same disk as the app, so that putting it in place is a rename.
        let app = Bundle.main.bundleURL
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: app, create: true)
        var handedOver = false
        defer { if !handedOver { try? FileManager.default.removeItem(at: folder) } }

        let zip = folder.appendingPathComponent("update.zip")
        try await fetch("\(name).zip", size: note.size, to: zip, panel: panel)
        panel.show("Checking the update…", nil)
        let new = try await Task.detached { try Updater.unpack(zip, note: note, in: folder) }.value
        try Task.checkCancellation()

        panel.show("Opening the new version…", nil)
        panel.canCancel = false
        let old = folder.appendingPathComponent("Previous.app")
        try FileManager.default.moveItem(at: app, to: old)
        do {
            try FileManager.default.moveItem(at: new, to: app)
        } catch {
            try? FileManager.default.moveItem(at: old, to: app)
            throw error
        }
        do {
            try Self.reopen(app, version: version, old: old, folder: folder)
        } catch {
            try? FileManager.default.moveItem(at: app, to: new)
            try? FileManager.default.moveItem(at: old, to: app)
            throw error
        }
        handedOver = true
        if let parent = panel.window.sheetParent { close(panel, on: parent) }
        NSApp.terminate(nil)
    }

    private func note(_ name: String, version: String) async throws -> Note {
        var request = URLRequest(url: URL(string: "\(Self.origin)\(name).update.json")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Problem("This version can only be installed by hand.")
        }
        guard let note = try? JSONDecoder().decode(Note.self, from: data),
              let signature = Data(base64Encoded: note.signature),
              let raw = Data(base64Encoded: Self.publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              key.isValidSignature(signature, for: note.signed),
              note.version == version, note.arch == Self.arch else {
            throw Problem("The update is not signed by Mahfin, so it was not installed.", refused: true)
        }
        guard let offered = Version(version), let mine = Version(Self.current), mine < offered else {
            throw Problem("You already have this version or a newer one.")
        }
        return note
    }

    private func fetch(_ file: String, size: Int, to place: URL, panel: UpdatePanel) async throws {
        panel.show("Downloading…", 0)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: URL(string: Self.origin + file)!) { temporary, response, error in
                done.resume(with: Result {
                    if let error { throw error }
                    guard let temporary, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw Problem("The update could not be downloaded.")
                    }
                    // The system deletes the file as soon as this returns.
                    try FileManager.default.moveItem(at: temporary, to: place)
                })
            }
            download = task
            task.resume()
            Task {
                while task.state == .running {
                    panel.show("Downloading…", Double(task.countOfBytesReceived) / Double(max(size, 1)))
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
        download = nil
        try Task.checkCancellation()
    }

    /// Off the main thread: checks the file, unpacks it, checks the app inside.
    nonisolated private static func unpack(_ zip: URL, note: Note, in folder: URL) throws -> URL {
        let reader = try FileHandle(forReadingFrom: zip)
        defer { try? reader.close() }
        var hash = SHA256()
        var size = 0
        while let part = try reader.read(upToCount: 1 << 20), !part.isEmpty {
            hash.update(data: part)
            size += part.count
        }
        let sum = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard size == note.size, sum == note.sha256 else {
            throw Problem("The update is not the file Mahfin signed, so it was not installed.", refused: true)
        }

        let out = folder.appendingPathComponent("new", isDirectory: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, out.path]
        try ditto.run()
        ditto.waitUntilExit()
        let app = out.appendingPathComponent("Mahfin.app", isDirectory: true)
        guard ditto.terminationStatus == 0,
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              info["CFBundleShortVersionString"] as? String == note.version else {
            throw Problem("The update could not be unpacked.")
        }

        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw Problem("The update is damaged, so it was not installed.", refused: true)
        }
        return app
    }

    // MARK: Changing over

    private static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// Where an app says which version it is once its window is up.
    private static var opened: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "online.mahfin.mac", isDirectory: true)
            .appendingPathComponent("opened-version")
    }

    static func sayOpened() {
        try? FileManager.default.createDirectory(at: opened.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? current.write(to: opened, atomically: true, encoding: .utf8)
    }

    /// A small script that outlives this app: waits for it to close, opens the
    /// new one, and puts the old one back if the new one is not running a
    /// minute later without having said that it opened.
    private static func reopen(_ app: URL, version: String, old: URL, folder: URL) throws {
        try? FileManager.default.removeItem(at: opened)
        let script = Process()
        script.executableURL = URL(fileURLWithPath: "/bin/sh")
        script.arguments = ["-c", """
            pid=$1 app=$2 version=$3 old=$4 folder=$5 opened=$6
            n=0; while kill -0 "$pid" 2>/dev/null && [ $n -lt 100 ]; do sleep 0.2; n=$((n+1)); done
            kill -9 "$pid" 2>/dev/null
            /usr/bin/open "$app"
            n=0; while [ $n -lt 60 ]; do
              [ "$(cat "$opened" 2>/dev/null)" = "$version" ] && { rm -rf "$folder"; exit 0; }
              sleep 1; n=$((n+1))
            done
            pgrep -f "^$app/Contents/MacOS/" >/dev/null && { rm -rf "$folder"; exit 0; }
            mv "$app" "$folder/failed.app" && mv "$old" "$app" && /usr/bin/open "$app"
            rm -rf "$folder"
            """, "mahfin-update", String(ProcessInfo.processInfo.processIdentifier),
            app.path, version, old.path, folder.path, opened.path]
        script.standardInput = FileHandle.nullDevice
        script.standardOutput = FileHandle.nullDevice
        script.standardError = FileHandle.nullDevice
        try script.run()
    }
}

/// "1.3.24" or "1.3.24-beta.2", where the finished version is the newer one.
private struct Version: Comparable {
    let numbers: [Int]
    let beta: Int

    init?(_ text: String) {
        guard text.range(of: #"^\d{1,4}(\.\d{1,4}){1,3}(-(beta|rc)\.\d{1,4})?$"#, options: .regularExpression) != nil else { return nil }
        let halves = text.split(separator: "-")
        numbers = halves[0].split(separator: ".").compactMap { Int($0) }
        beta = halves.count > 1 ? Int(halves[1].split(separator: ".")[1]) ?? 0 : .max
    }

    static func < (a: Version, b: Version) -> Bool {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y }
        }
        return a.beta < b.beta
    }
    static func == (a: Version, b: Version) -> Bool { !(a < b) && !(b < a) }
}

/// The sheet over the window while an update is on its way.
@MainActor
private final class UpdatePanel: NSObject {
    let window: NSWindow
    private let step = NSTextField(labelWithString: "Getting ready…")
    private let bar = NSProgressIndicator()
    private let button = NSButton(title: "Cancel", target: nil, action: nil)
    private let onCancel: () -> Void

    var canCancel = true { didSet { button.isEnabled = canCancel } }

    init(version: String, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 150),
                          styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.preventsApplicationTerminationWhenModal = false

        let title = NSTextField(labelWithString: "Updating to Mahfin \(version)")
        title.font = .boldSystemFont(ofSize: 14)
        step.textColor = .secondaryLabelColor
        bar.isIndeterminate = true
        bar.minValue = 0
        bar.maxValue = 1
        bar.startAnimation(nil)
        button.target = self
        button.action = #selector(cancel)
        button.keyEquivalent = "\u{1b}"

        let stack = NSStackView(views: [title, step, bar, button])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 18, right: 22)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 400),
            bar.widthAnchor.constraint(equalToConstant: 356),
        ])
    }

    /// `part` is how far along, 0 to 1; nil when that cannot be said.
    func show(_ text: String, _ part: Double?) {
        step.stringValue = text
        bar.isIndeterminate = part == nil
        if let part { bar.doubleValue = part } else { bar.startAnimation(nil) }
    }

    @objc private func cancel() { onCancel() }
}
