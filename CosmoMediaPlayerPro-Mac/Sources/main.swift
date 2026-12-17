// macOS host for the Cosmo Media Player Pro wallpaper.
//
// The wallpaper itself is upstream's web UI (CosmoMediaPlayerPro-App/web), copied into the app
// bundle unchanged at build time. This program plays the part of upstream's CosmoPlayer.exe:
// it shows the page beneath the desktop icons and speaks the same message protocol
// (see Resources/shim.js and ../contract.txt).
//
//   --window   an ordinary 1280x720 window instead of the desktop wallpaper
//   --debug    allow Safari's Web Inspector (Develop menu) to attach
//   --snapshot <file.png>   load the page in a window, save a picture of it, print a few
//              checks and quit (CI uses this to see that a merged upstream page still runs)

import AppKit
import IOKit.ps
import ServiceManagement
import UniformTypeIdentifiers
import WebKit
import notify
import os

let log = Logger(subsystem: "io.github.cosmoplayer.mac", category: "host")
let releasesURL = URL(string: "https://github.com/simingf/Wallpaper/releases/latest")!

/// Serves the bundled web folder as cosmo://app/... and the user's own files as cosmo://app/__user/...
/// (one origin, so the page can use a picked background image in WebGL and canvas).
final class SchemeHandler: NSObject, WKURLSchemeHandler {
    let webDir: URL, userDir: URL
    init(webDir: URL, userDir: URL) { self.webDir = webDir.standardizedFileURL; self.userDir = userDir.standardizedFileURL }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        var path = url.path
        var base = webDir
        if path.hasPrefix("/__user/") { base = userDir; path.removeFirst(8) } else { path.removeFirst() }
        let file = base.appendingPathComponent(path).standardizedFileURL
        guard file.path.hasPrefix(base.path + "/"), let data = try? Data(contentsOf: file) else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            task.didFinish()
            return
        }
        let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": type, "Content-Length": String(data.count)])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

final class Host: NSObject, NSApplicationDelegate, NSMenuDelegate, WKScriptMessageHandler {
    let windowed = CommandLine.arguments.contains("--window") || CommandLine.arguments.contains("--snapshot")
    let debug = CommandLine.arguments.contains("--debug")
    var window: NSWindow!
    var web: WKWebView!
    var input: DesktopInput?
    var media: NowPlaying!
    var audio: AudioTap!
    var statusItem: NSStatusItem?
    var pageReady = false
    var visible = true
    private var occluded = false, covered = false
    private var mouseUpMonitor: Any?
    private let still = NSImageView()       // the last frame, shown while the page is paused
    var coverAll = UserDefaults.standard.string(forKey: "cover") == "all"
    var displayID = UserDefaults.standard.string(forKey: "display") ?? ""
    var lastDisplays = ""

    let userDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CosmoPlayer/user", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    func applicationDidFinishLaunching(_ note: Notification) {
        let resources = Bundle.main.resourceURL!
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(SchemeHandler(webDir: resources.appendingPathComponent("web"), userDir: userDir),
                                   forURLScheme: "cosmo")
        config.mediaTypesRequiringUserActionForPlayback = []
        let content = config.userContentController
        content.add(self, name: "cosmo")
        for script in [resources.appendingPathComponent("shim.js"), resources.appendingPathComponent("web/js/bridge.js")] {
            if let source = try? String(contentsOf: script, encoding: .utf8) {
                content.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
        }
        web = WKWebView(frame: .zero, configuration: config)
        web.isInspectable = debug
        web.setValue(false, forKey: "drawsBackground")

        if windowed {
            window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1280, height: 720),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Cosmo Media Player Pro"
            NSApp.setActivationPolicy(.regular)
        } else {
            window = NSWindow(contentRect: wallpaperFrame(), styleMask: [.borderless], backing: .buffered, defer: false)
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            window.ignoresMouseEvents = true
            window.hasShadow = false
            input = DesktopInput(wallpaper: window) { [weak self] fx, fy, type in self?.pointer(fx, fy, type) }
            makeStatusItem()
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                   object: nil, queue: .main) { [weak self] _ in self?.fit() }
        }
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        let container = NSView()
        web.autoresizingMask = [.width, .height]
        still.autoresizingMask = [.width, .height]
        still.imageScaling = .scaleAxesIndependently
        still.isHidden = true
        container.addSubview(web)
        container.addSubview(still)
        window.contentView = container
        web.frame = container.bounds
        still.frame = container.bounds
        window.orderFront(nil)
        if !windowed { setScale(chosenScreen.backingScaleFactor) }

        // Nothing to draw while the wallpaper can hardly be seen: it pauses on a still picture.
        // macOS reports it hidden only when nothing of it shows (a full-screen app, the screen
        // locked); behind a desktop full of windows it stays "visible" (the translucent menu bar
        // shows it). So also check how much other windows cover, and pause above 90 %: five times a
        // second, and at once (plus a few times while window animations finish) when an app is
        // activated, hidden or quit, the Space changes, the mouse button is released or a window manager
        // posts the notification below. Resuming
        // takes about 20 ms. This stands in for upstream's pause rules.
        if !windowed {
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.occluded = !self.window.occlusionState.contains(.visible)
                self.updateVisible()
            }
            let check = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.checkCoverage() }
            check.tolerance = 0.04
            RunLoop.main.add(check, forMode: .common)
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                         NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                         NSWorkspace.activeSpaceDidChangeNotification] {
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.checkCoverageSoon() }
            }
            mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in self?.checkCoverageSoon() }
            // Window managers that move windows without telling macOS (AeroSpace hides a workspace by
            // moving its windows into a corner) can say so: notifyutil -p io.github.cosmoplayer.mac.windows-changed
            var token: Int32 = 0
            notify_register_dispatch("io.github.cosmoplayer.mac.windows-changed", &token, .main) { [weak self] _ in
                self?.checkCoverageSoon()
            }
        }

        // On battery or in Low Power Mode, draw at most 30 frames a second.
        if let source = IOPSNotificationCreateRunLoopSource({ _ in (NSApp.delegate as? Host)?.applyFrameCap() }, nil)?
            .takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) {
            [weak self] _ in self?.applyFrameCap()
        }

        media = NowPlaying { [weak self] json in self?.post(json) }
        audio = AudioTap { [weak self] json in self?.post(json) }
        media.start()
        audio.start()
        web.load(URLRequest(url: URL(string: "cosmo://app/index.html")!))
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            snapshot(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        }
        log.info("started \(self.version, privacy: .public)")
    }

    private func snapshot(to file: URL) {
        // After 6 s count spectrum frames for 2 s (non-zero only while something plays), then report.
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

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { windowed }
    func applicationWillTerminate(_ note: Notification) { audio?.stop() }

    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    // MARK: messages

    /// Sends one JSON message to the page.
    func post(_ json: String) {
        if Thread.isMainThread { deliver(json) } else { DispatchQueue.main.async { self.deliver(json) } }
    }

    private func deliver(_ json: String) {
        guard pageReady, visible || windowed else { return }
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
            lastDisplays = ""
            sendDisplays()
            post("{\"t\":\"version\",\"v\":\(Json.str(version))}")
            media.resync()
            audio.sendDevice()
            powerCap = -1          // a reloaded page has forgotten it
            applyFrameCap()
        case "update":
            // No self-update on the Mac: the page then offers its "open the release page" button.
            post("{\"t\":\"updatefailed\"}")
        case "openrelease":
            NSWorkspace.shared.open(releasesURL)
        case "pickimage":
            DispatchQueue.main.async { self.pickBackground() }
        case "playpause", "next", "prev":
            media.command(cmd)
        default:
            if cmd.hasPrefix("hit:") { input?.setControls(String(cmd.dropFirst(4))) }
            else if cmd.hasPrefix("transparent:") { setTransparent(cmd.hasSuffix("1")) }
            else if cmd.hasPrefix("span:") {
                let parts = cmd.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                coverAll = parts.count > 1 && parts[1] == "all"
                displayID = parts.count > 2 ? String(parts[2]) : ""
                UserDefaults.standard.set(coverAll ? "all" : "one", forKey: "cover")
                UserDefaults.standard.set(displayID, forKey: "display")
                fit()
            }
        }
    }

    private func pointer(_ fx: Double, _ fy: Double, _ type: String) {
        guard pageReady else { return }
        web.callAsyncJavaScript("window.__cosmoPointer && __cosmoPointer(x, y, type)",
                                arguments: ["x": fx, "y": fy, "type": type], in: nil, in: .page, completionHandler: nil)
    }

    /// At most 30 frames a second on battery or in Low Power Mode, otherwise no limit. Uses the page's Wallpaper Engine frame-rate input (a cap on top of
    /// Settings → General → Frame rate), so the page itself needs no change.
    func applyFrameCap() {
        DispatchQueue.main.async { [self] in
            let battery = (IOPSGetProvidingPowerSourceType(nil)?.takeRetainedValue() as String?) == kIOPMBatteryPowerKey
            let cap = battery || ProcessInfo.processInfo.isLowPowerModeEnabled ? 30 : 0
            guard pageReady, cap != powerCap else { return }
            powerCap = cap
            log.info("frame cap \(cap)")
            // The page ignores fps 0 ("no limit" in Wallpaper Engine terms): lift the cap with a value
            // no display reaches instead. The user's own Frame rate choice still applies below it.
            web.evaluateJavaScript("window.wallpaperPropertyListener&&wallpaperPropertyListener.applyGeneralProperties({fps:\(cap > 0 ? cap : 1000)})")
        }
    }
    private var powerCap = -1

    /// How much of the wallpaper ordinary windows cover, 0...1 (sampled on a 64-point grid; ~1 ms).
    private func coveredFraction() -> Double {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return 0 }
        let me = Int(getpid())
        let rects = list.compactMap { w -> CGRect? in
            // Layers 0..<20: normal and floating windows (the Dock, the menu bar and overlays sit higher).
            guard let layer = w[kCGWindowLayer as String] as? Int, (0..<20).contains(layer),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.1,
                  (w[kCGWindowOwnerPID as String] as? Int) != me,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { return nil }
            return r
        }
        if rects.isEmpty { return 0 }
        // Window bounds count from the top left of the main display; the window frame from its bottom left.
        let f = window.frame, top = NSScreen.screens.first?.frame.maxY ?? f.maxY
        let area = CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height)
        var hit = 0, total = 0
        var y = area.minY + 32
        while y < area.maxY {
            var x = area.minX + 32
            while x < area.maxX {
                total += 1
                let p = CGPoint(x: x, y: y)
                if rects.contains(where: { $0.contains(p) }) { hit += 1 }
                x += 64
            }
            y += 64
        }
        return total > 0 ? Double(hit) / Double(total) : 0
    }

    private func checkCoverage() {
        guard !occluded else { return }
        let now = coveredFraction() > 0.9
        if now != covered { covered = now; updateVisible() }
    }

    /// Something just changed the windows: check now and while their animations finish.
    private func checkCoverageSoon() {
        checkCoverage()
        for delay in [0.12, 0.3, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkCoverage() }
        }
    }

    private func updateVisible() {
        let on = !occluded && !covered
        guard on != visible, !windowed else { return }
        visible = on
        log.info("\(on ? "visible" : "paused", privacy: .public)")
        media.paused = !on
        if on {
            // Back to live: the still picture goes as soon as the page has drawn (about 20 ms).
            web.isHidden = false
            let drop = { [self] in if visible { still.isHidden = true; still.image = nil } }
            web.callAsyncJavaScript("await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                                    arguments: [:], in: nil, in: .page) { _ in drop() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { drop() }
        } else {
            // A hidden web view draws nothing at all; what still shows of the desktop keeps the last frame.
            web.takeSnapshot(with: nil) { [self] image, _ in
                guard !visible else { return }
                still.image = image
                still.isHidden = image == nil
                web.isHidden = true
            }
        }
        if on {
            // Messages are dropped while covered: bring the page up to date.
            lastDisplays = ""
            sendDisplays()
            audio.start()
            audio.sendDevice()
            media.resync()
        } else { audio.stop() }
    }

    private func setTransparent(_ on: Bool) {
        window.isOpaque = !on
        window.backgroundColor = on ? .clear : .black
    }

    // MARK: displays

    private func screenID(_ s: NSScreen) -> String {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue ?? s.localizedName
    }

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
    /// area with the origin at the top left, in points.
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
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let fm = FileManager.default
        for old in (try? fm.contentsOfDirectory(atPath: userDir.path)) ?? [] where old.hasPrefix("background-") {
            try? fm.removeItem(at: userDir.appendingPathComponent(old))
        }
        // A new name every time, so the page never shows a cached older picture.
        let name = "background-\(Int(Date().timeIntervalSince1970 * 1000)).\(picked.pathExtension.lowercased())"
        do {
            try fm.copyItem(at: picked, to: userDir.appendingPathComponent(name))
            post("{\"t\":\"bgimage\",\"url\":\(Json.str("cosmo://app/__user/" + name))}")
        } catch { log.error("background image: \(error.localizedDescription, privacy: .public)") }
    }

    // MARK: menu bar

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let icon = NSImage(contentsOf: Bundle.main.url(forResource: "AppIcon", withExtension: "icns")!) {
            icon.size = NSSize(width: 18, height: 18)
            item.button?.image = icon
        }
        let menu = NSMenu()
        loginItem.target = self
        menu.addItem(loginItem)
        menu.delegate = self
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Cosmo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")

    /// Read the login item's state each time the menu opens: it can also be changed in System Settings.
    func menuNeedsUpdate(_ menu: NSMenu) {
        switch SMAppService.mainApp.status {
        case .enabled:
            loginItem.title = "Start at Login"
            loginItem.state = .on
        case .requiresApproval:
            loginItem.title = "Start at Login (allow in System Settings)"
            loginItem.state = .mixed
        default:
            loginItem.title = "Start at Login"
            loginItem.state = .off
        }
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                // macOS may add the item switched off, waiting for the user to allow it.
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            log.error("login item: \(error.localizedDescription, privacy: .public)")
            let alert = NSAlert()
            alert.messageText = "Cosmo could not change Start at Login"
            alert.informativeText = error.localizedDescription +
                "\n\nYou can add it by hand in System Settings → General → Login Items."
            alert.addButton(withTitle: "Open Login Items")
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}

enum Json {
    static func str(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    static func num(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        return String(format: "%.3f", v)
    }
}

let app = NSApplication.shared
let host = Host()
app.delegate = host
app.setActivationPolicy(.accessory)
app.run()
