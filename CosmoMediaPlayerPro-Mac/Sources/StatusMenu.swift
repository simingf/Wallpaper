import AppKit
import ServiceManagement

/// The menu bar icon (the counterpart of upstream's tray icon, which also holds its pause rules):
/// Pause Behind Windows, Start at Login and Quit.
final class StatusMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let pauseItem = NSMenuItem(title: "Pause Behind Windows", action: #selector(togglePause), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let setPause: (Bool) -> Void

    /// `setPause` is told each time the user switches Pause Behind Windows.
    init(pausesBehindWindows: Bool, setPause: @escaping (Bool) -> Void) {
        self.setPause = setPause
        super.init()
        pauseItem.state = pausesBehindWindows ? .on : .off
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 18, height: 18)
            item.button?.image = icon
        }
        let menu = NSMenu()
        menu.delegate = self
        pauseItem.target = self
        pauseItem.toolTip = "Off: keep the wallpaper moving behind windows (it uses much more energy)"
        menu.addItem(pauseItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Cosmo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
    }

    /// Read the login item's state each time the menu opens: it can also be changed in System Settings.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let status = SMAppService.mainApp.status
        loginItem.title = status == .requiresApproval ? "Start at Login (allow in System Settings)" : "Start at Login"
        loginItem.state = status == .enabled ? .on : status == .requiresApproval ? .mixed : .off
    }

    @objc private func togglePause() {
        pauseItem.state = pauseItem.state == .on ? .off : .on
        setPause(pauseItem.state == .on)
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
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}
