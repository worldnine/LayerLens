import Testing
import Foundation
@testable import LayerLensCore

@Suite("VIAClient")
struct VIAClientTests {

    @Test("protocolVersion encodes get_protocol_version and decodes response")
    func protocolVersion() async throws {
        let mock = MockHIDTransport()
        mock.responder = { req in
            #expect(req[0] == 0x01)
            var r = Data(count: 32)
            r[0] = 0x01
            r[1] = 0x00
            r[2] = 0x0C  // version 12
            return r
        }
        let client = VIAClient(transport: mock)
        let v = try await client.protocolVersion()
        #expect(v == 12)
        #expect(mock.sent.count == 1)
        #expect(mock.sent[0].count == 32)
    }

    @Test("layerCount decodes single-byte response")
    func layerCount() async throws {
        let mock = MockHIDTransport()
        mock.responder = { req in
            #expect(req[0] == 0x11)
            var r = Data(count: 32)
            r[0] = 0x11
            r[1] = 0x04
            return r
        }
        let client = VIAClient(transport: mock)
        let count = try await client.layerCount()
        #expect(count == 4)
    }

    @Test("keymapBuffer encodes offset/length and decodes payload")
    func keymapBuffer() async throws {
        let mock = MockHIDTransport()
        mock.responder = { req in
            #expect(req[0] == 0x12)
            #expect(req[1] == 0x01) // offset_hi
            #expect(req[2] == 0x02) // offset_lo  -> offset 0x0102 = 258
            #expect(req[3] == 0x04) // length

            var r = Data(count: 32)
            r[0] = 0x12
            r[1] = 0x01
            r[2] = 0x02
            r[3] = 0x04
            r[4] = 0xDE; r[5] = 0xAD; r[6] = 0xBE; r[7] = 0xEF
            return r
        }
        let client = VIAClient(transport: mock)
        let bytes = try await client.keymapBuffer(offset: 0x0102, length: 4)
        #expect(bytes == [0xDE, 0xAD, 0xBE, 0xEF])
    }

    @Test("keymapBuffer rejects oversized chunk request")
    func keymapBufferTooLarge() async throws {
        let mock = MockHIDTransport()
        let client = VIAClient(transport: mock)
        await #expect(throws: VIAError.self) {
            try await client.keymapBuffer(offset: 0, length: 29)
        }
    }

    @Test("readKeymap chunks across multiple GET_BUFFER requests")
    func readKeymapChunking() async throws {
        let layers = 2
        let rows = 4
        let cols = 4
        let totalBytes = layers * rows * cols * 2  // 64 bytes -> needs ceil(64/28) = 3 chunks

        // Pre-compute the keycodes we'll return: kc[layer][row][col] = layer*100 + row*10 + col
        var raw = [UInt8](); raw.reserveCapacity(totalBytes)
        for l in 0..<layers {
            for r in 0..<rows {
                for c in 0..<cols {
                    let kc = UInt16(l * 100 + r * 10 + c)
                    raw.append(UInt8(kc >> 8))
                    raw.append(UInt8(kc & 0xFF))
                }
            }
        }

        let mock = MockHIDTransport()
        let frozenRaw = raw
        mock.responder = { req in
            #expect(req[0] == 0x12)
            let offset = (Int(req[1]) << 8) | Int(req[2])
            let length = Int(req[3])
            var r = Data(count: 32)
            r[0] = 0x12; r[1] = req[1]; r[2] = req[2]; r[3] = req[3]
            for i in 0..<length {
                r[4 + i] = frozenRaw[offset + i]
            }
            return r
        }

        let client = VIAClient(transport: mock)
        let keymap = try await client.readKeymap(layers: layers, rows: rows, cols: cols)

        for l in 0..<layers {
            for r in 0..<rows {
                for c in 0..<cols {
                    #expect(keymap[l][r][c] == UInt16(l * 100 + r * 10 + c))
                }
            }
        }

        // Verify we issued enough chunked requests.
        let bufferRequests = mock.sent.filter { $0[0] == 0x12 }
        #expect(bufferRequests.count == 3)
    }

    @Test("setKeycode encodes layer/row/col/keycode and decodes echoed keycode")
    func setKeycode() async throws {
        let mock = MockHIDTransport()
        mock.responder = { req in
            #expect(req[0] == 0x05)
            #expect(req[1] == 0x02)        // layer 2
            #expect(req[2] == 0x03)        // row 3
            #expect(req[3] == 0x05)        // col 5
            #expect(req[4] == 0x40)        // kc_hi
            #expect(req[5] == 0x12)        // kc_lo  → 0x4012
            var r = Data(count: 32)
            r[0] = 0x05
            r[1] = 0x02
            r[2] = 0x03
            r[3] = 0x05
            r[4] = 0x40
            r[5] = 0x12
            return r
        }
        let client = VIAClient(transport: mock)
        let echoed = try await client.setKeycode(layer: 2, row: 3, col: 5, keycode: 0x4012)
        #expect(echoed == 0x4012)
    }

    @Test("setKeycode rejects out-of-range coordinates")
    func setKeycodeOutOfRange() async throws {
        let mock = MockHIDTransport()
        let client = VIAClient(transport: mock)
        await #expect(throws: VIAError.self) {
            try await client.setKeycode(layer: 256, row: 0, col: 0, keycode: 0)
        }
        // Should not have hit the transport at all when validation fails.
        #expect(mock.sent.isEmpty)
    }

    @Test("stray non-matching reports are skipped")
    func straysIgnored() async throws {
        let mock = MockHIDTransport()
        mock.responder = { req in
            // Inject one stray report with a different opcode before the real reply.
            var stray = Data(count: 32)
            stray[0] = 0xAA
            stray[1] = 0xBB
            let strayCopy = stray
            Task { @Sendable [weak mock] in
                await Task.yield()
                mock?.injectReport(strayCopy)
            }
            // Real reply
            var r = Data(count: 32)
            r[0] = req[0]
            r[1] = 0x00
            r[2] = 0x0A  // version 10
            return r
        }
        let client = VIAClient(transport: mock)
        let v = try await client.protocolVersion()
        #expect(v == 10)
    }
}

extension VIAClientTests {

    @Test("queryLayerState times out against firmware that ignores 0xF1", .timeLimit(.minutes(1)))
    func layerStateProbeTimesOutOnSilentFirmware() async throws {
        // RMK and any other firmware without the layerlens_notify module
        // simply drops the 0xF1 opcode. Nothing comes back, ever.
        let mock = MockHIDTransport()
        mock.responder = { _ in nil }
        let client = VIAClient(transport: mock)

        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) {
            _ = try await client.queryLayerState(timeout: .milliseconds(100))
        }
        let elapsed = ContinuousClock.now - start

        // The point isn't the exact duration, it's that it returns at all:
        // `send` runs its work in an unstructured Task, so unless the
        // cancellation is forwarded explicitly the timeout can't stop it and
        // the caller hangs forever.
        #expect(elapsed < .seconds(5))
    }

    @Test("A timed-out send doesn't wedge the next one", .timeLimit(.minutes(1)))
    func clientStaysUsableAfterTimeout() async throws {
        let mock = MockHIDTransport()
        // Silent for the notify probe, answers everything else.
        mock.responder = { req in
            guard req[0] != 0xF1 else { return nil }
            var r = Data(count: 32)
            r[0] = req[0]
            r[1] = 0x00
            r[2] = 0x0C
            return r
        }
        let client = VIAClient(transport: mock)

        _ = try? await client.queryLayerState(timeout: .milliseconds(100))
        // The send chain has to have recovered, or every later command
        // inherits the hang.
        let version = try await client.protocolVersion()
        #expect(version == 12)
    }
}

/// The unlock combination varies per keyboard — it's whatever the firmware was
/// built with — so the parser can't assume the two keys the one keyboard we
/// had to hand happened to use.
@Suite("Vial unlock status")
struct VialUnlockStatusTests {

    /// Builds a get_unlock_status reply: two status bytes, then (row, col)
    /// pairs, then 0xFF padding.
    static func reply(unlocked: Bool, inProgress: Bool, combo: [(UInt8, UInt8)]) -> Data {
        var r = Data(repeating: 0xFF, count: 32)
        r[0] = unlocked ? 1 : 0
        r[1] = inProgress ? 1 : 0
        for (i, pair) in combo.enumerated() {
            r[2 + i * 2] = pair.0
            r[2 + i * 2 + 1] = pair.1
        }
        return r
    }

    static func client(_ reply: Data) -> VIAClient {
        let mock = MockHIDTransport()
        mock.responder = { _ in reply }
        return VIAClient(transport: mock)
    }

    @Test("Two-key combination, as measured on a Cornix (A + S at R1c1 / R1c2)")
    func twoKeys() async throws {
        let status = try await Self.client(
            Self.reply(unlocked: true, inProgress: false, combo: [(1, 1), (1, 2)])
        ).vialUnlockStatus()

        #expect(status.unlocked)
        #expect(!status.inProgress)
        #expect(status.unlockCombo == [MatrixPosition(row: 1, col: 1), MatrixPosition(row: 1, col: 2)])
    }

    @Test("A single-key combination")
    func oneKey() async throws {
        let status = try await Self.client(
            Self.reply(unlocked: false, inProgress: false, combo: [(3, 6)])
        ).vialUnlockStatus()

        #expect(!status.unlocked)
        #expect(status.unlockCombo == [MatrixPosition(row: 3, col: 6)])
    }

    @Test("Four keys, including row 0 / column 0 which must not read as padding")
    func fourKeysIncludingZero() async throws {
        let status = try await Self.client(
            Self.reply(unlocked: false, inProgress: true, combo: [(0, 0), (0, 5), (4, 0), (7, 6)])
        ).vialUnlockStatus()

        #expect(status.inProgress)
        #expect(
            status.unlockCombo == [
                MatrixPosition(row: 0, col: 0),
                MatrixPosition(row: 0, col: 5),
                MatrixPosition(row: 4, col: 0),
                MatrixPosition(row: 7, col: 6),
            ]
        )
    }

    @Test("Firmware that reports no combination yields an empty list, not garbage")
    func noCombo() async throws {
        let status = try await Self.client(
            Self.reply(unlocked: false, inProgress: false, combo: [])
        ).vialUnlockStatus()

        #expect(status.unlockCombo.isEmpty)
    }

    @Test("A reply carrying only the status bytes is still readable")
    func statusBytesOnly() async throws {
        var short = Data(count: 2)
        short[0] = 1
        short[1] = 0
        let status = try await Self.client(short).vialUnlockStatus()

        #expect(status.unlocked)
        #expect(status.unlockCombo.isEmpty)
    }

    @Test("Parsing stops at the terminator rather than running to the end of the report")
    func stopsAtTerminator() async throws {
        // Bytes after the 0xFF terminator are not part of the combination;
        // reading past it would invent keys out of whatever the firmware left
        // in the buffer.
        var r = Self.reply(unlocked: false, inProgress: false, combo: [(2, 3)])
        r[6] = 0x09
        r[7] = 0x09
        let status = try await Self.client(r).vialUnlockStatus()

        #expect(status.unlockCombo == [MatrixPosition(row: 2, col: 3)])
    }
}
