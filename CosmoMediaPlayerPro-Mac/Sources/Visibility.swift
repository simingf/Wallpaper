import AppKit
import notify

/// Decides whether the wallpaper is worth drawing; the host pauses it on a still picture when not.
/// This stands in for upstream's pause rules.
///
/// macOS reports a window hidden only when nothing of it shows (a full-screen app, the screen
/// locked); behind a desktop full of windows it stays "visible" (the translucent menu bar shows
/// it). So this also measures how much other windows cover the wallpaper, and counts it hidden
/// above 90 %. It checks five times a second, and at once (plus a few times while window
/// animations finish) when an app is activated, hidden or quit, the Space changes, a mouse
/// button is released, or a window manager posts `windowsChanged`. With `pausesBehindWindows`
/// off (the menu bar's "Pause Behind Windows"), only the first counts: it keeps drawing
/// behind windows, and pauses only while nothing of it shows.
final class Visibility {
    /// Window managers that move windows without macOS noticing (AeroSpace hides a workspace by
    /// moving its windows into a corner) can post this: notifyutil -p io.github.cosmoplayer.mac.windows-changed
    static let windowsChanged = "io.github.cosmoplayer.mac.windows-changed"
    private static let pollInterval = 0.2, hiddenAbove = 0.9, gridStep: CGFloat = 64

    private(set) var visible = true
    var pausesBehindWindows: Bool { didSet { check() } }
    private let window: NSWindow
    private let onChange: (Bool) -> Void
    private var notifyToken: Int32 = NOTIFY_TOKEN_INVALID

    /// `onChange` runs on the main thread, with the new state, each time it changes.
    init(window: NSWindow, pausesBehindWindows: Bool, onChange: @escaping (Bool) -> Void) {
        self.window = window
        self.pausesBehindWindows = pausesBehindWindows
        self.onChange = onChange

        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                               object: window, queue: .main) { [weak self] _ in self?.check() }
        let poll = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in self?.check() }
        poll.tolerance = Self.pollInterval / 5
        RunLoop.main.add(poll, forMode: .common)

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.checkSoon() }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in self?.checkSoon() }
        notify_register_dispatch(Self.windowsChanged, &notifyToken, .main) { [weak self] _ in self?.checkSoon() }
    }

    deinit { notify_cancel(notifyToken) }

    private func check() {
        let on = window.occlusionState.contains(.visible) && (!pausesBehindWindows || coveredFraction() <= Self.hiddenAbove)
        guard on != visible else { return }
        visible = on
        onChange(on)
    }

    /// Something just changed the windows: check now and while their animations finish.
    private func checkSoon() {
        check()
        for delay in [0.12, 0.3, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.check() }
        }
    }

    /// How much of the wallpaper other apps' ordinary windows cover, 0...1, sampled on a grid
    /// (about 0.3 ms).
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
        var y = area.minY + Self.gridStep / 2
        while y < area.maxY {
            var x = area.minX + Self.gridStep / 2
            while x < area.maxX {
                total += 1
                let p = CGPoint(x: x, y: y)
                if rects.contains(where: { $0.contains(p) }) { hit += 1 }
                x += Self.gridStep
            }
            y += Self.gridStep
        }
        return total > 0 ? Double(hit) / Double(total) : 0
    }
}
