import Foundation
import XCTest
@testable import LatticeServerKit

final class SyncV2WireCodecTests: XCTestCase {
    private let codec = WireV2Codec()

    private let uObj = UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!
    private let uRhs = UUID(uuidString: "10203040-5060-7080-90a0-b0c0d0e0f001")!
    private let uLnk = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
    private let h1 = HLC(physicalMs: 1_735_689_600_000, logical: 1) // 0x01941f297c000001
    private let actor1: UInt32 = 0x1122_3344

    private func dataFromHex(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            bytes.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }
        return Data(bytes)
    }

    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func assertGoldenVector(
        name: String,
        frame: WireV2Frame,
        expectedHex: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let encoded = try codec.encodeFrame(frame)
        XCTAssertEqual(hexString(encoded), expectedHex, "Encode mismatch for \(name)", file: file, line: line)
        let decoded = try codec.decodeFrame(dataFromHex(expectedHex))
        XCTAssertEqual(decoded, frame, "Decode mismatch for \(name)", file: file, line: line)
    }

    // MARK: - All 13 Frozen Golden Hex Vectors (@core-sync #10 + #18)

    func testGolden01_HelloBearer() throws {
        XCTAssertEqual(h1.rawValue, 0x0194_1f29_7c00_0001)
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 1,
            payload: .hello(
                authMode: .bearer,
                token: "tok_abc",
                clientId: "dev-1",
                actorHash: actor1,
                schemaDigest: dataFromHex("deadbeef"),
                clientHLC: h1,
                capabilities: [.intern, .ephemeral],
                clientVersion: "LatticeCore/4.0.0"
            )
        )
        try assertGoldenVector(
            name: "HELLO_BEARER",
            frame: frame,
            expectedHex: "4c2201010007746f6b5f616263056465762d314433221104deadbeef0100007c291f940106114c617474696365436f72652f342e302e30"
        )
    }

    func testGolden02_HelloTransportManaged() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 2,
            payload: .hello(
                authMode: .transportManaged,
                token: "",
                clientId: "dev-2",
                actorHash: 0x5566_7788,
                schemaDigest: dataFromHex("0102"),
                clientHLC: h1,
                capabilities: [.intern],
                clientVersion: "LatticeCore/4.0.0"
            )
        )
        try assertGoldenVector(
            name: "HELLO_TRANSPORT_MANAGED",
            frame: frame,
            expectedHex: "4c2201020100056465762d32887766550201020100007c291f940102114c617474696365436f72652f342e302e30"
        )
    }

    func testGolden03_HelloAck() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 1,
            payload: .helloAck(
                serverHLC: h1,
                serverActorHash: 0x9988_7766,
                negotiatedFlags: [.intern, .ephemeral],
                maxFrameBytes: 4_194_304,
                internTable: WireV2InternTable(tables: [
                    WireV2InternTableEntry(
                        tableId: 1,
                        tableName: "Room",
                        kind: .model,
                        columns: [
                            WireV2InternColumnEntry(colId: 1, name: "title"),
                            WireV2InternColumnEntry(colId: 2, name: "vec"),
                        ]
                    )
                ])
            )
        )
        try assertGoldenVector(
            name: "HELLO_ACK",
            frame: frame,
            expectedHex: "4c2281010100007c291f9401667788990680808002010104526f6f6d000201057469746c650203766563"
        )
    }

    func testGolden04_Subscribe() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 3,
            payload: .subscribe(scopes: [WireV2ScopeCursor(scopeKey: "room:42", clientSeq: 50)])
        )
        try assertGoldenVector(
            name: "SUBSCRIBE",
            frame: frame,
            expectedHex: "4c2203030107726f6f6d3a34323200000000000000"
        )
    }

    func testGolden05_SubAck() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 3,
            payload: .subAck(entries: [
                WireV2SubAckEntry(scopeKey: "room:42", status: .stream, watermarkSeq: 50, errorMessage: "")
            ])
        )
        try assertGoldenVector(
            name: "SUB_ACK",
            frame: frame,
            expectedHex: "4c2282030107726f6f6d3a343200320000000000000000"
        )
    }

    func testGolden06_UploadTxCoreInstrs() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 4,
            payload: .uploadTx(
                txId: 7,
                scopeKey: "room:42",
                txHLC: h1,
                originActor: actor1,
                instructions: [
                    .insertObject(
                        tableId: 1,
                        globalId: uObj,
                        hlc: h1,
                        actorHash: actor1,
                        columns: [
                            WireV2ColumnUpdate(colId: 1, value: .string("Hi"), colHLC: h1, actorHash: actor1),
                            WireV2ColumnUpdate(colId: 2, value: .float32Vector([1.0, -0.5]), colHLC: h1, actorHash: actor1),
                        ]
                    ),
                    .setLink(linkTableId: 2, lhs: uObj, rhs: uRhs, rhsTypeId: 0, hlc: h1, actorHash: actor1),
                    .linkListInsert(
                        linkTableId: 3,
                        globalId: uLnk,
                        lhs: uObj,
                        rhs: uRhs,
                        rhsTypeId: 0,
                        ord: "V",
                        hlc: h1,
                        actorHash: actor1
                    ),
                    .eraseObject(tableId: 1, globalId: uRhs, deletedHLC: h1, actorHash: actor1),
                ]
            )
        )
        try assertGoldenVector(
            name: "UPLOAD_TX_CORE_INSTRS",
            frame: frame,
            expectedHex: "4c220504070000000000000007726f6f6d3a34320100007c291f94014433221104100100112233445566778899aabbccddeeff0100007c291f9401443322110201030248690100007c291f9401443322110206020000803f000000bf0100007c291f940144332211130200112233445566778899aabbccddeeff01102030405060708090a0b0c0d0e0f001000100007c291f9401443322111403aaaaaaaabbbbccccddddeeeeeeeeeeee00112233445566778899aabbccddeeff102030405060708090a0b0c0d0e0f0010001560100007c291f9401443322111201102030405060708090a0b0c0d0e0f0010100007c291f940144332211"
        )
    }

    func testGolden07_Ack() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 4,
            payload: .ack(ackedTxId: 7, scopeKey: "room:42", scopeSeq: 51, serverHLC: h1)
        )
        try assertGoldenVector(
            name: "ACK",
            frame: frame,
            expectedHex: "4c228704070000000000000007726f6f6d3a343233000000000000000100007c291f9401"
        )
    }

    func testGolden08_NackCasConflict() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 4,
            payload: .nack(txId: 7, scopeKey: "room:42", code: .casConflict, message: "mismatch", retryAfterMs: 0)
        )
        try assertGoldenVector(
            name: "NACK_CAS_CONFLICT",
            frame: frame,
            expectedHex: "4c228804070000000000000007726f6f6d3a343202086d69736d6174636800000000"
        )
    }

    func testGolden09_EphemeralDelta() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 0,
            payload: .ephemeralDelta(scopeKey: "room:42", streamId: uObj, seq: 1, payload: Data("ok".utf8))
        )
        try assertGoldenVector(
            name: "EPHEMERAL_DELTA",
            frame: frame,
            expectedHex: "4c22070007726f6f6d3a343200112233445566778899aabbccddeeff0100000000000000026f6b"
        )
    }

    func testGolden10_BootstrapBegin() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 0,
            payload: .bootstrapBegin(scopeKey: "room:42", watermarkSeq: 912, snapshotHLC: h1, estimatedRows: 10)
        )
        try assertGoldenVector(
            name: "BOOTSTRAP_BEGIN",
            frame: frame,
            expectedHex: "4c22830007726f6f6d3a343290030000000000000100007c291f94010a"
        )
    }

    func testGolden11_BootstrapEnd() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 0,
            payload: .bootstrapEnd(scopeKey: "room:42", watermarkSeq: 912)
        )
        try assertGoldenVector(
            name: "BOOTSTRAP_END",
            frame: frame,
            expectedHex: "4c22850007726f6f6d3a34329003000000000000"
        )
    }

    func testGolden12_StreamTxExtendedInstrs() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 0,
            payload: .streamTx(
                scopeKey: "room:42",
                scopeSeq: 52,
                txHLC: h1,
                originActor: actor1,
                instructions: [
                    .updateColumns(
                        tableId: 1,
                        globalId: uObj,
                        columns: [WireV2ColumnUpdate(colId: 1, value: .int64(-7), colHLC: h1, actorHash: actor1)]
                    ),
                    .linkListMove(linkTableId: 3, globalId: uLnk, lhs: uObj, newOrd: "V0V", hlc: h1, actorHash: actor1),
                    .linkListErase(linkTableId: 3, globalId: uLnk, lhs: uObj, deletedHLC: h1, actorHash: actor1),
                    .unionUpsert(
                        unionTableId: 4,
                        globalId: uRhs,
                        caseTag: "ok",
                        hlc: h1,
                        actorHash: actor1,
                        columns: [WireV2ColumnUpdate(colId: 1, value: .double(1.5), colHLC: h1, actorHash: actor1)]
                    ),
                    .geoListReplace(
                        geoTableId: 5,
                        parentId: uObj,
                        hlc: h1,
                        actorHash: actor1,
                        boxes: [GeoBoundsValue(minLat: 1, maxLat: 2, minLon: 3, maxLon: 4)]
                    ),
                ]
            )
        )
        try assertGoldenVector(
            name: "STREAM_TX_EXTENDED_INSTRS",
            frame: frame,
            expectedHex: "4c22860007726f6f6d3a343234000000000000000100007c291f94014433221105110100112233445566778899aabbccddeeff010101f9ffffffffffffff0100007c291f9401443322111503aaaaaaaabbbbccccddddeeeeeeeeeeee00112233445566778899aabbccddeeff035630560100007c291f9401443322111603aaaaaaaabbbbccccddddeeeeeeeeeeee00112233445566778899aabbccddeeff0100007c291f9401443322111704102030405060708090a0b0c0d0e0f001026f6b0100007c291f940144332211010102000000000000f83f0100007c291f940144332211180500112233445566778899aabbccddeeff0100007c291f94014433221101000000000000f03f000000000000004000000000000008400000000000001040"
        )
    }

    func testGolden13_UploadTxScopeAndCAS() throws {
        let frame = WireV2Frame(
            flags: [.schemaInterned],
            requestId: 5,
            payload: .uploadTx(
                txId: 8,
                scopeKey: "room:42",
                txHLC: h1,
                originActor: actor1,
                instructions: [
                    .assertCondition(tableId: 1, globalId: uObj, colId: 1, expectedValue: .int64(42)),
                    .scopeEnter(
                        tableId: 1,
                        globalId: uObj,
                        fromScope: "priv",
                        enterHLC: h1,
                        actorHash: actor1,
                        columns: [WireV2ColumnUpdate(colId: 1, value: .timestamp(1.5), colHLC: h1, actorHash: actor1)],
                        subInstructions: [
                            .setLink(linkTableId: 2, lhs: uObj, rhs: nil, rhsTypeId: 0, hlc: h1, actorHash: actor1)
                        ]
                    ),
                    .scopeExit(tableId: 1, globalId: uRhs, toScope: "priv", exitHLC: h1, actorHash: actor1),
                ]
            )
        )
        try assertGoldenVector(
            name: "UPLOAD_TX_SCOPE_AND_CAS",
            frame: frame,
            expectedHex: "4c220505080000000000000007726f6f6d3a34320100007c291f940144332211031b0100112233445566778899aabbccddeeff01012a00000000000000190100112233445566778899aabbccddeeff04707269760100007c291f940144332211010107000000000000f83f0100007c291f94014433221101130200112233445566778899aabbccddeeff00000100007c291f9401443322111a01102030405060708090a0b0c0d0e0f00104707269760100007c291f940144332211"
        )
    }

    // MARK: - Codec Validation, Bounds & Compression

    func testCodecRejectsMalformedFrames() {
        // Too short
        XCTAssertThrowsError(try codec.decodeFrame(Data([0x4C, 0x22, 0x06]))) { err in
            XCTAssertEqual(err as? WireV2Error, .frameTooShort(3))
        }
        // Invalid magic
        XCTAssertThrowsError(try codec.decodeFrame(Data([0x4D, 0x22, 0x06, 0x00]))) { err in
            XCTAssertEqual(err as? WireV2Error, .invalidMagic(0x4D))
        }
        // Reserved flag bits non-zero (0x04 / 0x08)
        XCTAssertThrowsError(try codec.decodeFrame(Data([0x4C, 0x26, 0x06, 0x00]))) { err in
            XCTAssertEqual(err as? WireV2Error, .nonZeroReservedFlags(0x04))
        }
        // Non-canonical LEB128 (0x80, 0x00 for count=0 in UNSUBSCRIBE)
        XCTAssertThrowsError(try codec.decodeFrame(Data([0x4C, 0x22, 0x04, 0x01, 0x80, 0x00]))) { err in
            XCTAssertEqual(err as? WireV2Error, .nonCanonicalVarint)
        }
        // Disallowed sub-instruction inside ScopeEnter (nested EraseObject 0x12)
        let badScopeEnter = WireV2Frame(
            payload: .uploadTx(
                txId: 1,
                scopeKey: "s",
                txHLC: h1,
                originActor: 1,
                instructions: [
                    .scopeEnter(
                        tableId: 1,
                        globalId: uObj,
                        fromScope: "a",
                        enterHLC: h1,
                        actorHash: 1,
                        columns: [],
                        subInstructions: [.eraseObject(tableId: 1, globalId: uRhs, deletedHLC: h1, actorHash: 1)]
                    )
                ]
            )
        )
        XCTAssertThrowsError(try codec.encodeFrame(badScopeEnter)) { err in
            XCTAssertEqual(err as? WireV2Error, .disallowedScopeEnterSubInstruction(0x12))
        }
    }

    func testCodecCompressionHookAndDecompressionBombGuard() throws {
        struct ReverseXORCompressor: WireV2Compressor {
            func compress(_ data: Data) throws -> Data { Data(data.map { $0 ^ 0xA5 }) }
            func decompress(_ data: Data, maxOutputBytes: Int) throws -> Data {
                guard data.count <= maxOutputBytes else { throw WireV2Error.frameTooLarge(size: data.count, limit: maxOutputBytes) }
                return Data(data.map { $0 ^ 0xA5 })
            }
        }

        let compCodec = WireV2Codec(compressor: ReverseXORCompressor(), compressionThreshold: 8)
        let frame = WireV2Frame(
            flags: [.schemaInterned, .zstdCompressed],
            requestId: 9,
            payload: .ping(clientTimeMs: 123_456_789)
        )
        let encoded = try compCodec.encodeFrame(frame)
        XCTAssertEqual(encoded[1] & 0x01, 0x01)
        let decoded = try compCodec.decodeFrame(encoded)
        XCTAssertEqual(decoded.payload, frame.payload)

        // Decompression bomb header claiming uncompressed size > 4 MiB is rejected BEFORE decompressing
        var bomb = Data([0x4C, 0x23, 0x06, 0x00])
        // uvarint(4_194_305) = 0x81 0x80 0x80 0x02
        bomb.append(contentsOf: [0x81, 0x80, 0x80, 0x02, 0x01, 0x02])
        XCTAssertThrowsError(try compCodec.decodeFrame(bomb)) { err in
            if case .frameTooLarge = err as? WireV2Error {
                // expected
            } else {
                XCTFail("Expected frameTooLarge, got \(err)")
            }
        }

        // Forced zstd whose compressed output exceeds maxFrameBytes throws frameTooLarge,
        // while automatic compression on an expanding frame falls back cleanly to uncompressed.
        struct ExpandingCompressor: WireV2Compressor {
            func compress(_ data: Data) throws -> Data { data + Data(repeating: 0xEE, count: 64) }
            func decompress(_ data: Data, maxOutputBytes: Int) throws -> Data {
                Data(data.prefix(maxOutputBytes))
            }
        }
        let tightCodec = WireV2Codec(compressor: ExpandingCompressor(), compressionThreshold: 0, maxFrameBytes: 32)
        let forcedTightFrame = WireV2Frame(flags: [.schemaInterned, .zstdCompressed], requestId: 1, payload: .ping(clientTimeMs: 42))
        XCTAssertThrowsError(try tightCodec.encodeFrame(forcedTightFrame)) { err in
            guard case .frameTooLarge = err as? WireV2Error else {
                return XCTFail("Expected frameTooLarge on expanding forced-compressed frame, got \(err)")
            }
        }
        let autoTightFrame = WireV2Frame(flags: [.schemaInterned], requestId: 1, payload: .ping(clientTimeMs: 42))
        let autoTightEncoded = try tightCodec.encodeFrame(autoTightFrame)
        XCTAssertEqual(autoTightEncoded.count, 12, "Auto-compression must fall back to uncompressed when compressed framing expands")
        XCTAssertEqual(autoTightEncoded[1] & 0x01, 0)
        XCTAssertEqual(try tightCodec.decodeFrame(autoTightEncoded).payload, autoTightFrame.payload)
    }

    // MARK: - HLC, FractionalIndex, CatchUpGateEvaluator & WritePolicyV2

    func testHLCBit63ClampAndSkewRejection() throws {
        let clock = HLCClock(actorId: "srv", maxFutureDriftMs: 300_000, wallClockMs: { 1_000_000 })
        // Bit-63-corrupted HLC must be rejected with invalidHighBitSet (never wrap to 0)
        let corrupted = HLC(rawValue: 0x8000_0000_0000_0001)
        XCTAssertTrue(corrupted.hasHighBitSet)
        XCTAssertThrowsError(try clock.validateRemote(corrupted, rejectOnExcessDrift: false)) { err in
            XCTAssertEqual(err as? HLCError, .invalidHighBitSet(rawValue: corrupted.rawValue))
        }
        XCTAssertThrowsError(try clock.observeRemote(corrupted, rejectOnExcessDrift: false)) { err in
            XCTAssertEqual(err as? HLCError, .invalidHighBitSet(rawValue: corrupted.rawValue))
        }
        // Excessive future drift rejects under rejectOnExcessDrift: true and clamps under false
        let farFuture = HLC(physicalMs: 1_900_000, logical: 7)
        XCTAssertFalse(farFuture.hasHighBitSet)
        XCTAssertThrowsError(try clock.validateRemote(farFuture, rejectOnExcessDrift: true)) { err in
            guard case .clockSkewExceeded = err as? HLCError else {
                return XCTFail("Expected clockSkewExceeded, got \(err)")
            }
        }
        XCTAssertThrowsError(try clock.observeRemote(farFuture, rejectOnExcessDrift: true)) { err in
            guard case .clockSkewExceeded = err as? HLCError else {
                return XCTFail("Expected clockSkewExceeded, got \(err)")
            }
        }
        let clamped = try clock.observeRemote(farFuture, rejectOnExcessDrift: false)
        XCTAssertEqual(clamped.physicalMs, 1_300_000)
        XCTAssertEqual(clamped.logical, 1)
    }

    func testFractionalIndexStrictASCIIOrdering() {
        XCTAssertTrue(FractionalIndex.isValidKey("V"))
        XCTAssertTrue(FractionalIndex.isValidKey("01V"))
        XCTAssertFalse(FractionalIndex.isValidKey(""))
        XCTAssertFalse(FractionalIndex.isValidKey("0"))
        XCTAssertFalse(FractionalIndex.isValidKey("V0"))
        XCTAssertFalse(FractionalIndex.isValidKey("a-1"))

        let keys = FractionalIndex.generateKeys(count: 100)
        for i in 0..<keys.count {
            XCTAssertTrue(FractionalIndex.isValidKey(keys[i]), "Generated fractional key at index \(i) must be canonical")
            if i > 0 {
                XCTAssertTrue(keys[i - 1].utf8.lexicographicallyPrecedes(keys[i].utf8))
                let mid = FractionalIndex.between(keys[i - 1], keys[i])
                XCTAssertTrue(FractionalIndex.isValidKey(mid))
                XCTAssertTrue(keys[i - 1].utf8.lexicographicallyPrecedes(mid.utf8))
                XCTAssertTrue(mid.utf8.lexicographicallyPrecedes(keys[i].utf8))
            }
        }
    }

    func testCatchUpGateEvaluatorAll3Branches() {
        // Branch 1: current even with empty retained changelog (>7d pruned)
        XCTAssertEqual(
            CatchUpGateEvaluator.classify(clientSeq: 50, headSeq: 50, retainedSeqsAfterClient: []),
            .streamCurrent(watermarkSeq: 50)
        )
        // Branch 2: contiguous incremental
        XCTAssertEqual(
            CatchUpGateEvaluator.classify(clientSeq: 50, headSeq: 53, retainedSeqsAfterClient: [51, 52, 53]),
            .incrementalStream(startSeq: 51, endSeq: 53)
        )
        // Branch 3a: cold client
        XCTAssertEqual(
            CatchUpGateEvaluator.classify(clientSeq: 0, headSeq: 53, retainedSeqsAfterClient: [1, 2]),
            .bootstrapRequired(watermarkSeq: 53)
        )
        // Branch 3b: ahead client
        XCTAssertEqual(
            CatchUpGateEvaluator.classify(clientSeq: 60, headSeq: 53, retainedSeqsAfterClient: []),
            .bootstrapRequired(watermarkSeq: 53)
        )
        // Branch 3c: pruned leading gap
        XCTAssertEqual(
            CatchUpGateEvaluator.classify(clientSeq: 50, headSeq: 53, retainedSeqsAfterClient: [52, 53]),
            .bootstrapRequired(watermarkSeq: 53)
        )
        // Branch 3d: internal gap
        XCTAssertEqual(
            CatchUpGateEvaluator.classify(clientSeq: 50, headSeq: 53, retainedSeqsAfterClient: [51, 53]),
            .bootstrapRequired(watermarkSeq: 53)
        )
    }

    func testWritePolicyV2BinaryEnforcementWithoutJSON() {
        let manifest = LatticeSchemaManifest(models: [
            LatticeModelDescriptor(
                tableId: 1,
                name: "Room",
                columns: [LatticeColumnDescriptor(id: 1, name: "title", type: .text)]
            ),
            LatticeModelDescriptor(
                tableId: 2,
                name: "AuditEvent",
                columns: [LatticeColumnDescriptor(id: 1, name: "body", type: .text)]
            ),
        ])
        let principal = SyncV2Principal(tenantId: UUID(), userId: UUID())
        let ctx = SyncV2WriteContext(principal: principal, scopeKey: "room:1", txId: 1, txHLC: h1, originActor: actor1)

        let policy = WritePolicyV2(
            allowedOperations: ["Room": [.insert, .update, .delete], "AuditEvent": [.insert]],
            unlistedTables: .deny,
            immutableTables: ["AuditEvent"],
            maxDeletesPerTransaction: 1,
            allowScopeMoves: false
        )

        // Allowed insert with matching colId 0 scopeKey passes even when allowScopeMoves == false
        XCTAssertNil(
            policy.violation(
                context: ctx,
                instructions: [
                    .insertObject(tableId: 1, globalId: uObj, hlc: h1, actorHash: actor1, columns: [
                        WireV2ColumnUpdate(colId: 0, value: .string("room:1"), colHLC: h1, actorHash: actor1),
                        WireV2ColumnUpdate(colId: 1, value: .string("ok"), colHLC: h1, actorHash: actor1),
                    ])
                ],
                manifest: manifest
            )
        )

        // Cross-scope move rejected when allowScopeMoves == false
        XCTAssertNotNil(
            policy.violation(
                context: ctx,
                instructions: [
                    .updateColumns(tableId: 1, globalId: uObj, columns: [
                        WireV2ColumnUpdate(colId: 0, value: .string("room:2"), colHLC: h1, actorHash: actor1)
                    ])
                ],
                manifest: manifest
            )
        )

        // Immutable table rejects updateColumns
        XCTAssertNotNil(
            policy.violation(
                context: ctx,
                instructions: [
                    .updateColumns(tableId: 2, globalId: uObj, columns: [
                        WireV2ColumnUpdate(colId: 1, value: .string("tamper"), colHLC: h1, actorHash: actor1)
                    ])
                ],
                manifest: manifest
            )
        )

        // Delete cap enforced across transaction
        XCTAssertNotNil(
            policy.violation(
                context: ctx,
                instructions: [
                    .eraseObject(tableId: 1, globalId: uObj, deletedHLC: h1, actorHash: actor1),
                    .eraseObject(tableId: 1, globalId: uRhs, deletedHLC: h1, actorHash: actor1),
                ],
                manifest: manifest
            )
        )

        // Unknown tableId fails closed
        XCTAssertNotNil(
            policy.violation(
                context: ctx,
                instructions: [
                    .eraseObject(tableId: 999, globalId: uObj, deletedHLC: h1, actorHash: actor1)
                ],
                manifest: manifest
            )
        )
    }
}
