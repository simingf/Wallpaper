import Foundation
import IOKit.ps

/// Whether the Mac is saving energy: on battery or in Low Power Mode.
final class Power {
    private let onChange: () -> Void
    private var source: CFRunLoopSource?

    /// `onChange` runs on the main thread whenever the power source or Low Power Mode may have
    /// changed (also for battery level changes: compare `saving` with the last value).
    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let context = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ context in
            Unmanaged<Power>.fromOpaque(context!).takeUnretainedValue().onChange()
        }, context)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) {
            [weak self] _ in self?.onChange()
        }
    }

    deinit { if let source { CFRunLoopSourceInvalidate(source) } }

    var saving: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled ||
            (IOPSGetProvidingPowerSourceType(nil)?.takeRetainedValue() as String?) == kIOPMBatteryPowerKey
    }
}
