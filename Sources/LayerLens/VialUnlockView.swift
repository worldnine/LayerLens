import SwiftUI
import AppKit
import LayerLensCore

/// Reaches the hosting `NSWindow`, for the window-level behaviour SwiftUI's
/// `Window` scene doesn't expose.
private struct WindowAccessor: NSViewRepresentable {
    let configure: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // The view isn't in a window yet during makeNSView; one runloop turn
        // later it is.
        DispatchQueue.main.async {
            if let window = view.window { configure(window) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Modal-ish window that walks the user through Vial's unlock handshake.
///
/// It exists mainly to take keyboard focus. Unlocking means physically
/// holding a couple of ordinary keys — `A` and `S` on some boards — and those
/// keystrokes go wherever focus happens to be. Without this window that's the
/// user's editor, which gets "as" typed into it, or worse a shortcut fires.
/// Bringing LayerLens forward for the duration puts the keystrokes somewhere
/// with nothing to type into.
///
/// The alternative, swallowing the events with a CGEventTap, would mean asking
/// for Accessibility permission just to avoid stray characters. Not worth it.
struct VialUnlockView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            if let conn = state.focusedConnection, conn.supportsVialLock {
                content(for: conn)
            } else {
                Text("No Vial keyboard connected.")
                    .foregroundStyle(.secondary)
                Button("Close") { dismiss() }
            }
        }
        .padding(28)
        .frame(width: 420)
        .background(
            WindowAccessor { window in
                // Float above other apps, but don't become key. This window
                // often opens by itself, and a window that appears behind
                // whatever you're working in gets missed entirely — which
                // defeats the point of opening it. Focus is a separate thing
                // and still waits for the Unlock button.
                window.level = .floating
                window.orderFrontRegardless()
            }
        )
    }

    /// Take focus, then start the handshake.
    ///
    /// Focus is grabbed here rather than when the window appears, because the
    /// window can appear on its own — LayerLens opens it when it finds a
    /// locked keyboard it needs unlocked. Yanking focus out of whatever
    /// someone is typing into, unprompted, would be obnoxious. Pressing
    /// Unlock is the moment it becomes necessary: from then on the keystrokes
    /// have to land here rather than in their editor.
    private func beginUnlock(_ conn: ActiveConnection) {
        NSApp.activate(ignoringOtherApps: true)
        Task { await conn.unlockVial() }
    }

    @ViewBuilder
    private func content(for conn: ActiveConnection) -> some View {
        switch conn.vialLock {
        case .unlocked:
            Image(systemName: "lock.open")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text("Unlocked")
                .font(.headline)
            Text(
                "This keyboard now reports which keys are held to any app that asks, for as "
                    + "long as it stays unlocked. LayerLens re-locks it when you quit."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)

        case .unlocking(let remaining):
            ProgressView()
            Text("Hold the unlock keys")
                .font(.headline)
            comboLabel(for: conn)
            Text(
                remaining > 0
                    ? "\(remaining) still to go — keep holding."
                    : "Almost there — keep holding."
            )
            .font(.callout)
            .foregroundStyle(.secondary)

        case .locked, .unknown:
            Image(systemName: "lock")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Unlock this keyboard?")
                .font(.headline)
            comboLabel(for: conn)
            Text(
                "Layer inference reads which keys are held, and the firmware only allows that "
                    + "while unlocked. An unlocked keyboard will answer any app that asks, "
                    + "without a macOS permission prompt — so unlock it while you want live "
                    + "layers, and lock it again when you're done."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Unlock") { beginUnlock(conn) }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder
    private func comboLabel(for conn: ActiveConnection) -> some View {
        let combo = conn.vialUnlockComboLabels
        if combo.isEmpty {
            Text("Check your keyboard's documentation for its unlock combination.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        } else {
            HStack(spacing: 8) {
                ForEach(Array(combo.enumerated()), id: \.offset) { index, key in
                    if index > 0 {
                        Text("+").foregroundStyle(.secondary)
                    }
                    Text(key)
                        .font(.title3.monospaced().bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color.secondary.opacity(0.18))
                        )
                }
            }
        }
    }
}
