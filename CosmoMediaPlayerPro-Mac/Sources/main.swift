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

final class Host: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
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
        window.contentView = web
        window.orderFront(nil)
        if !windowed { setScale(chosenScreen.backingScaleFactor) }

        // Nothing to draw while the wallpaper is fully covered (full-screen app, maximised
        // windows, screen locked): WebKit stops rendering by itself, and audio analysis and
        // timeline polling stop here. This stands in for upstream's pause rules.
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                               object: window, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.setVisible(self.window.occlusionState.contains(.visible))
        }

        // On battery or in Low Power Mode, draw at most 30 frames a second.
        if let source = IOPSNotificationCreateRunLoopSource({ _ in (NSApp.delegate as? Host)?.applyPowerCap() }, nil)?
            .takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) {
            [weak self] _ in self?.applyPowerCap()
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
        web.evaluateJavaScript("window.__cosmoHost&&__cosmoHost(\(json))", completionHandler: nil)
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
            applyPowerCap()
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
        web.evaluateJavaScript(String(format: "window.__cosmoPointer&&__cosmoPointer(%.5f,%.5f,'%@')", fx, fy, type),
                               completionHandler: nil)
    }

    /// Uses the page's Wallpaper Engine frame-rate input (a cap on top of Settings → General →
    /// Frame rate), so the page itself needs no change.
    func applyPowerCap() {
        DispatchQueue.main.async { [self] in
            let battery = (IOPSGetProvidingPowerSourceType(nil)?.takeRetainedValue() as String?) == kIOPMBatteryPowerKey
            let cap = battery || ProcessInfo.processInfo.isLowPowerModeEnabled ? 30 : 0
            guard pageReady, cap != powerCap else { return }
            powerCap = cap
            log.info("frame cap \(cap)")
            web.evaluateJavaScript("window.wallpaperPropertyListener&&wallpaperPropertyListener.applyGeneralProperties({fps:\(cap)})")
        }
    }
    private var powerCap = -1

    private func setVisible(_ on: Bool) {
        guard on != visible, !windowed else { return }
        visible = on
        log.info("\(on ? "visible" : "covered", privacy: .public)")
        media.paused = !on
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
        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Cosmo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { log.error("login item: \(error.localizedDescription, privacy: .public)") }
        sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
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
