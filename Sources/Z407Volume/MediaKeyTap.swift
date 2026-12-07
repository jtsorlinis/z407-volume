import AppKit
import IOKit.hidsystem

/// Active CGEventTap on system-defined (media key) events. Consuming the volume keys here stops
/// macOS from handling them, which also suppresses the "volume locked" HUD. The mute key always
/// passes through: the Z407 has no real mute command (see README › Mute).
/// Requires Accessibility permission; `start()` returns false until it is granted.
/// Used only from the main thread; the tap's run loop source is on the main run loop.
final class MediaKeyTap {
    enum Key { case volumeUp, volumeDown }

    var onPress: (@MainActor (Key) -> Void)?
    /// When false, all keys pass through to macOS untouched.
    var isIntercepting = false
    var isRunning: Bool { tap != nil }

    private var tap: CFMachPort?

    func start() -> Bool {
        if tap != nil { return true }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << NX_SYSDEFINED,
            callback: mediaKeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        return true
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let passThrough = Unmanaged.passUnretained(event)
        // macOS disables taps that are slow or when secure input toggles; turn it back on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return passThrough
        }
        guard isIntercepting, type.rawValue == NX_SYSDEFINED,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else { return passThrough }

        let data1 = nsEvent.data1
        let key: Key
        switch Int32((data1 & 0xFFFF_0000) >> 16) {
        case NX_KEYTYPE_SOUND_UP: key = .volumeUp
        case NX_KEYTYPE_SOUND_DOWN: key = .volumeDown
        default: return passThrough
        }
        // Key-down and auto-repeat both arrive as the down state (repeat flag in bit 0); key-up
        // is swallowed too so macOS never sees half a keypress.
        if (data1 & 0xFF00) >> 8 == NX_KEYDOWN, let onPress {
            MainActor.assumeIsolated { onPress(key) }
        }
        return nil
    }
}

private func mediaKeyTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
}
