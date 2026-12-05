import Foundation
import IOKit.ps

/// Whether the Mac runs on mains power, and a callback when its power source changes.
@MainActor
enum PowerSource {
    private static var onChange: (() -> Void)?
    private static var runLoopSource: CFRunLoopSource?

    /// True on AC or UPS power, and on Macs without a battery.
    static var isExternal: Bool {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let type = IOPSGetProvidingPowerSourceType(snapshot).takeUnretainedValue() as String
        return type != kIOPMBatteryPowerKey
    }

    /// Calls `action` on the main run loop whenever any power source changes (also on battery
    /// level updates, so compare `isExternal` with its last value).
    static func observe(_ action: @escaping () -> Void) {
        onChange = action
        guard runLoopSource == nil,
              let source = IOPSNotificationCreateRunLoopSource({ _ in
                  MainActor.assumeIsolated { PowerSource.onChange?() }
              }, nil)?.takeRetainedValue() else { return }
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
}
