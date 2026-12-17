import AppKit

/// The wallpaper window lies beneath Finder's desktop icons and never gets mouse input.
/// Like upstream's DesktopInput.cs, this reports the pointer to the page as fractions of the
/// wallpaper ("move" | "down" | "up" | "click" | "wheel:<n>"), and the page turns that into
/// ordinary mouse events.
///
/// Presses on the page's controls (the rectangles the page reports with "hit:") must not also
/// reach the desktop. A transparent "catcher" window just above the icons covers the wallpaper;
/// it lets every click through, except while the pointer is over one of those rectangles.
/// No Accessibility or Input Monitoring permission is needed for any of this.
final class DesktopInput {
    private let wallpaper: NSWindow
    private let catcher: NSPanel
    private let report: (Double, Double, String) -> Void
    private var controls: [Double] = []            // x0,y0,x1,y1 ... as fractions of the wallpaper
    private var monitors: [Any] = []
    private var overControl = false
    private var lastMove = 0.0

    init(wallpaper: NSWindow, report: @escaping (Double, Double, String) -> Void) {
        self.wallpaper = wallpaper
        self.report = report
        catcher = NSPanel(contentRect: wallpaper.frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        catcher.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        catcher.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        catcher.isOpaque = false
        catcher.backgroundColor = .clear
        catcher.hasShadow = false
        catcher.ignoresMouseEvents = true
        catcher.isReleasedWhenClosed = false
        let view = CatcherView()
        view.owner = self
        catcher.contentView = view
        catcher.orderFront(nil)

        // Moves anywhere decide whether the catcher takes the next press. Presses that reach
        // the bare desktop are reported too (a click on the empty desktop closes the settings panel).
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in self?.moved() } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] e in self?.moved(); return e } as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            self?.desktopPress(e)
        } as Any)
    }

    func fit() { catcher.setFrame(wallpaper.frame, display: false) }

    func setControls(_ list: String) {
        let r = list.split(separator: ",").compactMap { Double($0) }
        controls = Array(r.prefix(r.count / 4 * 4))
    }

    /// The mouse position as fractions of the wallpaper, top-left origin.
    fileprivate func fractions(_ p: NSPoint = NSEvent.mouseLocation) -> (Double, Double) {
        let f = wallpaper.frame
        return ((p.x - f.minX) / f.width, (f.maxY - p.y) / f.height)
    }

    private func onControl(_ fx: Double, _ fy: Double) -> Bool {
        var i = 0
        while i + 3 < controls.count {
            if fx >= controls[i] && fx <= controls[i + 2] && fy >= controls[i + 1] && fy <= controls[i + 3] { return true }
            i += 4
        }
        return false
    }

    fileprivate var dragging = false

    private func moved() {
        let (fx, fy) = fractions()
        let over = fx >= 0 && fx <= 1 && fy >= 0 && fy <= 1 && onControl(fx, fy)
        // Decided on every move, so a press right after the pointer stops lands where it shows.
        if !dragging && catcher.ignoresMouseEvents == over { catcher.ignoresMouseEvents = !over }
        // Only the controls react to hovering: the page hears nothing while the pointer is elsewhere,
        // apart from one last move when it leaves them (which clears the hover highlight). Over them,
        // about 30 moves a second is plenty; entering and leaving are always reported.
        let now = ProcessInfo.processInfo.systemUptime
        if over != overControl || (over && now - lastMove >= 1.0 / 30) {
            lastMove = now
            report(fx, fy, "move")
        }
        overControl = over
    }

    private var desktopDownAt: NSPoint?

    private func desktopPress(_ e: NSEvent) {
        let p = NSEvent.mouseLocation
        let (fx, fy) = fractions(p)
        guard fx >= 0, fx <= 1, fy >= 0, fy <= 1 else { return }
        if e.type == .leftMouseDown {
            guard Self.isDesktop(at: p) else { desktopDownAt = nil; return }
            desktopDownAt = p
            report(fx, fy, "down")
        } else if let down = desktopDownAt {
            desktopDownAt = nil
            report(fx, fy, abs(p.x - down.x) < 12 && abs(p.y - down.y) < 12 ? "click" : "up")
        }
    }

    /// Is the topmost window at this point the desktop (Finder's icons, the desktop picture, this wallpaper)?
    private static func isDesktop(at p: NSPoint) -> Bool {
        let number = NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0)
        guard number > 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(number)) as? [[String: Any]],
              let layer = info.first?[kCGWindowLayer as String] as? Int else { return true }
        return layer < 0
    }

    fileprivate func send(_ fx: Double, _ fy: Double, _ type: String) { report(fx, fy, type) }
}

private final class CatcherView: NSView {
    weak var owner: DesktopInput?
    private var downAt = NSPoint.zero

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func at(_ e: NSEvent) -> (Double, Double) {
        owner?.fractions(window?.convertPoint(toScreen: e.locationInWindow) ?? NSEvent.mouseLocation) ?? (0, 0)
    }

    override func mouseDown(with e: NSEvent) {
        downAt = e.locationInWindow
        owner?.dragging = true
        let (x, y) = at(e)
        owner?.send(x, y, "down")
    }

    override func mouseDragged(with e: NSEvent) {
        let (x, y) = at(e)
        owner?.send(x, y, "move")
    }

    override func mouseUp(with e: NSEvent) {
        owner?.dragging = false
        let p = e.locationInWindow
        let (x, y) = at(e)
        owner?.send(x, y, abs(p.x - downAt.x) < 12 && abs(p.y - downAt.y) < 12 ? "click" : "up")
    }

    override func scrollWheel(with e: NSEvent) {
        // Upstream sends Windows wheel units (+120 a notch away from the user).
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 3 : e.scrollingDeltaY * 40
        guard abs(dy) >= 1 else { return }
        let (x, y) = at(e)
        owner?.send(x, y, "wheel:\(Int(dy))")
    }
}
