import AppKit
import Carbon.HIToolbox
import LayerLensCore

/// System-wide hotkey that toggles the overlay from any app.
///
/// Carbon's `RegisterEventHotKey` rather than an `NSEvent` global monitor,
/// for two reasons. A registered hotkey *consumes* the keystroke, so the
/// shortcut doesn't also type into whatever app has focus. And it needs no
/// Input Monitoring grant: `KeystrokeListener` already asks for that to
/// highlight keys as you type, but the overlay toggle should keep working
/// for someone who declined the prompt.
///
/// Carbon is old but not deprecated for this API, and there's no AppKit or
/// SwiftUI equivalent for a global hotkey that swallows its keystroke.
@MainActor
final class GlobalHotKey {
    /// ⌃⌘L — L for LayerLens.
    ///
    /// Option is deliberately left out. Tiling window managers (AeroSpace,
    /// yabai, Amethyst) conventionally claim the entire `alt-` space for
    /// themselves, so any combination containing Option is likely to be
    /// taken on exactly the kind of setup that also wants a keymap overlay.
    /// ⌃⌘ is comparatively quiet and isn't reserved by the system.
    ///
    /// Not user-configurable yet — that needs a shortcut recorder control,
    /// which is a bigger piece of UI than this is worth for now.
    private static let keyCode = UInt32(kVK_ANSI_L)
    private static let modifiers = UInt32(controlKey | cmdKey)

    /// Arbitrary but stable, so the handler can tell our hotkey apart from
    /// any other registration living in this process.
    private static let hotKeyID: UInt32 = 0x4C_4C  // "LL"
    private static let signature: OSType = 0x4C59_4E53  // "LYNS"

    /// Rendered in Settings so the label and the registration can't drift.
    static let displayName = "⌃⌘L"

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: @MainActor () -> Void

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    var isRegistered: Bool { hotKeyRef != nil }

    /// Idempotent. Failure is non-fatal and logged: the usual cause is
    /// another app already owning the combination, and there's nothing to do
    /// about that beyond telling the user where to look.
    func register() {
        guard hotKeyRef == nil else { return }

        if handlerRef == nil {
            var spec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                { _, event, userData in
                    guard let event, let userData else {
                        return OSStatus(eventNotHandledErr)
                    }
                    var id = EventHotKeyID()
                    let read = GetEventParameter(
                        event,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &id
                    )
                    guard read == noErr, id.id == GlobalHotKey.hotKeyID else {
                        return OSStatus(eventNotHandledErr)
                    }
                    // Carbon dispatches hotkey events on the main run loop,
                    // so we're already where `action` needs to run.
                    MainActor.assumeIsolated {
                        Unmanaged<GlobalHotKey>.fromOpaque(userData)
                            .takeUnretainedValue()
                            .action()
                    }
                    return noErr
                },
                1,
                &spec,
                Unmanaged.passUnretained(self).toOpaque(),
                &handlerRef
            )
            guard status == noErr else {
                Log.warn("[hotkey] InstallEventHandler failed (\(status)). Overlay hotkey unavailable")
                return
            }
        }

        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            Self.keyCode,
            Self.modifiers,
            EventHotKeyID(signature: Self.signature, id: Self.hotKeyID),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            Log.warn(
                "[hotkey] RegisterEventHotKey failed (\(status)). "
                    + "\(Self.displayName) is probably taken by another app"
            )
            return
        }
        hotKeyRef = ref
        Log.info("[hotkey] \(Self.displayName) registered for overlay toggle")
    }

    /// Idempotent. Deliberately leaves the event handler installed:
    /// re-registering later is cheap, and tearing the handler down would
    /// race any event already in flight.
    func unregister() {
        guard let ref = hotKeyRef else { return }
        UnregisterEventHotKey(ref)
        hotKeyRef = nil
        Log.info("[hotkey] \(Self.displayName) released")
    }
}
