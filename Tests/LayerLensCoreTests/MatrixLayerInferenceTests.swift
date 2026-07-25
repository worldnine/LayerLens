import Testing
import Foundation
@testable import LayerLensCore

@Suite("MatrixLayerInference")
struct MatrixLayerInferenceTests {

    /// Base layer read off a real Cornix (Vial, E118:0001, protocol v9) with
    /// `layerlens-probe`. The layer keys sit on the thumb rows: MO(3) and
    /// LT(1, Haen) on the left half, MO(4) and LT(2, Hana) on the right.
    /// Column 6 carries the encoders, which is why it's mostly 0x0000.
    static let cornixBaseLayer: [[UInt16]] = [
        [0x002B, 0x0014, 0x001A, 0x0008, 0x0015, 0x0017, 0x0000],
        [0x00E0, 0x0004, 0x0016, 0x0007, 0x0009, 0x000A, 0x0000],
        [0x00E1, 0x001D, 0x001B, 0x0006, 0x0019, 0x0005, 0x00A8],
        [0x0029, 0x5223, 0x00E2, 0x00E3, 0x4191, 0x2D2C, 0x0000],
        [0x002A, 0x0013, 0x0012, 0x000C, 0x0018, 0x001C, 0x0000],
        [0x0028, 0x0033, 0x000F, 0x000E, 0x000D, 0x000B, 0x002C],
        [0x0038, 0x0052, 0x0037, 0x0036, 0x0010, 0x0011, 0x0000],
        [0x004F, 0x0051, 0x0050, 0x5224, 0x4290, 0x2F2C, 0x0000],
    ]

    /// Vial reports protocol 9, which maps onto VIA v12 keycode geometry.
    static let vialProtocol: UInt16 = 9

    @Test("Finds the hold-type layer keys in a real Vial keymap")
    func findsHoldKeys() {
        let inference = MatrixLayerInference(
            baseLayer: Self.cornixBaseLayer,
            protocolVersion: Self.vialProtocol
        )

        #expect(inference.holdKeys[MatrixPosition(row: 3, col: 1)] == 3)  // MO(3)
        #expect(inference.holdKeys[MatrixPosition(row: 3, col: 4)] == 1)  // LT(1, Haen)
        #expect(inference.holdKeys[MatrixPosition(row: 7, col: 3)] == 4)  // MO(4)
        #expect(inference.holdKeys[MatrixPosition(row: 7, col: 4)] == 2)  // LT(2, Hana)
        #expect(inference.holdKeys.count == 4)
        // 0x2D2C / 0x2F2C are mod-taps, not layer keys, and must not appear.
        #expect(inference.holdKeys[MatrixPosition(row: 3, col: 5)] == nil)
        #expect(inference.unsupportedLayerKeys.isEmpty)
    }

    @Test("Bare base layer reports layer 0 only")
    func baseLayerOnly() {
        let inference = MatrixLayerInference(
            baseLayer: Self.cornixBaseLayer,
            protocolVersion: Self.vialProtocol
        )
        let event = inference.event(held: [])
        #expect(event.layerState == 0b1)
        #expect(event.highestActiveLayer == 0)
    }

    @Test("Holding a momentary key activates its layer")
    func momentaryHold() {
        let inference = MatrixLayerInference(
            baseLayer: Self.cornixBaseLayer,
            protocolVersion: Self.vialProtocol
        )
        let event = inference.event(held: [MatrixPosition(row: 3, col: 1)])
        #expect(event.layerState == 0b1001)  // layers 0 and 3
        #expect(event.highestActiveLayer == 3)
    }

    @Test("Holding a layer-tap key activates its layer")
    func layerTapHold() {
        let inference = MatrixLayerInference(
            baseLayer: Self.cornixBaseLayer,
            protocolVersion: Self.vialProtocol
        )
        let event = inference.event(held: [MatrixPosition(row: 7, col: 4)])
        #expect(event.layerState == 0b101)  // layers 0 and 2
        #expect(event.highestActiveLayer == 2)
    }

    @Test("Simultaneous holds stack, and the highest wins")
    func stackedHolds() {
        let inference = MatrixLayerInference(
            baseLayer: Self.cornixBaseLayer,
            protocolVersion: Self.vialProtocol
        )
        let event = inference.event(held: [
            MatrixPosition(row: 3, col: 4),  // layer 1
            MatrixPosition(row: 7, col: 3),  // layer 4
        ])
        #expect(event.layerState == 0b10011)  // layers 0, 1 and 4
        #expect(event.highestActiveLayer == 4)
    }

    @Test("Ordinary keys being held changes nothing")
    func ordinaryKeysIgnored() {
        let inference = MatrixLayerInference(
            baseLayer: Self.cornixBaseLayer,
            protocolVersion: Self.vialProtocol
        )
        // KC_A, KC_TAB, an encoder position.
        let event = inference.event(held: [
            MatrixPosition(row: 1, col: 1),
            MatrixPosition(row: 0, col: 0),
            MatrixPosition(row: 2, col: 6),
        ])
        #expect(event.layerState == 0b1)
        #expect(event.highestActiveLayer == 0)
    }

    @Test("Toggle-style layer keys are reported as uninferable, not treated as holds")
    func togglesAreUninferable() {
        // v12 geometry: TG(2) = 0x5260 + 2, DF(1) = 0x5240 + 1,
        // TO(3) = 0x5200 + 3, TT(1) = 0x52C0 + 1, OSL(2) = 0x5280 + 2.
        let layer: [[UInt16]] = [[0x5262, 0x5241, 0x5203, 0x52C1, 0x5282, 0x5223]]
        let inference = MatrixLayerInference(baseLayer: layer, protocolVersion: Self.vialProtocol)

        #expect(inference.holdKeys == [MatrixPosition(row: 0, col: 5): 3])  // only MO(3)
        #expect(inference.unsupportedLayerKeys.count == 5)
        // Holding a toggle must not fabricate a layer.
        #expect(inference.event(held: [MatrixPosition(row: 0, col: 0)]).layerState == 0b1)
    }

    @Test("An unsupported protocol version infers nothing rather than guessing")
    func unknownProtocolVersion() {
        let inference = MatrixLayerInference(baseLayer: Self.cornixBaseLayer, protocolVersion: 3)
        #expect(inference.holdKeys.isEmpty)
        #expect(inference.unsupportedLayerKeys.isEmpty)
        #expect(inference.event(held: [MatrixPosition(row: 3, col: 1)]).layerState == 0b1)
    }

    @Test("Layers at and beyond the bitmask width don't corrupt the state")
    func layerBeyondBitmask() {
        // MO(31) is representable; a hypothetical layer 32 would shift out.
        let inference = MatrixLayerInference(
            baseLayer: [[0x5220 + 31]],
            protocolVersion: Self.vialProtocol
        )
        let event = inference.event(held: [MatrixPosition(row: 0, col: 0)])
        #expect(event.layerState == (1 | (1 << 31)))
        #expect(event.highestActiveLayer == 31)
    }
}
