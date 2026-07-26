import SwiftUI
import LayerLensCore

/// Menu bar dropdown content. Deliberately minimal: every keyboard-
/// specific action (configure, connect, disconnect, pin overlay) lives
/// in Settings or the Configure window. The menu is just an entry
/// point: open the app, see the about, check for updates, quit.
struct MenuBarMenuView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(AppState.self) private var state

    let updater: UpdateController

    var body: some View {
        // Vial lock controls, but only while matrix inference is what's
        // driving layers — that's the only situation where the lock decides
        // whether the overlay works. Sitting here rather than only in
        // Settings because the menu bar icon is already where the "unlocked"
        // warning shows up, so it's where someone looks when they notice it.
        if let conn = state.focusedConnection, conn.isInferringFromMatrix {
            switch conn.vialLock {
            case .locked, .unknown:
                Button("Unlock Keyboard…") {
                    openWindow(id: "unlock")
                    NSApp.activate()
                }
            case .unlocked:
                Button("Lock Keyboard") {
                    Task { await conn.lockVial() }
                }
            case .unlocking:
                Button("Unlocking…") {
                    openWindow(id: "unlock")
                    NSApp.activate()
                }
            }
            Divider()
        }

        Button("Settings…") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",", modifiers: [.command])

        Button("About LayerLens") {
            openWindow(id: "about")
            NSApp.activate()
        }

        Button("Check for Updates…") {
            updater.checkForUpdates()
            NSApp.activate()
        }

        Divider()

        Button("Quit LayerLens") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: [.command])
    }
}
