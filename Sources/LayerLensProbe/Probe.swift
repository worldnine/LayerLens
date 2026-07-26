import Foundation
import LayerLensCore

@main
struct Probe {
    static func main() async {
        let keyboards = HIDEnumerator.discoverKeyboards()

        if keyboards.isEmpty {
            print("No Raw-HID keyboards found (usage page 0x\(hex16(RawHIDConstants.viaUsagePage)), usage 0x\(hex8(RawHIDConstants.viaUsage))).")
            print("Make sure VIA/Vial Raw HID is enabled in firmware and the device is connected.")
            return
        }

        print("Found \(keyboards.count) keyboard(s):\n")
        for kb in keyboards {
            print("  \(kb.displayName)")
            print("    vendor:       \(kb.info.manufacturer ?? "-")")
            print("    product:      \(kb.info.product ?? "-")")
            print("    serial:       \(kb.info.serialNumber ?? "-")")
            print("    usagePage/usage: 0x\(hex16(kb.info.usagePage))/0x\(hex8(kb.info.usage))")
            print("")
        }

        guard let first = keyboards.first,
              let raw = HIDEnumerator.resolveDevice(for: first) else {
            print("Could not resolve IOHIDDevice for the first keyboard.")
            return
        }

        let device = HIDDevice(device: raw)
        do { try device.open() } catch {
            print("Open failed: \(error)"); return
        }
        defer { device.close() }

        let client = VIAClient(transport: device)

        // `layerlens-probe unlock` runs just the unlock handshake and exits,
        // so it can be used interactively without the full dump scrolling past.
        if CommandLine.arguments.dropFirst().first == "unlock" {
            await runUnlock(client: client)
            return
        }
        if CommandLine.arguments.dropFirst().first == "lock" {
            do {
                try await client.vialLock()
                print("Locked.")
            } catch {
                print("lock failed: \(error)")
            }
            return
        }

        do {
            let version = try await client.protocolVersion()
            print("VIA protocol version: \(version)")

            let layers = try await client.layerCount()
            print("Layer count: \(layers)")

            // Which optional id_get_keyboard_value sub-commands does this
            // firmware answer? switchMatrixState is the interesting one: if
            // it works, the host can see which physical keys are held and
            // infer the active layer without any firmware support for layer
            // reporting. A timeout just means "not implemented".
            print("\nProbing optional id_get_keyboard_value sub-commands…")
            for value in [VIAKeyboardValue.uptime, .layoutOptions, .switchMatrixState, .firmwareVersion] {
                do {
                    let reply = try await client.keyboardValue(value)
                    let hex = reply.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
                    print("  \(value) → \(hex)")
                } catch {
                    print("  \(value) → no reply (\(error))")
                }
            }

            // RMK only answers the matrix read while Vial is unlocked, and a
            // locked board returns zeros rather than an error — so check the
            // lock state before concluding anything from an all-zero read.
            // vial-qmk packs the unlock combo's matrix positions into
            // get_unlock_status from offset 2 as (row, col) pairs. Dump the
            // raw reply so we can see whether this firmware does the same.
            if let raw = try? await client.vialRaw(.getUnlockStatus) {
                let hex = raw.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
                print("\nget_unlock_status raw: \(hex)")
            }

            if let lock = try? await client.vialUnlockStatus() {
                print("Vial lock: unlocked=\(lock.unlocked) unlocking_in_progress=\(lock.inProgress)")
                if !lock.unlocked {
                    print("  → locked, so switchMatrixState will read as all-zero regardless of keys held.")
                }
            } else {
                print("\nVial lock: no reply to get_unlock_status")
            }

            // Resolve the physical layout from VIA's keyboards repo by VID:PID.
            print("\nResolving layout from the-via/keyboards…")
            let resolver = try LayoutResolver.builtIn()
            let definition: KeyboardDefinition
            do {
                definition = try await resolver.resolve(
                    vendorID: first.info.vendorID,
                    productID: first.info.productID
                )
                print("✓ Resolved: \(definition.rows) rows × \(definition.cols) cols, \(definition.layouts.first?.keys.count ?? 0) physical keys")
            } catch let LayoutResolver.ResolveError.notInManifest(vid, pid) {
                print("⚠ \(String(format: "%04X:%04X", vid, pid)) is not in the VIA keyboards repo. Falling back to matrix-only output.")
                let rows = Int(layers) > 0 ? 4 : 4 // unknown; bail with sane default
                let keymap = try await client.readKeymap(layers: Int(layers), rows: rows, cols: 4)
                printMatrix(keymap)
                return
            }

            print("\nReading full keymap (\(layers) layers × \(definition.rows) × \(definition.cols))…")
            let keymap = try await client.readKeymap(
                layers: Int(layers),
                rows: definition.rows,
                cols: definition.cols
            )

            for (l, layer) in keymap.enumerated() {
                print("\n── Layer \(l) ── (matrix view)")
                for (r, row) in layer.enumerated() {
                    let cells = row.map { String(format: "0x%04X", $0) }.joined(separator: "  ")
                    print("  R\(r): \(cells)")
                }
            }

            await compareLatency(client: client)

            await sampleMatrix(
                client: client,
                rows: definition.rows,
                cols: definition.cols,
                baseLayer: keymap.first ?? [],
                protocolVersion: version
            )
        } catch {
            print("VIA error: \(error)")
        }
    }

    /// Drive Vial's unlock handshake from here, to find out whether a host can
    /// do it without the Vial app in the loop.
    ///
    /// Run with `unlock` as the first argument. The firmware wants its unlock
    /// combination physically held, so this can only ask and wait.
    static func runUnlock(client: VIAClient) async {
        print("\n=== Vial unlock ===")
        if let before = try? await client.vialUnlockStatus(), before.unlocked {
            print("Already unlocked. Nothing to do.")
            return
        }

        do {
            try await client.vialUnlockStart()
        } catch {
            print("unlock_start failed: \(error)")
            return
        }
        print("Handshake started. HOLD your keyboard's unlock key combination now…")

        let deadline = ContinuousClock.now + .seconds(30)
        var lastRemaining: UInt8?
        while ContinuousClock.now < deadline {
            guard let poll = try? await client.vialUnlockPoll() else {
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            if poll.keysRemaining != lastRemaining {
                lastRemaining = poll.keysRemaining
                print("  keys still to hold: \(poll.keysRemaining)")
            }
            if poll.unlocked {
                print("✓ Unlocked.")
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        print("✗ Timed out after 30s. Still locked.")
    }

    /// Poll `switchMatrixState` and report which physical keys are held, so a
    /// human can check three things at once: whether the read works at all,
    /// whether a split keyboard's far half is included (the central half may
    /// only report its own matrix), and what the round-trip latency looks
    /// like if this were driving a live overlay.
    ///
    /// Requires Vial to be unlocked; RMK answers with zeros otherwise.
    static func sampleMatrix(
        client: VIAClient,
        rows: Int,
        cols: Int,
        baseLayer: [[UInt16]],
        protocolVersion: UInt16
    ) async {
        let seconds = 20
        let interval = Duration.milliseconds(25)
        print("\n=== Switch-matrix sampling (\(seconds)s) ===")
        print("Press keys now. Try every layer key on BOTH halves, one at a time.")

        var latencies: [Double] = []
        // Split by whether anything was held, to test whether servicing a
        // real keypress (and syncing the far half of the split) costs more
        // than an idle read.
        var idleLatencies: [Double] = []
        var heldLatencies: [Double] = []
        var failures = 0
        var pressed: [String: UInt16] = [:]  // "R3c4" -> keycode on the base layer
        var previous: [UInt8] = []
        let deadline = ContinuousClock.now + .seconds(seconds)

        while ContinuousClock.now < deadline {
            let start = ContinuousClock.now
            guard let reply = try? await client.keyboardValue(.switchMatrixState) else {
                failures += 1
                try? await Task.sleep(for: interval)
                continue
            }
            let elapsed = Self.milliseconds(since: start)
            latencies.append(elapsed)
            if reply.dropFirst(2).prefix(8).allSatisfy({ $0 == 0 }) {
                idleLatencies.append(elapsed)
            } else {
                heldLatencies.append(elapsed)
            }

            // VIA lays the matrix out row-major, ceil(cols/8) bytes per row,
            // starting after the two echoed opcode bytes. Bit 0 is column 0.
            let bytesPerRow = (cols + 7) / 8
            let data = Array(reply.dropFirst(2).prefix(rows * bytesPerRow))
            if data != previous, !data.isEmpty {
                previous = data
                for r in 0 ..< rows {
                    for c in 0 ..< cols {
                        let byteIndex = r * bytesPerRow + c / 8
                        guard byteIndex < data.count else { continue }
                        guard data[byteIndex] & (1 << UInt8(c % 8)) != 0 else { continue }
                        let label = "R\(r)c\(c)"
                        if pressed[label] == nil {
                            let kc =
                                (r < baseLayer.count && c < baseLayer[r].count)
                                ? baseLayer[r][c] : 0
                            pressed[label] = kc
                            let name =
                                QMKKeycodeFormatter.label(for: kc, protocolVersion: protocolVersion)?
                                .tap ?? String(format: "0x%04X", kc)
                            let half = r < rows / 2 ? "left" : "right"
                            print("  \(label)  \(name)   [\(half) half]")
                        }
                    }
                }
            }
            try? await Task.sleep(for: interval)
        }

        print("\n--- Summary ---")
        if pressed.isEmpty {
            print("  No key presses detected. Either nothing was pressed, or the")
            print("  firmware doesn't populate the matrix even while unlocked.")
        } else {
            let leftKeys = pressed.keys.filter { Int($0.dropFirst().prefix(1)) ?? 0 < rows / 2 }
            let rightKeys = pressed.keys.filter { Int($0.dropFirst().prefix(1)) ?? 0 >= rows / 2 }
            print("  Keys seen: \(pressed.count)")
            print("  Left half (R0-R\(rows / 2 - 1)):  \(leftKeys.sorted().joined(separator: ", "))")
            print("  Right half (R\(rows / 2)-R\(rows - 1)): \(rightKeys.sorted().joined(separator: ", "))")
            if rightKeys.isEmpty {
                print("  ⚠ Nothing from the right half — the split's far side may not be reported.")
            }
        }
        let attempts = latencies.count + failures
        print("  Polls: \(attempts) attempted, \(failures) timed out")
        if !latencies.isEmpty { printLatency("overall  ", latencies) }
        if !idleLatencies.isEmpty { printLatency("idle     ", idleLatencies) }
        if !heldLatencies.isEmpty { printLatency("key held ", heldLatencies) }
        if heldLatencies.isEmpty && !idleLatencies.isEmpty {
            print("  (no samples with a key held — press and HOLD during the window)")
        }
    }

    /// Elapsed milliseconds. `Duration.components` splits into whole seconds
    /// plus attoseconds, and the seconds half has to be included or anything
    /// over a second reads as a fraction of one.
    static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000
            + Double(d.components.attoseconds) / 1_000_000_000_000_000
    }

    static func printLatency(_ label: String, _ ms: [Double]) {
        let sorted = ms.sorted()
        let avg = ms.reduce(0, +) / Double(ms.count)
        let median = sorted[sorted.count / 2]
        print(
            String(
                format: "  %@: min %.1f  median %.1f  avg %.1f  max %.1f ms  (%d samples)",
                label, sorted.first!, median, avg, sorted.last!, ms.count
            )
        )
    }

    /// Compare the matrix read against a command known to be cheap. If both
    /// are slow it's the transport; if only the matrix read is slow, it's
    /// what the firmware does to service it — plausibly gathering the far
    /// half of a wireless split.
    static func compareLatency(client: VIAClient) async {
        print("\n=== Command latency comparison (30 samples each) ===")
        for (label, value) in [
            ("uptime          ", VIAKeyboardValue.uptime),
            ("switchMatrixState", .switchMatrixState),
        ] {
            var ms: [Double] = []
            for _ in 0 ..< 30 {
                let start = ContinuousClock.now
                if (try? await client.keyboardValue(value)) != nil {
                    ms.append(milliseconds(since: start))
                }
            }
            if ms.isEmpty {
                print("  \(label): no replies")
            } else {
                printLatency(label, ms)
            }
        }
    }

    static func printMatrix(_ keymap: [[[UInt16]]]) {
        for (l, layer) in keymap.enumerated() {
            print("\n── Layer \(l) ──")
            for (r, row) in layer.enumerated() {
                let cells = row.map { String(format: "0x%04X", $0) }.joined(separator: "  ")
                print("  R\(r): \(cells)")
            }
        }
    }

    static func hex8(_ v: UInt16) -> String { String(format: "%02X", v) }
    static func hex16(_ v: UInt16) -> String { String(format: "%04X", v) }
}
