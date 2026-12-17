import AppKit
import WebKit

/// Plays the part of upstream's CosmoPlayer.exe: shows the page beneath the desktop icons and
/// speaks its message protocol (see Resources/shim.js and ../contract.txt).
final class Host: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    private static let releasesURL = URL(string: "https://github.com/simingf/Wallpaper/releases/latest")!

    private let args = CommandLine.arguments
    private lazy var windowed = args.contains("--window") || args.contains("--snapshot")
    private var window: NSWindow!
    private var web: WKWebView!
    private let still = NSImageView()       // the last frame, shown while the page is paused
    private var input: DesktopInput?
    private var visibility: Visibility?
    private var power: Power!
    private var statusMenu: StatusMenu?
    private var media: NowPlaying!
    private var audio: AudioTap!

    private var pageReady = false
    private var live = true                 // drawing; false while paused behind windows
    private var frameCap = -1               // the cap last sent to the page (0 = none, -1 = not sent)
    private var lastDisplays = ""
    private var coverAll = UserDefaults.standard.string(forKey: "cover") == "all"
    private var displayID = UserDefaults.standard.string(forKey: "display") ?? ""

    private let userDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CosmoPlayer/user", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    // MARK: start

    func applicationDidFinishLaunching(_ note: Notification) {
        web = makeWebView()
        window = windowed ? makeTestWindow() : makeWallpaperWindow()
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        let container = NSView()
        for view in [web!, still] as [NSView] {
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
        still.imageScaling = .scaleAxesIndependently
        still.isHidden = true
        window.contentView = container
        web.frame = container.bounds
        still.frame = container.bounds
        window.orderFront(nil)

        media = NowPlaying { [weak self] json in self?.post(json) }
        audio = AudioTap { [weak self] json in self?.post(json) }
        if !windowed {
            setScale(chosenScreen.backingScaleFactor)
            input = DesktopInput(wallpaper: window) { [weak self] fx, fy, type in self?.pointer(fx, fy, type) }
            UserDefaults.standard.register(defaults: ["pauseBehindWindows": true])
            let pausesBehindWindows = UserDefaults.standard.bool(forKey: "pauseBehindWindows")
            let visibility = Visibility(window: window, pausesBehindWindows: pausesBehindWindows) { [weak self] on in
                self?.setLive(on)
            }
            self.visibility = visibility
            statusMenu = StatusMenu(pausesBehindWindows: pausesBehindWindows) { on in
                UserDefaults.standard.set(on, forKey: "pauseBehindWindows")
                visibility.pausesBehindWindows = on
            }
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                   object: nil, queue: .main) { [weak self] _ in self?.fit() }
        }
        power = Power { [weak self] in self?.applyFrameCap() }
        media.start()
        audio.start()
        web.load(URLRequest(url: URL(string: "\(SchemeHandler.scheme)://app/index.html")!))

        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            snapshot(to: URL(fileURLWithPath: args[i + 1]))
        }
        log.info("started \(self.version, privacy: .public)")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { windowed }
    func applicationWillTerminate(_ note: Notification) { audio?.stop() }

    private func makeWebView() -> WKWebView {
        let resources = Bundle.main.resourceURL!
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(SchemeHandler(webDir: resources.appendingPathComponent("web"), userDir: userDir),
                                   forURLScheme: SchemeHandler.scheme)
        config.mediaTypesRequiringUserActionForPlayback = []
        let content = config.userContentController
        content.add(self, name: "cosmo")
        // The shim first: it gives upstream's bridge.js the window.chrome.webview it expects.
        for script in ["shim.js", "web/js/bridge.js"] {
            if let source = try? String(contentsOf: resources.appendingPathComponent(script), encoding: .utf8) {
                content.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
        }
        let web = WKWebView(frame: .zero, configuration: config)
        web.isInspectable = args.contains("--debug")
        web.setValue(false, forKey: "drawsBackground")      // transparent until the page draws (no public switch)
        return web
    }

    private func makeTestWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 720),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Cosmo Media Player Pro"
        NSApp.setActivationPolicy(.regular)
        return w
    }

    /// The counterpart of upstream's DesktopLayer.cs: a window at the desktop picture's level,
    /// beneath Finder's icons, on every Space.
    private func makeWallpaperWindow() -> NSWindow {
        let w = NSWindow(contentRect: wallpaperFrame(), styleMask: [.borderless], backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        w.ignoresMouseEvents = true
        w.hasShadow = false
        return w
    }

    /// --snapshot: after 6 s count spectrum frames for 2 s (non-zero only while something plays),
    /// print a few checks as JSON, save a picture of the page and quit. smoke-test.sh reads them.
    private func snapshot(to file: URL) {
        let count = "var h = __cosmoHost; window.__cosmoFrames = 0; __cosmoHost = function (d) { if (d.t === 'audio' && d.d.some(function (v) { return v > 0; })) __cosmoFrames++; h(d); }"
        let checks = """
            JSON.stringify({ bridge: !!window.__cosmoBridge, app: !!(window.__cosmo && window.__cosmo.app),
              version: window.__cosmoVersion || null, settings: !!document.getElementById('settings'),
              storage: (function () { try { localStorage.setItem('cosmo.selftest', '1'); return localStorage.getItem('cosmo.selftest') === '1'; } catch (e) { return String(e); } })(),
              audioFrames: window.__cosmoFrames, errors: window.__cosmoErrors || [] })
            """
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.web.evaluateJavaScript(count) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            self.web.evaluateJavaScript(checks) { result, error in
                print(result ?? "check failed: \(String(describing: error))")
                self.web.takeSnapshot(with: nil) { image, _ in
                    if let tiff = image?.tiffRepresentation,
                       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: file)
                    }
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // MARK: messages

    /// Sends one JSON message to the page, from any thread. Dropped while paused; setLive(true)
    /// brings the page up to date again.
    func post(_ json: String) {
        if Thread.isMainThread { deliver(json) } else { DispatchQueue.main.async { self.deliver(json) } }
    }

    private func deliver(_ json: String) {
        guard pageReady, live else { return }
        // The script text never changes (the message is an argument), so WebKit compiles it once
        // instead of parsing a new script for every message.
        web.callAsyncJavaScript("window.__cosmoHost && __cosmoHost(JSON.parse(m))", arguments: ["m": json],
                                in: nil, in: .page, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let cmd = message.body as? String else { return }
        switch cmd {
        case "ready":
            pageReady = true
            frameCap = -1           // a reloaded page has forgotten it
            catchUp()
            post("{\"t\":\"version\",\"v\":\(Json.str(version))}")
            applyFrameCap()
        case "update":
            // No self-update on the Mac: the page then offers its "open the release page" button.
            post("{\"t\":\"updatefailed\"}")
        case "openrelease":
            NSWorkspace.shared.open(Self.releasesURL)
        case "pickimage":
            DispatchQueue.main.async { self.pickBackground() }      // not inside the page's message
        case "playpause", "next", "prev":
            media.command(cmd)
        default:
            let (name, value) = cmd.firstIndex(of: ":").map { (cmd[..<$0], String(cmd[cmd.index(after: $0)...])) } ?? (cmd[...], "")
            switch name {
            case "hit": input?.setControls(value)
            case "transparent": setTransparent(value == "1")
            case "span": setSpan(value)
            default: log.info("unknown message \(cmd, privacy: .public)")
            }
        }
    }

    /// Everything the page shows from the host, sent again (after a reload or a pause).
    private func catchUp() {
        lastDisplays = ""
        sendDisplays()
        media.resync()
        audio.sendDevice()
    }

    private func pointer(_ fx: Double, _ fy: Double, _ type: String) {
        guard pageReady else { return }
        web.callAsyncJavaScript("window.__cosmoPointer && __cosmoPointer(x, y, type)",
                                arguments: ["x": fx, "y": fy, "type": type], in: nil, in: .page, completionHandler: nil)
    }

    // MARK: pausing

    private func setLive(_ on: Bool) {
        live = on
        log.info("\(on ? "visible" : "paused", privacy: .public)")
        media.setPaused(!on)
        if on {
            // Back to live: the still picture goes as soon as the page has drawn (about 20 ms).
            web.isHidden = false
            let drop = { [self] in if live { still.isHidden = true; still.image = nil } }
            web.callAsyncJavaScript("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                                    arguments: [:], in: nil, in: .page) { _ in drop() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { drop() }
            audio.start()
            catchUp()
        } else {
            // A hidden web view draws nothing at all; what still shows of the desktop keeps the last frame.
            web.takeSnapshot(with: nil) { [self] image, _ in
                guard !live else { return }
                still.image = image
                still.isHidden = image == nil
                web.isHidden = true
            }
            audio.stop()
        }
    }

    /// At most 30 frames a second while saving energy, otherwise no limit. Uses the page's
    /// Wallpaper Engine frame-rate input (a cap on top of Settings → General → Frame rate), so the
    /// page itself needs no change.
    private func applyFrameCap() {
        let cap = power.saving ? 30 : 0
        guard pageReady, cap != frameCap else { return }
        frameCap = cap
        log.info("frame cap \(cap)")
        // The page ignores fps 0 ("no limit" in Wallpaper Engine terms): lift the cap with a value
        // no display reaches instead. The user's own Frame rate choice still applies below it.
        web.evaluateJavaScript("window.wallpaperPropertyListener&&wallpaperPropertyListener.applyGeneralProperties({fps:\(cap > 0 ? cap : 1000)})")
    }

    private func setTransparent(_ on: Bool) {
        window.isOpaque = !on
        window.backgroundColor = on ? .clear : .black
    }

    // MARK: displays

    /// "span:all:<id>" or "span:one:<id>": every display as one scene, or only the display <id>.
    private func setSpan(_ value: String) {
        let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        coverAll = parts.first == "all"
        displayID = parts.count > 1 ? String(parts[1]) : ""
        UserDefaults.standard.set(coverAll ? "all" : "one", forKey: "cover")
        UserDefaults.standard.set(displayID, forKey: "display")
        fit()
    }

    private func screenID(_ s: NSScreen) -> String {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue ?? s.localizedName
    }

    /// The display the player is on.
    private var chosenScreen: NSScreen {
        NSScreen.screens.first { screenID($0) == displayID } ?? NSScreen.screens.first ?? NSScreen.main!
    }

    /// The wallpaper's area: the chosen display, or every display as one scene.
    private func wallpaperFrame() -> NSRect {
        coverAll ? NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) } : chosenScreen.frame
    }

    private func fit() {
        guard !windowed else { return }
        let frame = wallpaperFrame()
        if window.frame != frame { window.setFrame(frame, display: true) }
        setScale(chosenScreen.backingScaleFactor)
        input?.fit()
        sendDisplays()
    }

    /// A window spanning several displays is drawn at the highest pixel density among them: with
    /// a Retina laptop beside a 1x monitor, the whole scene would be drawn at 2x - four times the
    /// pixels on the monitor, for nothing. Draw at the density of the display the player is on
    /// instead (the other displays show only the background there). WebKit has no public switch
    /// for this; without the private one the page simply keeps the window's density.
    private func setScale(_ scale: CGFloat) {
        let selector = NSSelectorFromString("_setOverrideDeviceScaleFactor:")
        guard web.responds(to: selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, CGFloat) -> Void
        unsafeBitCast(web.method(for: selector), to: Setter.self)(web, selector, scale)
    }

    /// Same shape as upstream's "displays" message; positions are relative to the wallpaper's
    /// area with the origin at the top left, in points. Sent only when it changed.
    private func sendDisplays() {
        guard !windowed, pageReady else { return }
        let area = wallpaperFrame()
        let main = NSScreen.screens.first
        let screens = NSScreen.screens.map { s -> String in
            let f = s.frame
            return "{\"id\":\(Json.str(screenID(s))),\"primary\":\(s == main),\"x\":\(Int(f.minX - area.minX))," +
                "\"y\":\(Int(area.maxY - f.maxY)),\"w\":\(Int(f.width)),\"h\":\(Int(f.height))}"
        }
        let layout = "{\"t\":\"displays\",\"w\":\(Int(area.width)),\"h\":\(Int(area.height)),\"screens\":[\(screens.joined(separator: ","))]}"
        if layout == lastDisplays { return }
        lastDisplays = layout
        post(layout)
    }

    // MARK: background picture

    private func pickBackground() {
        let panel = NSOpenPanel()
        panel.title = "Cosmo Media Player Pro"
        panel.allowedContentTypes = [.jpeg, .png, .webP, .bmp, .gif, .heic]
        NSApp.activate()
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        // A new name every time, so the page never shows a cached older picture.
        let name = "background-\(Int(Date().timeIntervalSince1970 * 1000)).\(picked.pathExtension.lowercased())"
        let fm = FileManager.default
        do {
            try fm.copyItem(at: picked, to: userDir.appendingPathComponent(name))
        } catch {
            log.error("background image: \(error.localizedDescription, privacy: .public)")
            return
        }
        for old in (try? fm.contentsOfDirectory(atPath: userDir.path)) ?? [] where old.hasPrefix("background-") && old != name {
            try? fm.removeItem(at: userDir.appendingPathComponent(old))
        }
        post("{\"t\":\"bgimage\",\"url\":\(Json.str(SchemeHandler.userPrefix + name))}")
    }
}
