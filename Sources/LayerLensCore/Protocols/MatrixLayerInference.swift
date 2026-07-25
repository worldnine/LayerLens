import Foundation

/// A physical switch position in the keyboard's matrix.
///
/// Deliberately separate from the app-side `KeyMatrix`: this module only ever
/// talks about raw matrix coordinates, with no notion of the layer or layout
/// a position is being viewed through.
public struct MatrixPosition: Hashable, Sendable, CustomStringConvertible {
    public let row: Int
    public let col: Int

    public init(row: Int, col: Int) {
        self.row = row
        self.col = col
    }

    public var description: String { "R\(row)c\(col)" }
}

/// Derives QMK's `layer_state` from a snapshot of which switches are held.
///
/// For firmware that reports the switch matrix (VIA's
/// `id_switch_matrix_state`) but not the layer state. RMK is the motivating
/// case: it answers the matrix read once Vial is unlocked, but has no
/// equivalent of the `layerlens_notify` module, so the host has to replay
/// the layer logic itself.
///
/// ## What can and can't be inferred
///
/// Only *hold*-type layer keys work from a snapshot, because their effect
/// lasts exactly as long as the key is down:
///
/// - `MO(n)` — momentary
/// - `LT(n, kc)` — layer-tap, while held
/// - `LM(n, mod)` — layer-mod, while held
///
/// Everything else changes state on the press and outlives it, so a snapshot
/// of currently-held keys says nothing about whether it's engaged: `TG` and
/// `TO` toggle, `DF` re-bases, `OSL` is one-shot, and `TT` is a tap-count
/// toggle. Those land in ``unsupportedLayerKeys`` so callers can tell the
/// user which parts of their keymap won't be mirrored.
///
/// ## Known limitation: only base-layer keys are recognised
///
/// Layer keys are read from the base layer only. A layer key that exists
/// solely on a non-base layer (hold `MO(1)`, then press `MO(5)` from layer 1)
/// won't be seen. Handling that means resolving each held key through the
/// currently-active layer stack and iterating to a fixed point, which is only
/// worth doing for a keymap that actually nests layer keys that way.
public struct MatrixLayerInference: Sendable {
    /// Base-layer positions that hold a layer down while pressed, mapped to
    /// the layer they activate.
    public let holdKeys: [MatrixPosition: Int]

    /// Positions holding a layer key whose state can't come from a snapshot,
    /// mapped to the raw keycode. Purely diagnostic.
    public let unsupportedLayerKeys: [MatrixPosition: UInt16]

    /// Build from a keymap's base layer. `protocolVersion` picks the keycode
    /// geometry; an unknown version yields empty tables rather than guesses,
    /// since misreading the ranges would invent layer keys that aren't there.
    public init(baseLayer: [[UInt16]], protocolVersion: UInt16) {
        guard let ranges = VIAKeycodeMap.map(forProtocolVersion: protocolVersion)?.ranges else {
            self.holdKeys = [:]
            self.unsupportedLayerKeys = [:]
            return
        }

        var hold: [MatrixPosition: Int] = [:]
        var unsupported: [MatrixPosition: UInt16] = [:]

        for (row, cells) in baseLayer.enumerated() {
            for (col, keycode) in cells.enumerated() {
                let position = MatrixPosition(row: row, col: col)
                if let layer = Self.heldLayer(for: keycode, ranges: ranges) {
                    hold[position] = layer
                } else if Self.isUninferableLayerKey(keycode, ranges: ranges) {
                    unsupported[position] = keycode
                }
            }
        }

        self.holdKeys = hold
        self.unsupportedLayerKeys = unsupported
    }

    /// The layer a keycode holds while pressed, or nil if it isn't a
    /// hold-type layer key. Bit layouts match `QMKKeycodeFormatter`.
    static func heldLayer(for keycode: UInt16, ranges: VIAKeycodeRanges) -> Int? {
        if ranges.momentary.contains(keycode) {
            return Int(keycode - ranges.momentary.lowerBound)
        }
        if ranges.layerTap.contains(keycode) {
            // LT(layer, kc): layer above the low byte.
            return Int((keycode - ranges.layerTap.lowerBound) >> 8)
        }
        if ranges.layerMod.contains(keycode) {
            // LM(layer, mod): mods in the low five bits.
            return Int((keycode - ranges.layerMod.lowerBound) >> 5)
        }
        return nil
    }

    /// Layer keys we can see in the keymap but can't track from held state.
    static func isUninferableLayerKey(_ keycode: UInt16, ranges: VIAKeycodeRanges) -> Bool {
        ranges.toLayer.contains(keycode)
            || ranges.toggleLayer.contains(keycode)
            || ranges.defaultLayer.contains(keycode)
            || ranges.oneShotLayer.contains(keycode)
            || ranges.layerTapToggle.contains(keycode)
    }

    /// QMK-style `layer_state` bitmask for the given held positions.
    ///
    /// Bit 0 is always set: layer 0 is the default layer and QMK keeps the
    /// default in `layer_state`, so `get_highest_layer` on a bare base layer
    /// returns 0 rather than being undefined. Held layers are OR-ed in, which
    /// matches how QMK stacks simultaneous `MO`/`LT` holds.
    public func layerState(held: Set<MatrixPosition>) -> UInt32 {
        var state: UInt32 = 1
        for position in held {
            guard let layer = holdKeys[position], layer < 32 else { continue }
            state |= (1 << UInt32(layer))
        }
        return state
    }

    /// Convenience: a decoded event ready for the same path the firmware
    /// module's poll response takes. `protocolVersion` is reported as 0 to
    /// mark "inferred, not from the notify module" — the module never emits 0.
    public func event(held: Set<MatrixPosition>) -> LayerLensNotifyEvent {
        LayerLensNotifyEvent(protocolVersion: 0, layerState: layerState(held: held))
    }
}
