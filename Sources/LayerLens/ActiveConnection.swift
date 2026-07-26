import Foundation
import SwiftUI
import AppKit
import LayerLensCore

/// Position of a key in the firmware's switch matrix. Used as the
/// identity of the currently-edited key in the Configure window's
/// Keymap tab. Hashable so SwiftUI can drive selection/animation on it.
struct KeyMatrix: Hashable, Sendable {
    let row: Int
    let col: Int
}

/// One live connection to a Raw HID keyboard. Owns the HIDDevice + VIAClient
/// and the read keymap/layer state. AppState holds a dictionary of these,
/// keyed by IOKit registry path.
@MainActor
@Observable
final class ActiveConnection: Identifiable {
    let id: String
    let keyboard: DiscoveredKeyboard

    var protocolVersion: UInt16 = 0

    var definition: KeyboardDefinition?
    /// Where `definition` came from. Set by `bootstrap` based on the
    /// resolver path that won. Surfaced in the Configure window's stats
    /// row so the user can tell the registry from the device fetch.
    var layoutSource: LayoutSource?
    var keymap: [[[UInt16]]] = []
    var selectedLayer: Int = 0
    /// The key currently being edited in the Configure window's Keymap
    /// tab. `nil` collapses the keycode picker panel. Lives on the
    /// connection (not view @State) so it survives tab switches.
    var selectedKey: KeyMatrix?
    /// Most recent firmware-write failure message. The Configure window
    /// surfaces this as a toast at the bottom of the picker, then a
    /// short auto-dismiss task clears it back to nil.
    var writeError: String?
    /// Last keycodes the user assigned, newest first. Drives the "Recent"
    /// row at the top of the picker. Capped at 12 entries; reset is keyed
    /// per-connection (so each board gets its own recents).
    var recentKeycodes: [UInt16] = []
    var activeLayerMask: UInt32 = 0
    var hasLiveLayerEvents: Bool = false
    var error: String?

    /// Parsed VIA `menus` (lighting / indicators / extras). Populated at
    /// bootstrap from the cached VIA JSON; empty if the board doesn't ship one.
    var menus: [VIAMenuNode] = []

    /// Direct VIA client handle for the config UI to issue customGetValue /
    /// customSetValue / customSave commands. Read-only; connection lifecycle
    /// stays in this class.
    var via: VIAClient { client }

    private let device: HIDDevice
    private let client: VIAClient
    private var notifyTask: Task<Void, Never>?

    init(keyboard: DiscoveredKeyboard, device: HIDDevice, client: VIAClient) {
        self.id = keyboard.info.registryPath
        self.keyboard = keyboard
        self.device = device
        self.client = client
    }

    /// Read protocol version, layout, keymap. The layout source order is:
    /// (1) user override (Configure → Connection → Layout source → Custom),
    /// (2) Vial firmware fetch when protocol v9 is reported, (3) bundled
    /// VIA manifest for everyone else.
    func bootstrap(
        layoutResolver: LayoutResolver,
        customLayoutOverride: URL? = nil
    ) async throws {
        let startedAt = ContinuousClock.now
        let version = try await client.protocolVersion()
        protocolVersion = version
        guard version >= VIAKeycodeMap.minSupportedProtocolVersion else {
            throw BootstrapError.unsupportedProtocolVersion(version)
        }
        if version == 9 {
            Log.info("[bootstrap] \(keyboard.displayName): Vial detected (proto v9), fetching layout from device")
        }

        let definition: KeyboardDefinition
        let source: LayoutSource
        if let override = customLayoutOverride {
            definition = try LayoutResolver.loadFromFile(
                override,
                vendorID: keyboard.info.vendorID,
                productID: keyboard.info.productID
            )
            source = .userProvided
        } else {
            definition = try await layoutResolver.resolve(
                vendorID: keyboard.info.vendorID,
                productID: keyboard.info.productID,
                viaProtocolVersion: version,
                client: client
            )
            source = (version == 9) ? .vialDevice : .viaRegistry
        }
        self.definition = definition
        self.layoutSource = source

        // Timings, because how long each stage takes varies by orders of
        // magnitude across firmware and transports — a wireless split has
        // measured 30ms to 470ms per round-trip — and "connecting is slow"
        // is impossible to act on without knowing which stage is slow.
        Log.info(
            String(
                format: "[bootstrap] %@: layout resolved in %.1fs (%@)",
                keyboard.displayName, Self.seconds(since: startedAt), "\(source)"
            )
        )

        let layerCountAt = ContinuousClock.now
        let layers = try await client.layerCount()
        let keymapAt = ContinuousClock.now
        let keymap = try await client.readKeymap(
            layers: Int(layers),
            rows: definition.rows,
            cols: definition.cols
        )
        self.keymap = keymap
        self.selectedLayer = 0
        Log.info(
            String(
                format: "[bootstrap] %@: %d layers in %.1fs, keymap (%dx%d) in %.1fs",
                keyboard.displayName, Int(layers),
                Self.seconds(since: layerCountAt, to: keymapAt),
                definition.rows, definition.cols,
                Self.seconds(since: keymapAt)
            )
        )

        // Parse the keyboard's VIA menu definition from the same cached JSON
        // we just used for layout. Free of charge: no extra round-trip.
        let menusAt = ContinuousClock.now
        self.menus = await layoutResolver.menus(
            vendorID: keyboard.info.vendorID,
            productID: keyboard.info.productID
        )
        Log.info(
            String(
                format: "[bootstrap] %@: menus in %.1fs, total %.1fs",
                keyboard.displayName,
                Self.seconds(since: menusAt),
                Self.seconds(since: startedAt)
            )
        )
    }

    private static func seconds(
        since start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant = .now
    ) -> Double {
        let d = end - start
        return Double(d.components.seconds)
            + Double(d.components.attoseconds) / 1_000_000_000_000_000_000
    }

    // MARK: - Vial lock

    /// Vial's lock state, as far as we last observed it.
    ///
    /// Matters because matrix-based layer inference only works while
    /// unlocked: a locked keyboard reports an empty matrix rather than an
    /// error, so without surfacing this the feature just silently shows
    /// layer 0 forever.
    enum VialLock: Equatable {
        case unknown
        case locked
        case unlocked
        /// Handshake in flight; the firmware is waiting for its unlock keys.
        case unlocking(keysRemaining: UInt8)

        var isUnlocked: Bool { self == .unlocked }
    }

    var vialLock: VialLock = .unknown

    /// Matrix positions the firmware wants held to unlock, as reported by
    /// `get_unlock_status`. Empty until we've asked, or if it reports none.
    var vialUnlockCombo: [MatrixPosition] = []

    /// True while layers are coming from matrix inference rather than the
    /// firmware module.
    ///
    /// Distinct from `hasLiveLayerEvents`, which the inference loop sets too
    /// (it feeds the same event path), and so can't be used to tell the two
    /// sources apart. The UI needs the distinction: a locked keyboard only
    /// matters when inference is what's driving things.
    var isInferringFromMatrix = false

    func beginMatrixInference() { isInferringFromMatrix = true }
    func endMatrixInference() { isInferringFromMatrix = false }

    /// Set by `AppState` so the connection can ask for the unlock window.
    weak var appState: AppState?

    private var hasRequestedUnlockPrompt = false

    /// Ask for the unlock window, at most once per connection.
    func requestUnlockPromptOnce() {
        guard !hasRequestedUnlockPrompt else { return }
        hasRequestedUnlockPrompt = true
        appState?.requestUnlockPrompt()
    }

    /// Only Vial firmware has a lock to speak of.
    var supportsVialLock: Bool { protocolVersion == 9 }

    func refreshVialLock() async {
        guard supportsVialLock else { return }
        guard let status = try? await client.vialUnlockStatus() else {
            vialLock = .unknown
            return
        }
        vialLock = status.unlocked ? .unlocked : .locked
        if !status.unlockCombo.isEmpty {
            vialUnlockCombo = status.unlockCombo
        }
    }

    /// The unlock combination as key names, resolved through the base layer.
    /// Falls back to matrix coordinates for positions the layout doesn't draw.
    var vialUnlockComboLabels: [String] {
        vialUnlockCombo.map { position in
            guard keymap.indices.contains(0),
                keymap[0].indices.contains(position.row),
                keymap[0][position.row].indices.contains(position.col)
            else { return position.description }
            let keycode = keymap[0][position.row][position.col]
            return QMKKeycodeFormatter.label(for: keycode, protocolVersion: protocolVersion)?.tap
                ?? position.description
        }
    }

    /// Run Vial's unlock handshake, updating `vialLock` as it progresses.
    ///
    /// Unlocking is physical by design: the firmware waits for its own key
    /// combination to be held, so all this can do is start the handshake and
    /// report how many keys are still outstanding. Which keys those are comes
    /// from the firmware's config and isn't always in the layout definition,
    /// so we can't name them — the keyboard's own documentation can.
    func unlockVial() async {
        guard supportsVialLock else { return }
        do {
            try await client.vialUnlockStart()
        } catch {
            Log.warn("[vial] \(keyboard.displayName): unlock_start failed: \(error)")
            await refreshVialLock()
            return
        }
        vialLock = .unlocking(keysRemaining: 0)
        Log.info("[vial] \(keyboard.displayName): unlock handshake started")

        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if Task.isCancelled { break }
            if let poll = try? await client.vialUnlockPoll() {
                if poll.unlocked {
                    vialLock = .unlocked
                    Log.info("[vial] \(keyboard.displayName): unlocked")
                    return
                }
                vialLock = .unlocking(keysRemaining: poll.keysRemaining)
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        Log.warn("[vial] \(keyboard.displayName): unlock timed out after 30s")
        await refreshVialLock()
    }

    /// Re-lock. Worth offering prominently: while unlocked, any process that
    /// can open Raw HID can read which keys are held.
    func lockVial() async {
        guard supportsVialLock else { return }
        do {
            try await client.vialLock()
            vialLock = .locked
            Log.info("[vial] \(keyboard.displayName): locked")
        } catch {
            Log.warn("[vial] \(keyboard.displayName): lock failed: \(error)")
            await refreshVialLock()
        }
    }

    // MARK: - Layer cycling

    /// Keycodes that mean "nothing is bound here": KC_NO and KC_TRANSPARENT.
    private static let unassignedKeycodes: Set<UInt16> = [0x0000, 0x0001]

    /// Minimum number of assigned keys for a layer to be worth cycling to.
    ///
    /// Strictly empty layers barely exist in practice. Encoder positions sit
    /// in the keymap like any other matrix cell, and firmware defaults tend
    /// to leave one or two assigned on *every* layer — a Cornix keeps an
    /// encoder mute (0x00A8) and an encoder click (0x00D3) on all ten layers,
    /// so layers 5-9 hold exactly two keycodes and nothing else. Both
    /// positions are in the physical layout, so filtering by "does the layout
    /// draw this cell" doesn't help either. Treating two-or-fewer as unused
    /// skips those without hiding a layer that carries a real, if sparse,
    /// arrangement (the sparsest real layer on that board holds twelve).
    private static let minimumAssignedKeys = 3

    /// Number of keys actually bound on `layer`.
    private func assignedKeyCount(onLayer layer: Int) -> Int {
        guard keymap.indices.contains(layer) else { return 0 }
        return keymap[layer].reduce(0) { total, row in
            total + row.count { !Self.unassignedKeycodes.contains($0) }
        }
    }

    /// Layers worth showing, in order. Layer 0 is always included — it's the
    /// base layer, and a keyboard whose base layer is empty has bigger
    /// problems than this overlay.
    var populatedLayers: [Int] {
        let populated = keymap.indices.filter { layer in
            layer == 0 || assignedKeyCount(onLayer: layer) >= Self.minimumAssignedKeys
        }
        return populated.isEmpty ? Array(keymap.indices.prefix(1)) : Array(populated)
    }

    /// Move `selectedLayer` by `step` places through `populatedLayers`,
    /// wrapping at both ends. A step of +1 from the last populated layer
    /// lands back on the first.
    ///
    /// If the current layer isn't in the list (the firmware reported a live
    /// layer we'd otherwise skip), we step from the nearest populated layer
    /// at or below it, so cycling stays predictable instead of jumping.
    func cycleLayer(by step: Int) {
        let layers = populatedLayers
        guard layers.count > 1 else { return }
        let index =
            layers.firstIndex(of: selectedLayer)
            ?? layers.lastIndex(where: { $0 < selectedLayer })
            ?? 0
        let next = (index + step % layers.count + layers.count) % layers.count
        selectedLayer = layers[next]
    }

    /// Write a single keycode at `(layer, row, col)` in the live keymap.
    /// Optimistically updates the observed `keymap` array (so the UI flips
    /// immediately), then issues VIA's dynamic_keymap_set_keycode (0x05).
    /// On firmware error/timeout, reverts the local change and surfaces
    /// the failure via `writeError` (auto-dismissed) before rethrowing.
    func setKeycode(layer: Int, row: Int, col: Int, keycode: UInt16) async throws {
        guard layer >= 0, layer < keymap.count,
              row >= 0, row < keymap[layer].count,
              col >= 0, col < keymap[layer][row].count
        else {
            throw VIAError.invalidArgument(
                "(\(layer), \(row), \(col)) out of bounds for keymap \(keymap.count)L × \(keymap.first?.count ?? 0)R × \(keymap.first?.first?.count ?? 0)C"
            )
        }
        let previous = keymap[layer][row][col]
        keymap[layer][row][col] = keycode
        do {
            _ = try await client.setKeycode(layer: layer, row: row, col: col, keycode: keycode)
            pushRecent(keycode)
        } catch {
            keymap[layer][row][col] = previous
            Log.error(
                "[setKeycode] revert (\(layer),\(row),\(col)) "
                + String(format: "0x%04X→0x%04X", keycode, previous)
                + ": \(error)"
            )
            await flashWriteError(
                "Couldn't write " + String(format: "0x%04X", keycode)
                + " — \(error.localizedDescription)"
            )
            throw error
        }
    }

    /// Issue VIA's `dynamic_keymap_reset` (0x06) and re-fetch the keymap
    /// so the local view matches firmware-default state. Destructive; the
    /// caller is expected to have confirmed with the user.
    func resetKeymap() async throws {
        guard let definition else {
            throw VIAError.invalidArgument("Cannot reset keymap: no layout loaded yet.")
        }
        do {
            try await client.resetKeymap()
            let layers = try await client.layerCount()
            let fresh = try await client.readKeymap(
                layers: Int(layers),
                rows: definition.rows,
                cols: definition.cols
            )
            keymap = fresh
            selectedKey = nil
            recentKeycodes.removeAll()
        } catch {
            Log.error("[resetKeymap] failed: \(error)")
            await flashWriteError("Couldn't reset keymap — \(error.localizedDescription)")
            throw error
        }
    }

    /// Push a freshly-assigned keycode onto the recents list. De-duplicates
    /// (existing entries move to the front) and caps at 12 entries.
    private func pushRecent(_ kc: UInt16) {
        // KC_NO and KC_TRNS are common but not interesting to suggest.
        guard kc != 0x0000, kc != 0x0001 else { return }
        recentKeycodes.removeAll { $0 == kc }
        recentKeycodes.insert(kc, at: 0)
        if recentKeycodes.count > 12 { recentKeycodes.removeLast(recentKeycodes.count - 12) }
    }

    /// Show a transient error toast in the Configure window picker. Each
    /// flash supersedes any previous one; auto-clears after 4 seconds.
    private var writeErrorClearTask: Task<Void, Never>?
    private func flashWriteError(_ message: String) async {
        writeError = message
        writeErrorClearTask?.cancel()
        writeErrorClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.writeError = nil }
        }
    }

    /// Start mirroring the device's active layers. The firmware module
    /// can deliver state in two ways and the keymap chooses which:
    ///
    /// - Poll: host sends `[0xF1, 0x00]`, firmware replies with the
    ///   tracked layer state. Vial / VIA-safe.
    /// - Push: firmware emits unsolicited `0xF1` reports on every layer
    ///   transition. Required for QMK Bluetooth setups where Raw HID
    ///   OUT can't reach the MCU.
    ///
    /// We listen for both at once. The push listener runs unconditionally
    /// (it's just consuming a stream that's empty unless the firmware
    /// pushes); the poll loop only starts if the initial probe answers.
    /// A single firmware can do both and the host won't double-fire,
    /// because `handleEvent` ignores no-op transitions where the layer
    /// state already matches what the overlay is showing.
    func startNotifyStream(
        matrixInferenceEnabled: Bool = false,
        onEvent: @escaping @Sendable @MainActor (LayerLensNotifyEvent) -> Void,
        onModuleDetected: (@Sendable @MainActor () -> Void)? = nil
    ) {
        notifyTask?.cancel()
        let definition = self.definition
        let baseLayer = keymap.first ?? []
        let version = protocolVersion
        Log.debug(
            "[layerlens_notify] \(keyboard.displayName): starting notify stream "
                + "(matrix inference \(matrixInferenceEnabled ? "on" : "off"))"
        )
        notifyTask = Task { [weak self, client, keyboard] in
            Log.debug("[layerlens_notify] \(keyboard.displayName): probing for the module")
            let probe: LayerLensNotifyEvent?
            do {
                probe = try await client.queryLayerState()
            } catch {
                probe = nil
            }
            Log.debug("[layerlens_notify] \(keyboard.displayName): probe returned")
            if let event = probe {
                Log.info("[layerlens_notify] \(keyboard.displayName): poll mode (proto v\(event.protocolVersion))")
                await self?.handleEvent(event, sink: onEvent)
                await onModuleDetected?()
            } else {
                Log.info("[layerlens_notify] \(keyboard.displayName): no poll response. Push-only mode (or module not installed)")
            }

            // No module? Fall back to inferring layers from the switch matrix,
            // if the user opted in. Started as a detached task so it doesn't
            // sit inside the task group below, whose lifetime is tied to the
            // push stream.
            let matrixTask: Task<Void, Never>?
            if probe == nil, matrixInferenceEnabled, let definition {
                matrixTask = Task { [weak self] in
                    await Self.runMatrixInferenceLoop(
                        client: client,
                        weakSelf: self,
                        keyboard: keyboard,
                        inference: MatrixLayerInference(
                            baseLayer: baseLayer,
                            protocolVersion: version
                        ),
                        rows: definition.rows,
                        cols: definition.cols,
                        onEvent: onEvent
                    )
                }
            } else {
                matrixTask = nil
            }
            defer { matrixTask?.cancel() }

            await withTaskGroup(of: Void.self) { group in
                group.addTask { [weak self, client, onEvent] in
                    for await event in client.layerNotifyEvents {
                        if Task.isCancelled { return }
                        await self?.handleEvent(event, sink: onEvent)
                    }
                }
                if let event = probe {
                    group.addTask { [weak self, client, onEvent] in
                        await Self.runPollLoop(
                            client: client,
                            weakSelf: self,
                            initialState: event.layerState,
                            onEvent: onEvent
                        )
                    }
                }
                await group.waitForAll()
            }
        }
    }

    /// How often to sample the switch matrix. The read is request/response,
    /// so the real cadence is whatever the firmware's round-trip allows — on
    /// an nRF52840 wireless split that has measured anywhere from 30ms to
    /// ~470ms. This interval only sets the floor.
    private static let matrixPollInterval: Duration = .milliseconds(25)

    /// Poll the switch matrix and derive layer state from which keys are held.
    ///
    /// For firmware that answers `id_switch_matrix_state` but has no
    /// `layerlens_notify` module — RMK, notably, which is what ships on some
    /// Vial keyboards. Accuracy is bounded by what a snapshot can express;
    /// see `MatrixLayerInference` for which layer keys survive that and which
    /// don't.
    ///
    /// Requires Vial to be unlocked. RMK returns zeros while locked, which is
    /// indistinguishable from "no keys held", so this bails out early rather
    /// than sit in a loop reporting a permanently empty matrix.
    private static func runMatrixInferenceLoop(
        client: VIAClient,
        weakSelf: ActiveConnection?,
        keyboard: DiscoveredKeyboard,
        inference: MatrixLayerInference,
        rows: Int,
        cols: Int,
        onEvent: @escaping @Sendable @MainActor (LayerLensNotifyEvent) -> Void
    ) async {
        guard !inference.holdKeys.isEmpty else {
            Log.info(
                "[matrix-infer] \(keyboard.displayName): no hold-type layer keys "
                    + "on the base layer, nothing to infer"
            )
            return
        }

        // Settle before asking about the lock. `vialUnlockStatus` matches the
        // next report unconditionally — Vial replies overwrite the opcode echo
        // with payload, so there's nothing to match on — and the probe above
        // just timed out, which is exactly when a late reply to the abandoned
        // request can still turn up and be mistaken for this answer.
        try? await Task.sleep(for: .milliseconds(250))

        // Refresh the published lock state — the menu bar badge and overlay
        // banner read it — but never act on it here. A false "locked" reading
        // would otherwise disable inference outright, and this read is easy to
        // get wrong for the reason above. An actually-locked keyboard just
        // reports an empty matrix, which costs a poll per interval and
        // nothing else.
        await weakSelf?.refreshVialLock()
        if await weakSelf?.vialLock == .locked {
            Log.warn(
                "[matrix-infer] \(keyboard.displayName): Vial reports itself locked. If no "
                    + "layers ever show up, unlock it — a locked keyboard reports an empty "
                    + "matrix regardless of what's held"
            )
            // Inference was asked for and can't work like this, so put the
            // unlock window in front of the user rather than making them go
            // looking. Once per connection: after that the menu bar item and
            // the overlay banner are enough, and a window that keeps coming
            // back is worse than one that's missed.
            await weakSelf?.requestUnlockPromptOnce()
        }

        if !inference.unsupportedLayerKeys.isEmpty {
            let positions = inference.unsupportedLayerKeys.keys
                .sorted { ($0.row, $0.col) < ($1.row, $1.col) }
                .map(\.description)
                .joined(separator: ", ")
            Log.warn(
                "[matrix-infer] \(keyboard.displayName): these layer keys can't be tracked "
                    + "from held state and will be ignored: \(positions)"
            )
        }

        Log.info(
            "[matrix-infer] \(keyboard.displayName): inferring layers from "
                + "\(inference.holdKeys.count) hold-type key(s)"
        )
        await weakSelf?.beginMatrixInference()
        defer { Task { @MainActor [weak weakSelf] in weakSelf?.endMatrixInference() } }

        var consecutiveFailures = 0
        // A matrix that never reports anything held is the symptom of a locked
        // keyboard, and it's silent otherwise — the loop just runs forever
        // showing layer 0. Say something once, after enough polls that it
        // can't be someone simply not typing.
        var pollsSeen = 0
        var sawAnythingHeld = false
        let quietPollThreshold = 2000  // ~50s at a 25ms floor
        while !Task.isCancelled {
            try? await Task.sleep(for: matrixPollInterval)
            guard !Task.isCancelled else { return }

            // Same courtesy as runPollLoop: stay quiet while Vial or VIA is
            // mid-conversation with the keyboard.
            let elapsedSinceForeign = await client.timeSinceForeignTraffic()
            if elapsedSinceForeign < VIAClient.coexistenceQuietPeriod { continue }

            do {
                let held = try await client.switchMatrixState(rows: rows, cols: cols)
                consecutiveFailures = 0
                pollsSeen += 1
                if !held.isEmpty { sawAnythingHeld = true }
                if !sawAnythingHeld, pollsSeen == quietPollThreshold {
                    Log.warn(
                        "[matrix-infer] \(keyboard.displayName): \(pollsSeen) polls without a "
                            + "single key registering. Vial is probably locked — unlock it, or "
                            + "turn layer inference off in Settings → Privacy"
                    )
                }
                await weakSelf?.handleEvent(inference.event(held: held), sink: onEvent)
            } catch {
                consecutiveFailures += 1
                // 20 misses in a row (~1s of interval plus timeouts) means the
                // read stopped working — a relock, a disconnect, a firmware
                // update. Give up rather than hammer a dead endpoint.
                if consecutiveFailures >= 20 {
                    Log.warn(
                        "[matrix-infer] \(keyboard.displayName): giving up after "
                            + "\(consecutiveFailures) consecutive failures (\(error))"
                    )
                    return
                }
            }
        }
    }

    /// Static so the polling loop has no implicit `self` retention; only
    /// touches the instance through the weak reference passed in.
    private static func runPollLoop(
        client: VIAClient,
        weakSelf: ActiveConnection?,
        initialState: UInt32,
        onEvent: @escaping @Sendable @MainActor (LayerLensNotifyEvent) -> Void
    ) async {
        var lastState: UInt32 = initialState
        var pollCount: UInt64 = 0
        var skipCount: UInt64 = 0
        var errorCount: UInt64 = 0
        var heartbeatAt: ContinuousClock.Instant = .now
        while !Task.isCancelled {
            try? await Task.sleep(for: VIAClient.layerStatePollInterval)
            guard !Task.isCancelled else { return }

            // Back off while another Raw HID consumer (Vial / VIA / QMK
            // Toolbox) is actively talking to the keyboard. We can tell by
            // watching for input reports we didn't ask for; see
            // `VIAClient.timeSinceForeignTraffic`. Skipping polls during
            // those windows keeps our 0xF1 replies from corrupting the
            // other tool's request/response.
            let elapsedSinceForeign = await client.timeSinceForeignTraffic()
            if elapsedSinceForeign < VIAClient.coexistenceQuietPeriod {
                skipCount &+= 1
                continue
            }

            pollCount &+= 1
            let event: LayerLensNotifyEvent?
            do {
                event = try await client.queryLayerState(
                    timeout: .milliseconds(150)
                )
            } catch {
                errorCount &+= 1
                // Transient: likely a Vial / VIA round-trip in flight on
                // another tool stealing our reply window. Keep polling;
                // a permanently-dead transport surfaces via cancellation.
                continue
            }
            guard let e = event else { continue }
            // Emit a heartbeat every ~5 s so we can tell from the log whether
            // polling is actually running, even when nothing's changing.
            let now = ContinuousClock.now
            if now - heartbeatAt >= .seconds(5) {
                Log.debug(String(format: "[poll heartbeat] polls=%llu skipped=%llu errors=%llu lastState=0x%08X currentState=0x%08X",
                                 pollCount, skipCount, errorCount, lastState, e.layerState))
                heartbeatAt = now
            }
            if e.layerState != lastState {
                lastState = e.layerState
                await weakSelf?.handleEvent(e, sink: onEvent)
            }
        }
    }

    private func handleEvent(
        _ event: LayerLensNotifyEvent,
        sink: @escaping @Sendable @MainActor (LayerLensNotifyEvent) -> Void
    ) {
        // Dedupe: a firmware that does both push and poll will land the
        // same state via two paths in quick succession. We let the first
        // event for a given state through (so the very first observation,
        // which sets `hasLiveLayerEvents` from false → true, always
        // counts) and drop subsequent no-op repeats so the overlay
        // doesn't double-flash.
        let isFirstEvent = !hasLiveLayerEvents
        let isStateChange = event.layerState != activeLayerMask
        guard isFirstEvent || isStateChange else { return }

        Log.info(String(format: "[layer] %@: state=0x%08X highest=%d",
                        keyboard.displayName,
                        event.layerState,
                        event.highestActiveLayer))
        hasLiveLayerEvents = true
        activeLayerMask = event.layerState
        let highest = event.highestActiveLayer
        if keymap.indices.contains(highest) {
            selectedLayer = highest
        }
        announceLayerChange(event)
        sink(event)
    }

    /// Post a VoiceOver announcement when the active layer changes so users
    /// running with the screen reader on get a verbal cue alongside the
    /// visual overlay flash. No-ops when VoiceOver isn't running (the
    /// notification is silently dropped).
    private func announceLayerChange(_ event: LayerLensNotifyEvent) {
        // Skip when only the base layer is active. That's the "released
        // back to base" event and announcing it on every transition would
        // be noisy ("Base layer. Base layer. Base layer.").
        guard event.layerState != 0 else { return }
        let label = "Layer \(event.highestActiveLayer)"
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: label,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    func close() {
        notifyTask?.cancel()
        notifyTask = nil
        device.close()
    }

    enum BootstrapError: Error, CustomStringConvertible {
        case unsupportedProtocolVersion(UInt16)
        var description: String {
            switch self {
            case .unsupportedProtocolVersion(let v):
                return "VIA protocol v\(v) is older than v\(VIAKeycodeMap.minSupportedProtocolVersion). Update your firmware to a recent QMK build."
            }
        }
    }
}
