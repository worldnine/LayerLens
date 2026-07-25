import Testing
import Foundation
@testable import LayerLensCore

/// Fetching a Vial definition off the device walks it 32 bytes at a time, so a
/// few kilobytes costs hundreds of round-trips — minutes on a wireless split.
/// These cover the cache that avoids repeating that on every connect, and in
/// particular that it can't serve a stale layout after a reflash.
@Suite("Vial layout cache")
struct VialLayoutCacheTests {

    static let vendorID: UInt16 = 0xE118
    static let productID: UInt16 = 0x0001
    static let uid: UInt64 = 0x0123_4567_89AB_CDEF

    /// Filenames as `cacheURL` builds them: the colon in the cache key is
    /// replaced, and the UID sidecar hangs off the payload's name.
    static let payloadFilename = "E118_0001.json"
    static let sidecarFilename = "E118_0001.json.uid"

    /// Minimal but real Vial-shaped definition: KLE rows with matrix labels.
    static let definitionJSON = """
        {"name":"Test","vendorId":"0xE118","productId":"0x0001",
         "matrix":{"rows":1,"cols":2},
         "layouts":{"keymap":[["0,0","0,1"]]}}
        """

    static func makeCacheDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "layerlens-vial-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Answers `get_keyboard_id` with `uid`, and reports a zero-length
    /// definition for `get_size`.
    ///
    /// Every request gets *some* reply on purpose: `VIAClient.send` has no
    /// general timeout, so a responder that stays silent hangs the test rather
    /// than failing it. A zero-length definition makes the device fetch throw
    /// promptly, which is exactly the observable "it went to the device".
    static func makeTransport(uid: UInt64 = Self.uid) -> MockHIDTransport {
        let mock = MockHIDTransport()
        mock.responder = { req in
            var r = Data(count: 32)
            guard req[0] == 0xFE else { return r }
            if req[1] == VialSubCommand.getKeyboardId.rawValue {
                // [vial_protocol: u32 LE, keyboard_uid: u64 LE]
                r[0] = 0x06
                for i in 0 ..< 8 {
                    r[4 + i] = UInt8((uid >> (8 * UInt64(i))) & 0xFF)
                }
            }
            // getSize falls through as all zeros => size 0 => emptyDefinition.
            return r
        }
        return mock
    }

    static func makeResolver(cacheDirectory: URL) -> LayoutResolver {
        LayoutResolver(
            manifest: [:],
            cacheDirectory: cacheDirectory,
            urlSession: .shared,
            rawBaseURL: URL(string: "https://example.test/")!
        )
    }

    static func seedCache(_ dir: URL, uid: UInt64?) throws {
        try Data(definitionJSON.utf8).write(to: dir.appending(path: payloadFilename))
        if let uid {
            try String(uid).write(
                to: dir.appending(path: sidecarFilename),
                atomically: true,
                encoding: .utf8
            )
        }
    }

    /// Did anything ask for the definition body rather than just the UID?
    static func fetchedDefinition(_ mock: MockHIDTransport) -> Bool {
        mock.sent.contains { $0.count > 1 && $0[0] == 0xFE && $0[1] != VialSubCommand.getKeyboardId.rawValue }
    }

    @Test("Decodes the keyboard UID from get_keyboard_id")
    func decodesUID() async throws {
        let client = VIAClient(transport: Self.makeTransport())
        #expect(try await client.vialKeyboardUID() == Self.uid)
    }

    @Test("A cached definition with a matching UID is reused without refetching")
    func reusesCacheOnUIDMatch() async throws {
        let cache = try Self.makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        try Self.seedCache(cache, uid: Self.uid)

        let mock = Self.makeTransport()
        let definition = try await Self.makeResolver(cacheDirectory: cache).resolve(
            vendorID: Self.vendorID,
            productID: Self.productID,
            viaProtocolVersion: 9,
            client: VIAClient(transport: mock)
        )

        #expect(definition.rows == 1)
        #expect(definition.cols == 2)
        // Exactly one round-trip: the UID check.
        #expect(mock.sent.count == 1)
        #expect(!Self.fetchedDefinition(mock))
    }

    @Test("A cached definition whose UID no longer matches is refetched")
    func refetchesOnUIDMismatch() async throws {
        let cache = try Self.makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        // Recorded against a different firmware build.
        try Self.seedCache(cache, uid: 0xDEAD_BEEF)

        let mock = Self.makeTransport()
        await #expect(throws: (any Error).self) {
            _ = try await Self.makeResolver(cacheDirectory: cache).resolve(
                vendorID: Self.vendorID,
                productID: Self.productID,
                viaProtocolVersion: 9,
                client: VIAClient(transport: mock)
            )
        }
        // The stale payload must not be served; it has to go to the device.
        #expect(Self.fetchedDefinition(mock))
    }

    @Test("A cached definition with no recorded UID is refetched")
    func refetchesWithoutSidecar() async throws {
        let cache = try Self.makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        // Payload present, sidecar absent — the state left behind by a version
        // that cached the layout without recording its firmware UID.
        try Self.seedCache(cache, uid: nil)

        let mock = Self.makeTransport()
        await #expect(throws: (any Error).self) {
            _ = try await Self.makeResolver(cacheDirectory: cache).resolve(
                vendorID: Self.vendorID,
                productID: Self.productID,
                viaProtocolVersion: 9,
                client: VIAClient(transport: mock)
            )
        }
        #expect(Self.fetchedDefinition(mock))
    }

    @Test("The UID sidecar lands next to the payload, with a sanitised name")
    func sidecarNaming() async throws {
        let cache = try Self.makeCacheDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        try Self.seedCache(cache, uid: Self.uid)

        // Reading it back through resolve proves the writer and reader agree on
        // the filename — a mismatch would silently disable the cache forever.
        let mock = Self.makeTransport()
        _ = try await Self.makeResolver(cacheDirectory: cache).resolve(
            vendorID: Self.vendorID,
            productID: Self.productID,
            viaProtocolVersion: 9,
            client: VIAClient(transport: mock)
        )
        #expect(mock.sent.count == 1)
        #expect(!Self.sidecarFilename.contains(":"))
    }
}
