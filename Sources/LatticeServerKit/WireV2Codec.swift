import Foundation

/// Optional compression hook for `lattice.sync.v2` frames carrying `WireV2FrameFlags.zstdCompressed`.
public protocol WireV2Compressor: Sendable {
    func compress(_ data: Data) throws -> Data
    func decompress(_ data: Data, maxOutputBytes: Int) throws -> Data
}

public enum WireV2Error: Error, Sendable, Equatable, CustomStringConvertible {
    case frameTooShort(Int)
    case invalidMagic(UInt8)
    case unsupportedVersion(UInt8)
    case nonZeroReservedFlags(UInt8)
    case unknownOpcode(UInt8)
    case unknownInstructionTag(UInt8)
    case disallowedScopeEnterSubInstruction(UInt8)
    case unknownValueTag(UInt8)
    case unknownSubAckStatus(UInt8)
    case unknownNackCode(UInt8)
    case unknownAuthMode(UInt8)
    case unknownTableKind(UInt8)
    case unknownScopeRevokedReason(UInt8)
    case frameTooLarge(size: Int, limit: Int)
    case truncatedInput
    case varintOverflow
    case nonCanonicalVarint
    case invalidUTF8
    case invalidBooleanFlag(UInt8)
    case trailingBytes(Int)
    case compressionUnsupported
    case decompressedSizeMismatch(expected: Int, actual: Int)

    public var description: String {
        switch self {
        case .frameTooShort(let n): return "WireV2 frame too short (\(n) bytes)"
        case .invalidMagic(let m): return String(format: "Invalid WireV2 magic byte 0x%02x (expected 0x4C)", m)
        case .unsupportedVersion(let v): return String(format: "Unsupported WireV2 version nibble 0x%02x", v)
        case .nonZeroReservedFlags(let f): return String(format: "Non-zero reserved WireV2 flag bits 0x%02x", f)
        case .unknownOpcode(let op): return String(format: "Unknown WireV2 opcode 0x%02x", op)
        case .unknownInstructionTag(let t): return String(format: "Unknown WireV2 instruction tag 0x%02x", t)
        case .disallowedScopeEnterSubInstruction(let t):
            return String(format: "Disallowed sub-instruction tag 0x%02x inside ScopeEnter", t)
        case .unknownValueTag(let t): return String(format: "Unknown WireV2 value tag 0x%02x", t)
        case .unknownSubAckStatus(let s): return "Unknown SUB_ACK status \(s)"
        case .unknownNackCode(let c): return "Unknown NACK code \(c)"
        case .unknownAuthMode(let a): return "Unknown auth mode \(a)"
        case .unknownTableKind(let k): return "Unknown interned table kind \(k)"
        case .unknownScopeRevokedReason(let r): return "Unknown SCOPE_REVOKED reason \(r)"
        case .frameTooLarge(let size, let limit): return "WireV2 frame size \(size) exceeds limit \(limit)"
        case .truncatedInput: return "Unexpected end of WireV2 frame"
        case .varintOverflow: return "WireV2 varint overflow"
        case .nonCanonicalVarint: return "Non-canonical WireV2 varint encoding (trailing zero byte)"
        case .invalidUTF8: return "Invalid UTF-8 string in WireV2 frame"
        case .invalidBooleanFlag(let b): return "Invalid WireV2 optional flag byte \(b) (expected 0 or 1)"
        case .trailingBytes(let n): return "Unexpected \(n) trailing bytes after WireV2 payload"
        case .compressionUnsupported: return "Compressed WireV2 frame received with no WireV2Compressor configured"
        case .decompressedSizeMismatch(let expected, let actual):
            return "Decompressed WireV2 payload size \(actual) does not match header length \(expected)"
        }
    }
}

public struct WireV2FrameFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let zstdCompressed = WireV2FrameFlags(rawValue: 0x01)
    public static let schemaInterned = WireV2FrameFlags(rawValue: 0x02)
}

public struct WireV2Capabilities: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let zstd = WireV2Capabilities(rawValue: 0x01)
    public static let intern = WireV2Capabilities(rawValue: 0x02)
    public static let ephemeral = WireV2Capabilities(rawValue: 0x04)
}

public enum WireV2Opcode: UInt8, Sendable, Hashable {
    // Client -> Server
    case hello = 0x01
    case authRefresh = 0x02
    case subscribe = 0x03
    case unsubscribe = 0x04
    case uploadTx = 0x05
    case ping = 0x06
    case ephemeralDelta = 0x07

    // Server -> Client
    case helloAck = 0x81
    case subAck = 0x82
    case bootstrapBegin = 0x83
    case bootstrapChunk = 0x84
    case bootstrapEnd = 0x85
    case streamTx = 0x86
    case ack = 0x87
    case nack = 0x88
    case scopeRevoked = 0x89
    case pong = 0x8A
}

public enum WireV2AuthMode: UInt8, Sendable, Hashable {
    case bearer = 0x00
    case transportManaged = 0x01
}

public enum WireV2TableKind: UInt8, Sendable, Hashable {
    case model = 0x00
    case linkToOne = 0x01
    case linkList = 0x02
    case union = 0x03
    case geoList = 0x04
}

public enum WireV2SubAckStatus: UInt8, Sendable, Hashable {
    case stream = 0x00
    case bootstrap = 0x01
    case deniedAuth = 0x02
    case deniedPolicy = 0x03
    case deniedNotFound = 0x04
}

public enum WireV2NackCode: UInt8, Sendable, Hashable {
    case transient = 0x01
    case casConflict = 0x02
    case policy = 0x03
    case auth = 0x04
    case schema = 0x05
}

public enum WireV2ScopeRevokedReason: UInt8, Sendable, Hashable {
    case accessRevoked = 0x00
    case scopeDeleted = 0x01
    case tenantMigrated = 0x02
}

public struct GeoBoundsValue: Sendable, Hashable, Codable {
    public let minLat: Double
    public let maxLat: Double
    public let minLon: Double
    public let maxLon: Double

    public init(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) {
        self.minLat = minLat
        self.maxLat = maxLat
        self.minLon = minLon
        self.maxLon = maxLon
    }
}

/// Frozen `lattice.sync.v2` wire value matching `LatticeCore`'s `wire_value` byte-for-byte.
///
/// Tag layout:
/// - `0x00` NULL
/// - `0x01` INT64 (`i64_le`)
/// - `0x02` DOUBLE (`f64_le`)
/// - `0x03` STRING (`uvarint(len)` + UTF-8)
/// - `0x04` BYTES (`uvarint(len)` + raw bytes)
/// - `0x05` UUID16 (16 raw RFC 4122 bytes)
/// - `0x06` FLOAT32_VEC (`uvarint(dim)` + `dim * f32_le`)
/// - `0x07` TIMESTAMP_F64 (`f64_le`)
/// - `0x08` GEO_BOUNDS (`4 * f64_le`: minLat, maxLat, minLon, maxLon)
public enum WireV2Value: Sendable, Hashable {
    case null
    case int64(Int64)
    case double(Double)
    case string(String)
    case bytes(Data)
    case uuid(UUID)
    case float32Vector([Float])
    case timestamp(Double)
    case geoBounds(GeoBoundsValue)

    /// Convenience helper encoding booleans as SQLite/wire `INT64` (`0` / `1`).
    public static func bool(_ value: Bool) -> WireV2Value {
        .int64(value ? 1 : 0)
    }

    /// Convenience helper encoding JSON text as wire `STRING`.
    public static func json(_ value: String) -> WireV2Value {
        .string(value)
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

/// Per-column mutation (`col_mut`): `uvarint(col_id) + wire_value + u64_le(col_hlc) + u32_le(actor_hash)`.
public struct WireV2ColumnUpdate: Sendable, Hashable {
    public let colId: UInt32
    public let value: WireV2Value
    public let colHLC: HLC
    public let actorHash: UInt32

    public init(colId: UInt32, value: WireV2Value, colHLC: HLC, actorHash: UInt32 = 0) {
        self.colId = colId
        self.value = value
        self.colHLC = colHLC
        self.actorHash = actorHash
    }
}

public struct WireV2InternColumnEntry: Sendable, Hashable {
    public let colId: UInt32
    public let name: String

    public init(colId: UInt32, name: String) {
        self.colId = colId
        self.name = name
    }
}

public struct WireV2InternTableEntry: Sendable, Hashable {
    public let tableId: UInt32
    public let tableName: String
    public let kind: WireV2TableKind
    public let columns: [WireV2InternColumnEntry]

    public init(
        tableId: UInt32,
        tableName: String,
        kind: WireV2TableKind = .model,
        columns: [WireV2InternColumnEntry]
    ) {
        self.tableId = tableId
        self.tableName = tableName
        self.kind = kind
        self.columns = columns
    }
}

public struct WireV2InternTable: Sendable, Hashable {
    public let tables: [WireV2InternTableEntry]

    public init(tables: [WireV2InternTableEntry]) {
        self.tables = tables
    }
}

public struct WireV2ScopeCursor: Sendable, Hashable {
    public let scopeKey: String
    public let clientSeq: UInt64

    public init(scopeKey: String, clientSeq: UInt64) {
        self.scopeKey = scopeKey
        self.clientSeq = clientSeq
    }
}

public struct WireV2SubAckEntry: Sendable, Hashable {
    public let scopeKey: String
    public let status: WireV2SubAckStatus
    public let watermarkSeq: UInt64
    public let errorMessage: String

    public init(
        scopeKey: String,
        status: WireV2SubAckStatus,
        watermarkSeq: UInt64,
        errorMessage: String = ""
    ) {
        self.scopeKey = scopeKey
        self.status = status
        self.watermarkSeq = watermarkSeq
        self.errorMessage = errorMessage
    }
}

/// Frozen `lattice.sync.v2` binary instruction set (`0x10..0x1B`), matching `LatticeCore/wire_v2.hpp` byte-for-byte.
public enum WireV2Instruction: Sendable, Hashable {
    /// `0x10`: `uvarint tid, uuid16 gid, u64_le hlc, u32_le actor, uvarint nc, nc * col_mut`
    case insertObject(tableId: UInt32, globalId: UUID, hlc: HLC, actorHash: UInt32, columns: [WireV2ColumnUpdate])
    /// `0x11`: `uvarint tid, uuid16 gid, uvarint nc, nc * col_mut`
    case updateColumns(tableId: UInt32, globalId: UUID, columns: [WireV2ColumnUpdate])
    /// `0x12`: `uvarint tid, uuid16 gid, u64_le del_hlc, u32_le actor`
    case eraseObject(tableId: UInt32, globalId: UUID, deletedHLC: HLC, actorHash: UInt32)
    /// `0x13`: `uvarint link_tid, uuid16 lhs, opt_uuid16 rhs, uvarint rhs_type_id, u64_le hlc, u32_le actor`
    case setLink(linkTableId: UInt32, lhs: UUID, rhs: UUID?, rhsTypeId: UInt32, hlc: HLC, actorHash: UInt32)
    /// `0x14`: `uvarint link_tid, uuid16 link_id, uuid16 lhs, uuid16 rhs, uvarint rhs_type_id, str ord, u64_le hlc, u32_le actor`
    case linkListInsert(
        linkTableId: UInt32,
        globalId: UUID,
        lhs: UUID,
        rhs: UUID,
        rhsTypeId: UInt32,
        ord: String,
        hlc: HLC,
        actorHash: UInt32
    )
    /// `0x15`: `uvarint link_tid, uuid16 link_id, uuid16 lhs, str new_ord, u64_le hlc, u32_le actor`
    case linkListMove(linkTableId: UInt32, globalId: UUID, lhs: UUID, newOrd: String, hlc: HLC, actorHash: UInt32)
    /// `0x16`: `uvarint link_tid, uuid16 link_id, uuid16 lhs, u64_le del_hlc, u32_le actor`
    case linkListErase(linkTableId: UInt32, globalId: UUID, lhs: UUID, deletedHLC: HLC, actorHash: UInt32)
    /// `0x17`: `uvarint union_tid, uuid16 gid, str case_tag, u64_le hlc, u32_le actor, uvarint nf, nf * col_mut`
    case unionUpsert(
        unionTableId: UInt32,
        globalId: UUID,
        caseTag: String,
        hlc: HLC,
        actorHash: UInt32,
        columns: [WireV2ColumnUpdate]
    )
    /// `0x18`: `uvarint geo_tid, uuid16 owner_gid, u64_le hlc, u32_le actor, uvarint nb, nb * (4*f64_le)`
    case geoListReplace(geoTableId: UInt32, parentId: UUID, hlc: HLC, actorHash: UInt32, boxes: [GeoBoundsValue])
    /// `0x19`: `uvarint tid, uuid16 gid, str from_scope, u64_le enter_hlc, u32_le actor, uvarint nc, nc * col_mut, uvarint ns, ns * sub_instr`
    /// Sub-instructions are restricted to depth 1 and tags `0x13, 0x14, 0x17, 0x18`.
    case scopeEnter(
        tableId: UInt32,
        globalId: UUID,
        fromScope: String,
        enterHLC: HLC,
        actorHash: UInt32,
        columns: [WireV2ColumnUpdate],
        subInstructions: [WireV2Instruction]
    )
    /// `0x1A`: `uvarint tid, uuid16 gid, str to_scope, u64_le exit_hlc, u32_le actor`
    case scopeExit(tableId: UInt32, globalId: UUID, toScope: String, exitHLC: HLC, actorHash: UInt32)
    /// `0x1B`: `uvarint tid, uuid16 gid, uvarint col_id, wire_value expected`
    case assertCondition(tableId: UInt32, globalId: UUID, colId: UInt32, expectedValue: WireV2Value)

    /// The primary interned table identifier targeted by this instruction.
    public var targetTableId: UInt32 {
        switch self {
        case .insertObject(let tid, _, _, _, _),
             .updateColumns(let tid, _, _),
             .eraseObject(let tid, _, _, _),
             .scopeEnter(let tid, _, _, _, _, _, _),
             .scopeExit(let tid, _, _, _, _),
             .assertCondition(let tid, _, _, _):
            return tid
        case .setLink(let lid, _, _, _, _, _),
             .linkListInsert(let lid, _, _, _, _, _, _, _),
             .linkListMove(let lid, _, _, _, _, _),
             .linkListErase(let lid, _, _, _, _):
            return lid
        case .unionUpsert(let uid, _, _, _, _, _):
            return uid
        case .geoListReplace(let gid, _, _, _, _):
            return gid
        }
    }
}

public enum WireV2Payload: Sendable, Hashable {
    case hello(
        authMode: WireV2AuthMode,
        token: String,
        clientId: String,
        actorHash: UInt32,
        schemaDigest: Data,
        clientHLC: HLC,
        capabilities: WireV2Capabilities,
        clientVersion: String
    )
    case authRefresh(authMode: WireV2AuthMode, token: String)
    case subscribe(scopes: [WireV2ScopeCursor])
    case unsubscribe(scopeKeys: [String])
    case uploadTx(
        txId: UInt64,
        scopeKey: String,
        txHLC: HLC,
        originActor: UInt32,
        instructions: [WireV2Instruction]
    )
    case ping(clientTimeMs: UInt64)
    case ephemeralDelta(scopeKey: String, streamId: UUID, seq: UInt64, payload: Data)

    case helloAck(
        serverHLC: HLC,
        serverActorHash: UInt32,
        negotiatedFlags: WireV2Capabilities,
        maxFrameBytes: UInt64,
        internTable: WireV2InternTable
    )
    case subAck(entries: [WireV2SubAckEntry])
    case bootstrapBegin(scopeKey: String, watermarkSeq: UInt64, snapshotHLC: HLC, estimatedRows: UInt64)
    case bootstrapChunk(scopeKey: String, chunkIndex: UInt64, instructions: [WireV2Instruction])
    case bootstrapEnd(scopeKey: String, watermarkSeq: UInt64)
    case streamTx(
        scopeKey: String,
        scopeSeq: UInt64,
        txHLC: HLC,
        originActor: UInt32,
        instructions: [WireV2Instruction]
    )
    case ack(ackedTxId: UInt64, scopeKey: String, scopeSeq: UInt64, serverHLC: HLC)
    case nack(txId: UInt64, scopeKey: String, code: WireV2NackCode, message: String, retryAfterMs: UInt32)
    case scopeRevoked(scopeKey: String, reason: WireV2ScopeRevokedReason, message: String)
    case pong(clientTimeMs: UInt64, serverTimeMs: UInt64, serverHLC: HLC)

    public var opcode: WireV2Opcode {
        switch self {
        case .hello: return .hello
        case .authRefresh: return .authRefresh
        case .subscribe: return .subscribe
        case .unsubscribe: return .unsubscribe
        case .uploadTx: return .uploadTx
        case .ping: return .ping
        case .ephemeralDelta: return .ephemeralDelta
        case .helloAck: return .helloAck
        case .subAck: return .subAck
        case .bootstrapBegin: return .bootstrapBegin
        case .bootstrapChunk: return .bootstrapChunk
        case .bootstrapEnd: return .bootstrapEnd
        case .streamTx: return .streamTx
        case .ack: return .ack
        case .nack: return .nack
        case .scopeRevoked: return .scopeRevoked
        case .pong: return .pong
        }
    }
}

public struct WireV2Frame: Sendable, Hashable {
    public let flags: WireV2FrameFlags
    public let requestId: UInt8
    public let payload: WireV2Payload

    public init(flags: WireV2FrameFlags = [.schemaInterned], requestId: UInt8 = 0, payload: WireV2Payload) {
        self.flags = flags
        self.requestId = requestId
        self.payload = payload
    }
}

/// Binary encoder/decoder matching `LatticeCore` (`wire_v2.hpp` / `wire_v2.cpp`) and
/// `LatticePostgres` byte-for-byte.
///
/// Header layout (4 bytes, max 4,194,304 B total uncompressed frame):
/// - Byte 0: magic `0x4C` (`'L'`)
/// - Byte 1: `0x20 | flags` (`0x01` = ZSTD, `0x02` = INTERN; reserved bits `0x0C` MUST be 0)
/// - Byte 2: opcode (`WireV2Opcode`)
/// - Byte 3: `req_id` (`u8`, `0` for unsolicited pushes)
public struct WireV2Codec: Sendable {
    public static let subprotocol = "lattice.sync.v2"
    public static let magicByte: UInt8 = 0x4C
    public static let versionNibble: UInt8 = 0x20
    public static let headerSize: Int = 4
    public static let maxUncompressedFrameBytes: Int = 4 * 1024 * 1024
    public static let defaultCompressionThreshold: Int = 1024

    public let compressor: (any WireV2Compressor)?
    public let compressionThreshold: Int
    public let maxFrameBytes: Int

    public init(
        compressor: (any WireV2Compressor)? = nil,
        compressionThreshold: Int = WireV2Codec.defaultCompressionThreshold,
        maxFrameBytes: Int = WireV2Codec.maxUncompressedFrameBytes
    ) {
        precondition(maxFrameBytes >= Self.headerSize && maxFrameBytes <= Self.maxUncompressedFrameBytes,
                     "maxFrameBytes must be in 4...\(Self.maxUncompressedFrameBytes)")
        self.compressor = compressor
        self.compressionThreshold = compressionThreshold
        self.maxFrameBytes = maxFrameBytes
    }

    // MARK: - Frame Encode / Decode

    public func encodeFrame(_ frame: WireV2Frame) throws -> Data {
        var body = ByteWriter()
        try encodePayload(frame.payload, into: &body)
        let uncompressed = body.data

        let totalUncompressed = Self.headerSize + uncompressed.count
        guard totalUncompressed <= maxFrameBytes else {
            throw WireV2Error.frameTooLarge(size: totalUncompressed, limit: maxFrameBytes)
        }

        var flags = frame.flags
        if (flags.rawValue & 0x0C) != 0 {
            throw WireV2Error.nonZeroReservedFlags(flags.rawValue & 0x0C)
        }

        let wireBody: Data
        if let compressor,
           flags.contains(.zstdCompressed) || uncompressed.count >= compressionThreshold {
            let compressed = try compressor.compress(uncompressed)
            var framed = ByteWriter()
            framed.writeVarint(UInt64(uncompressed.count))
            framed.data.append(compressed)
            if flags.contains(.zstdCompressed) {
                let totalCompressed = Self.headerSize + framed.data.count
                guard totalCompressed <= maxFrameBytes else {
                    throw WireV2Error.frameTooLarge(size: totalCompressed, limit: maxFrameBytes)
                }
                flags.insert(.zstdCompressed)
                wireBody = framed.data
            } else if framed.data.count < uncompressed.count,
                      Self.headerSize + framed.data.count <= maxFrameBytes {
                flags.insert(.zstdCompressed)
                wireBody = framed.data
            } else {
                flags.remove(.zstdCompressed)
                wireBody = uncompressed
            }
        } else {
            flags.remove(.zstdCompressed)
            wireBody = uncompressed
        }

        var out = Data()
        out.reserveCapacity(Self.headerSize + wireBody.count)
        out.append(Self.magicByte)
        out.append(Self.versionNibble | (flags.rawValue & 0x03))
        out.append(frame.payload.opcode.rawValue)
        out.append(frame.requestId)
        out.append(wireBody)
        return out
    }

    public func decodeFrame(_ data: Data) throws -> WireV2Frame {
        guard data.count >= Self.headerSize else {
            throw WireV2Error.frameTooShort(data.count)
        }
        let magic = data[data.startIndex]
        guard magic == Self.magicByte else {
            throw WireV2Error.invalidMagic(magic)
        }
        let versionAndFlags = data[data.startIndex + 1]
        let version = versionAndFlags & 0xF0
        guard version == Self.versionNibble else {
            throw WireV2Error.unsupportedVersion(version)
        }
        let reservedBits = versionAndFlags & 0x0C
        guard reservedBits == 0 else {
            throw WireV2Error.nonZeroReservedFlags(reservedBits)
        }
        let flags = WireV2FrameFlags(rawValue: versionAndFlags & 0x03)
        let rawOpcode = data[data.startIndex + 2]
        guard let opcode = WireV2Opcode(rawValue: rawOpcode) else {
            throw WireV2Error.unknownOpcode(rawOpcode)
        }
        let requestId = data[data.startIndex + 3]

        let rawBody = Data(data[(data.startIndex + Self.headerSize)...])
        let uncompressedBody: Data
        if flags.contains(.zstdCompressed) {
            guard Self.headerSize + rawBody.count <= maxFrameBytes else {
                throw WireV2Error.frameTooLarge(size: Self.headerSize + rawBody.count, limit: maxFrameBytes)
            }
            guard let compressor else {
                throw WireV2Error.compressionUnsupported
            }
            var compReader = ByteReader(rawBody)
            let expectedLenU64 = try compReader.readVarint()
            let maxPayload = UInt64(maxFrameBytes - Self.headerSize)
            guard expectedLenU64 <= maxPayload else {
                throw WireV2Error.frameTooLarge(
                    size: Int(min(expectedLenU64 + UInt64(Self.headerSize), UInt64(Int.max))),
                    limit: maxFrameBytes
                )
            }
            let expectedLen = Int(expectedLenU64)
            let compressedSlice = Data(compReader.bytes[compReader.offset...])
            let decompressed = try compressor.decompress(compressedSlice, maxOutputBytes: expectedLen)
            guard decompressed.count == expectedLen else {
                throw WireV2Error.decompressedSizeMismatch(expected: expectedLen, actual: decompressed.count)
            }
            uncompressedBody = decompressed
        } else {
            let totalSize = Self.headerSize + rawBody.count
            guard totalSize <= maxFrameBytes else {
                throw WireV2Error.frameTooLarge(size: totalSize, limit: maxFrameBytes)
            }
            uncompressedBody = rawBody
        }

        var reader = ByteReader(uncompressedBody)
        let payload = try decodePayload(opcode: opcode, from: &reader)
        if reader.remaining > 0 {
            throw WireV2Error.trailingBytes(reader.remaining)
        }
        return WireV2Frame(flags: flags, requestId: requestId, payload: payload)
    }

    // MARK: - Standalone Instruction Batch (`lattice_changelog.instr_bytes`)

    public func encodeInstructions(_ instructions: [WireV2Instruction]) throws -> Data {
        var writer = ByteWriter()
        try encodeInstructionList(instructions, into: &writer, isSubInstruction: false)
        guard writer.data.count <= maxFrameBytes else {
            throw WireV2Error.frameTooLarge(size: writer.data.count, limit: maxFrameBytes)
        }
        return writer.data
    }

    public func decodeInstructions(_ data: Data) throws -> [WireV2Instruction] {
        guard data.count <= maxFrameBytes else {
            throw WireV2Error.frameTooLarge(size: data.count, limit: maxFrameBytes)
        }
        var reader = ByteReader(data)
        let instructions = try decodeInstructionList(from: &reader, isSubInstruction: false)
        if reader.remaining > 0 {
            throw WireV2Error.trailingBytes(reader.remaining)
        }
        return instructions
    }

    // MARK: - Payload Encoding

    private func encodePayload(_ payload: WireV2Payload, into w: inout ByteWriter) throws {
        switch payload {
        case .hello(let authMode, let token, let clientId, let actorHash, let schemaDigest, let clientHLC, let capabilities, let clientVersion):
            w.writeUInt8(authMode.rawValue)
            w.writeString(token)
            w.writeString(clientId)
            w.writeUInt32LE(actorHash)
            w.writeBytes(schemaDigest)
            w.writeUInt64LE(clientHLC.rawValue)
            w.writeVarint(capabilities.rawValue)
            w.writeString(clientVersion)

        case .authRefresh(let authMode, let token):
            w.writeUInt8(authMode.rawValue)
            w.writeString(token)

        case .subscribe(let scopes):
            w.writeVarint(UInt64(scopes.count))
            for s in scopes {
                w.writeString(s.scopeKey)
                w.writeUInt64LE(s.clientSeq)
            }

        case .unsubscribe(let scopeKeys):
            w.writeVarint(UInt64(scopeKeys.count))
            for key in scopeKeys {
                w.writeString(key)
            }

        case .uploadTx(let txId, let scopeKey, let txHLC, let originActor, let instructions):
            w.writeUInt64LE(txId)
            w.writeString(scopeKey)
            w.writeUInt64LE(txHLC.rawValue)
            w.writeUInt32LE(originActor)
            try encodeInstructionList(instructions, into: &w, isSubInstruction: false)

        case .ping(let clientTimeMs):
            w.writeUInt64LE(clientTimeMs)

        case .ephemeralDelta(let scopeKey, let streamId, let seq, let payload):
            w.writeString(scopeKey)
            w.writeUUID(streamId)
            w.writeUInt64LE(seq)
            w.writeBytes(payload)

        case .helloAck(let serverHLC, let serverActorHash, let negotiatedFlags, let maxFrameBytes, let internTable):
            w.writeUInt64LE(serverHLC.rawValue)
            w.writeUInt32LE(serverActorHash)
            w.writeVarint(negotiatedFlags.rawValue)
            w.writeVarint(maxFrameBytes)
            w.writeVarint(UInt64(internTable.tables.count))
            for table in internTable.tables {
                w.writeVarint(UInt64(table.tableId))
                w.writeString(table.tableName)
                w.writeUInt8(table.kind.rawValue)
                w.writeVarint(UInt64(table.columns.count))
                for col in table.columns {
                    w.writeVarint(UInt64(col.colId))
                    w.writeString(col.name)
                }
            }

        case .subAck(let entries):
            w.writeVarint(UInt64(entries.count))
            for entry in entries {
                w.writeString(entry.scopeKey)
                w.writeUInt8(entry.status.rawValue)
                w.writeUInt64LE(entry.watermarkSeq)
                w.writeString(entry.errorMessage)
            }

        case .bootstrapBegin(let scopeKey, let watermarkSeq, let snapshotHLC, let estimatedRows):
            w.writeString(scopeKey)
            w.writeUInt64LE(watermarkSeq)
            w.writeUInt64LE(snapshotHLC.rawValue)
            w.writeVarint(estimatedRows)

        case .bootstrapChunk(let scopeKey, let chunkIndex, let instructions):
            w.writeString(scopeKey)
            w.writeVarint(chunkIndex)
            try encodeInstructionList(instructions, into: &w, isSubInstruction: false)

        case .bootstrapEnd(let scopeKey, let watermarkSeq):
            w.writeString(scopeKey)
            w.writeUInt64LE(watermarkSeq)

        case .streamTx(let scopeKey, let scopeSeq, let txHLC, let originActor, let instructions):
            w.writeString(scopeKey)
            w.writeUInt64LE(scopeSeq)
            w.writeUInt64LE(txHLC.rawValue)
            w.writeUInt32LE(originActor)
            try encodeInstructionList(instructions, into: &w, isSubInstruction: false)

        case .ack(let ackedTxId, let scopeKey, let scopeSeq, let serverHLC):
            w.writeUInt64LE(ackedTxId)
            w.writeString(scopeKey)
            w.writeUInt64LE(scopeSeq)
            w.writeUInt64LE(serverHLC.rawValue)

        case .nack(let txId, let scopeKey, let code, let message, let retryAfterMs):
            w.writeUInt64LE(txId)
            w.writeString(scopeKey)
            w.writeUInt8(code.rawValue)
            w.writeString(message)
            w.writeUInt32LE(retryAfterMs)

        case .scopeRevoked(let scopeKey, let reason, let message):
            w.writeString(scopeKey)
            w.writeUInt8(reason.rawValue)
            w.writeString(message)

        case .pong(let clientTimeMs, let serverTimeMs, let serverHLC):
            w.writeUInt64LE(clientTimeMs)
            w.writeUInt64LE(serverTimeMs)
            w.writeUInt64LE(serverHLC.rawValue)
        }
    }

    private func decodePayload(opcode: WireV2Opcode, from r: inout ByteReader) throws -> WireV2Payload {
        switch opcode {
        case .hello:
            let rawAuth = try r.readUInt8()
            guard let authMode = WireV2AuthMode(rawValue: rawAuth) else {
                throw WireV2Error.unknownAuthMode(rawAuth)
            }
            let token = try r.readString()
            let clientId = try r.readString()
            let actorHash = try r.readUInt32LE()
            let schemaDigest = try r.readBytes()
            let clientHLC = HLC(rawValue: try r.readUInt64LE())
            let capFlags = WireV2Capabilities(rawValue: try r.readVarint())
            let clientVer = try r.readString()
            return .hello(
                authMode: authMode,
                token: token,
                clientId: clientId,
                actorHash: actorHash,
                schemaDigest: schemaDigest,
                clientHLC: clientHLC,
                capabilities: capFlags,
                clientVersion: clientVer
            )

        case .authRefresh:
            let rawAuth = try r.readUInt8()
            guard let authMode = WireV2AuthMode(rawValue: rawAuth) else {
                throw WireV2Error.unknownAuthMode(rawAuth)
            }
            return .authRefresh(authMode: authMode, token: try r.readString())

        case .subscribe:
            let count = try r.readCount(minElementBytes: 9)
            var scopes: [WireV2ScopeCursor] = []
            scopes.reserveCapacity(count)
            for _ in 0..<count {
                let key = try r.readString()
                let seq = try r.readUInt64LE()
                scopes.append(WireV2ScopeCursor(scopeKey: key, clientSeq: seq))
            }
            return .subscribe(scopes: scopes)

        case .unsubscribe:
            let count = try r.readCount(minElementBytes: 1)
            var keys: [String] = []
            keys.reserveCapacity(count)
            for _ in 0..<count {
                keys.append(try r.readString())
            }
            return .unsubscribe(scopeKeys: keys)

        case .uploadTx:
            let txId = try r.readUInt64LE()
            let scopeKey = try r.readString()
            let txHLC = HLC(rawValue: try r.readUInt64LE())
            let originActor = try r.readUInt32LE()
            let instructions = try decodeInstructionList(from: &r, isSubInstruction: false)
            return .uploadTx(
                txId: txId,
                scopeKey: scopeKey,
                txHLC: txHLC,
                originActor: originActor,
                instructions: instructions
            )

        case .ping:
            return .ping(clientTimeMs: try r.readUInt64LE())

        case .ephemeralDelta:
            let scopeKey = try r.readString()
            let streamId = try r.readUUID()
            let seq = try r.readUInt64LE()
            let payload = try r.readBytes()
            return .ephemeralDelta(scopeKey: scopeKey, streamId: streamId, seq: seq, payload: payload)

        case .helloAck:
            let serverHLC = HLC(rawValue: try r.readUInt64LE())
            let serverActorHash = try r.readUInt32LE()
            let negFlags = WireV2Capabilities(rawValue: try r.readVarint())
            let maxFrameBytes = try r.readVarint()
            let tableCount = try r.readCount(minElementBytes: 4)
            var tables: [WireV2InternTableEntry] = []
            tables.reserveCapacity(tableCount)
            for _ in 0..<tableCount {
                let tableId = try r.readVarintUInt32()
                let tableName = try r.readString()
                let rawKind = try r.readUInt8()
                guard let kind = WireV2TableKind(rawValue: rawKind) else {
                    throw WireV2Error.unknownTableKind(rawKind)
                }
                let colCount = try r.readCount(minElementBytes: 2)
                var cols: [WireV2InternColumnEntry] = []
                cols.reserveCapacity(colCount)
                for _ in 0..<colCount {
                    let colId = try r.readVarintUInt32()
                    let colName = try r.readString()
                    cols.append(WireV2InternColumnEntry(colId: colId, name: colName))
                }
                tables.append(WireV2InternTableEntry(tableId: tableId, tableName: tableName, kind: kind, columns: cols))
            }
            return .helloAck(
                serverHLC: serverHLC,
                serverActorHash: serverActorHash,
                negotiatedFlags: negFlags,
                maxFrameBytes: maxFrameBytes,
                internTable: WireV2InternTable(tables: tables)
            )

        case .subAck:
            let count = try r.readCount(minElementBytes: 11)
            var entries: [WireV2SubAckEntry] = []
            entries.reserveCapacity(count)
            for _ in 0..<count {
                let scopeKey = try r.readString()
                let rawStatus = try r.readUInt8()
                guard let status = WireV2SubAckStatus(rawValue: rawStatus) else {
                    throw WireV2Error.unknownSubAckStatus(rawStatus)
                }
                let watermark = try r.readUInt64LE()
                let errorMsg = try r.readString()
                entries.append(
                    WireV2SubAckEntry(
                        scopeKey: scopeKey,
                        status: status,
                        watermarkSeq: watermark,
                        errorMessage: errorMsg
                    )
                )
            }
            return .subAck(entries: entries)

        case .bootstrapBegin:
            let scopeKey = try r.readString()
            let watermarkSeq = try r.readUInt64LE()
            let snapshotHLC = HLC(rawValue: try r.readUInt64LE())
            let estRows = try r.readVarint()
            return .bootstrapBegin(
                scopeKey: scopeKey,
                watermarkSeq: watermarkSeq,
                snapshotHLC: snapshotHLC,
                estimatedRows: estRows
            )

        case .bootstrapChunk:
            let scopeKey = try r.readString()
            let chunkIndex = try r.readVarint()
            let instructions = try decodeInstructionList(from: &r, isSubInstruction: false)
            return .bootstrapChunk(scopeKey: scopeKey, chunkIndex: chunkIndex, instructions: instructions)

        case .bootstrapEnd:
            let scopeKey = try r.readString()
            let watermarkSeq = try r.readUInt64LE()
            return .bootstrapEnd(scopeKey: scopeKey, watermarkSeq: watermarkSeq)

        case .streamTx:
            let scopeKey = try r.readString()
            let scopeSeq = try r.readUInt64LE()
            let txHLC = HLC(rawValue: try r.readUInt64LE())
            let originActor = try r.readUInt32LE()
            let instructions = try decodeInstructionList(from: &r, isSubInstruction: false)
            return .streamTx(
                scopeKey: scopeKey,
                scopeSeq: scopeSeq,
                txHLC: txHLC,
                originActor: originActor,
                instructions: instructions
            )

        case .ack:
            let ackedTxId = try r.readUInt64LE()
            let scopeKey = try r.readString()
            let scopeSeq = try r.readUInt64LE()
            let serverHLC = HLC(rawValue: try r.readUInt64LE())
            return .ack(ackedTxId: ackedTxId, scopeKey: scopeKey, scopeSeq: scopeSeq, serverHLC: serverHLC)

        case .nack:
            let txId = try r.readUInt64LE()
            let scopeKey = try r.readString()
            let rawCode = try r.readUInt8()
            guard let code = WireV2NackCode(rawValue: rawCode) else {
                throw WireV2Error.unknownNackCode(rawCode)
            }
            let msg = try r.readString()
            let retryAfterMs = try r.readUInt32LE()
            return .nack(txId: txId, scopeKey: scopeKey, code: code, message: msg, retryAfterMs: retryAfterMs)

        case .scopeRevoked:
            let scopeKey = try r.readString()
            let rawReason = try r.readUInt8()
            guard let reason = WireV2ScopeRevokedReason(rawValue: rawReason) else {
                throw WireV2Error.unknownScopeRevokedReason(rawReason)
            }
            let msg = try r.readString()
            return .scopeRevoked(scopeKey: scopeKey, reason: reason, message: msg)

        case .pong:
            let clientTimeMs = try r.readUInt64LE()
            let serverTimeMs = try r.readUInt64LE()
            let serverHLC = HLC(rawValue: try r.readUInt64LE())
            return .pong(clientTimeMs: clientTimeMs, serverTimeMs: serverTimeMs, serverHLC: serverHLC)
        }
    }

    // MARK: - Instruction Encoding / Decoding

    private func encodeInstructionList(
        _ instructions: [WireV2Instruction],
        into w: inout ByteWriter,
        isSubInstruction: Bool
    ) throws {
        w.writeVarint(UInt64(instructions.count))
        for instr in instructions {
            try encodeInstruction(instr, into: &w, isSubInstruction: isSubInstruction)
        }
    }

    private func decodeInstructionList(
        from r: inout ByteReader,
        isSubInstruction: Bool
    ) throws -> [WireV2Instruction] {
        // Every instruction has at least tag(1) + tableId(1) + uuid(16) = 18 bytes.
        let count = try r.readCount(minElementBytes: 18)
        var out: [WireV2Instruction] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(try decodeInstruction(from: &r, isSubInstruction: isSubInstruction))
        }
        return out
    }

    private func encodeInstruction(
        _ instruction: WireV2Instruction,
        into w: inout ByteWriter,
        isSubInstruction: Bool
    ) throws {
        if isSubInstruction {
            switch instruction {
            case .setLink, .linkListInsert, .unionUpsert, .geoListReplace:
                break
            case .insertObject: throw WireV2Error.disallowedScopeEnterSubInstruction(0x10)
            case .updateColumns: throw WireV2Error.disallowedScopeEnterSubInstruction(0x11)
            case .eraseObject: throw WireV2Error.disallowedScopeEnterSubInstruction(0x12)
            case .linkListMove: throw WireV2Error.disallowedScopeEnterSubInstruction(0x15)
            case .linkListErase: throw WireV2Error.disallowedScopeEnterSubInstruction(0x16)
            case .scopeEnter: throw WireV2Error.disallowedScopeEnterSubInstruction(0x19)
            case .scopeExit: throw WireV2Error.disallowedScopeEnterSubInstruction(0x1A)
            case .assertCondition: throw WireV2Error.disallowedScopeEnterSubInstruction(0x1B)
            }
        }

        switch instruction {
        case .insertObject(let tableId, let globalId, let hlc, let actorHash, let columns):
            w.writeUInt8(0x10)
            w.writeVarint(UInt64(tableId))
            w.writeUUID(globalId)
            w.writeUInt64LE(hlc.rawValue)
            w.writeUInt32LE(actorHash)
            encodeColumnUpdates(columns, into: &w)

        case .updateColumns(let tableId, let globalId, let columns):
            w.writeUInt8(0x11)
            w.writeVarint(UInt64(tableId))
            w.writeUUID(globalId)
            encodeColumnUpdates(columns, into: &w)

        case .eraseObject(let tableId, let globalId, let deletedHLC, let actorHash):
            w.writeUInt8(0x12)
            w.writeVarint(UInt64(tableId))
            w.writeUUID(globalId)
            w.writeUInt64LE(deletedHLC.rawValue)
            w.writeUInt32LE(actorHash)

        case .setLink(let linkTableId, let lhs, let rhs, let rhsTypeId, let hlc, let actorHash):
            w.writeUInt8(0x13)
            w.writeVarint(UInt64(linkTableId))
            w.writeUUID(lhs)
            if let rhs {
                w.writeUInt8(1)
                w.writeUUID(rhs)
            } else {
                w.writeUInt8(0)
            }
            w.writeVarint(UInt64(rhsTypeId))
            w.writeUInt64LE(hlc.rawValue)
            w.writeUInt32LE(actorHash)

        case .linkListInsert(let linkTableId, let globalId, let lhs, let rhs, let rhsTypeId, let ord, let hlc, let actorHash):
            w.writeUInt8(0x14)
            w.writeVarint(UInt64(linkTableId))
            w.writeUUID(globalId)
            w.writeUUID(lhs)
            w.writeUUID(rhs)
            w.writeVarint(UInt64(rhsTypeId))
            w.writeString(ord)
            w.writeUInt64LE(hlc.rawValue)
            w.writeUInt32LE(actorHash)

        case .linkListMove(let linkTableId, let globalId, let lhs, let newOrd, let hlc, let actorHash):
            w.writeUInt8(0x15)
            w.writeVarint(UInt64(linkTableId))
            w.writeUUID(globalId)
            w.writeUUID(lhs)
            w.writeString(newOrd)
            w.writeUInt64LE(hlc.rawValue)
            w.writeUInt32LE(actorHash)

        case .linkListErase(let linkTableId, let globalId, let lhs, let deletedHLC, let actorHash):
            w.writeUInt8(0x16)
            w.writeVarint(UInt64(linkTableId))
            w.writeUUID(globalId)
            w.writeUUID(lhs)
            w.writeUInt64LE(deletedHLC.rawValue)
            w.writeUInt32LE(actorHash)

        case .unionUpsert(let unionTableId, let globalId, let caseTag, let hlc, let actorHash, let columns):
            w.writeUInt8(0x17)
            w.writeVarint(UInt64(unionTableId))
            w.writeUUID(globalId)
            w.writeString(caseTag)
            w.writeUInt64LE(hlc.rawValue)
            w.writeUInt32LE(actorHash)
            encodeColumnUpdates(columns, into: &w)

        case .geoListReplace(let geoTableId, let parentId, let hlc, let actorHash, let boxes):
            w.writeUInt8(0x18)
            w.writeVarint(UInt64(geoTableId))
            w.writeUUID(parentId)
            w.writeUInt64LE(hlc.rawValue)
            w.writeUInt32LE(actorHash)
            w.writeVarint(UInt64(boxes.count))
            for box in boxes {
                w.writeDoubleLE(box.minLat)
                w.writeDoubleLE(box.maxLat)
                w.writeDoubleLE(box.minLon)
                w.writeDoubleLE(box.maxLon)
            }

        case .scopeEnter(let tableId, let globalId, let fromScope, let enterHLC, let actorHash, let columns, let subInstructions):
            w.writeUInt8(0x19)
            w.writeVarint(UInt64(tableId))
            w.writeUUID(globalId)
            w.writeString(fromScope)
            w.writeUInt64LE(enterHLC.rawValue)
            w.writeUInt32LE(actorHash)
            encodeColumnUpdates(columns, into: &w)
            try encodeInstructionList(subInstructions, into: &w, isSubInstruction: true)

        case .scopeExit(let tableId, let globalId, let toScope, let exitHLC, let actorHash):
            w.writeUInt8(0x1A)
            w.writeVarint(UInt64(tableId))
            w.writeUUID(globalId)
            w.writeString(toScope)
            w.writeUInt64LE(exitHLC.rawValue)
            w.writeUInt32LE(actorHash)

        case .assertCondition(let tableId, let globalId, let colId, let expectedValue):
            w.writeUInt8(0x1B)
            w.writeVarint(UInt64(tableId))
            w.writeUUID(globalId)
            w.writeVarint(UInt64(colId))
            encodeValue(expectedValue, into: &w)
        }
    }

    private func decodeInstruction(
        from r: inout ByteReader,
        isSubInstruction: Bool
    ) throws -> WireV2Instruction {
        let tag = try r.readUInt8()
        if isSubInstruction {
            switch tag {
            case 0x13, 0x14, 0x17, 0x18:
                break
            default:
                throw WireV2Error.disallowedScopeEnterSubInstruction(tag)
            }
        }

        switch tag {
        case 0x10:
            let tableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            let cols = try decodeColumnUpdates(from: &r)
            return .insertObject(tableId: tableId, globalId: globalId, hlc: hlc, actorHash: actorHash, columns: cols)

        case 0x11:
            let tableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let cols = try decodeColumnUpdates(from: &r)
            return .updateColumns(tableId: tableId, globalId: globalId, columns: cols)

        case 0x12:
            let tableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let deletedHLC = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            return .eraseObject(tableId: tableId, globalId: globalId, deletedHLC: deletedHLC, actorHash: actorHash)

        case 0x13:
            let linkTableId = try r.readVarintUInt32()
            let lhs = try r.readUUID()
            let hasRhs = try r.readUInt8()
            let rhs: UUID?
            if hasRhs == 0 {
                rhs = nil
            } else if hasRhs == 1 {
                rhs = try r.readUUID()
            } else {
                throw WireV2Error.invalidBooleanFlag(hasRhs)
            }
            let rhsTypeId = try r.readVarintUInt32()
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            return .setLink(
                linkTableId: linkTableId,
                lhs: lhs,
                rhs: rhs,
                rhsTypeId: rhsTypeId,
                hlc: hlc,
                actorHash: actorHash
            )

        case 0x14:
            let linkTableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let lhs = try r.readUUID()
            let rhs = try r.readUUID()
            let rhsTypeId = try r.readVarintUInt32()
            let ord = try r.readString()
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            return .linkListInsert(
                linkTableId: linkTableId,
                globalId: globalId,
                lhs: lhs,
                rhs: rhs,
                rhsTypeId: rhsTypeId,
                ord: ord,
                hlc: hlc,
                actorHash: actorHash
            )

        case 0x15:
            let linkTableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let lhs = try r.readUUID()
            let newOrd = try r.readString()
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            return .linkListMove(
                linkTableId: linkTableId,
                globalId: globalId,
                lhs: lhs,
                newOrd: newOrd,
                hlc: hlc,
                actorHash: actorHash
            )

        case 0x16:
            let linkTableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let lhs = try r.readUUID()
            let deletedHLC = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            return .linkListErase(
                linkTableId: linkTableId,
                globalId: globalId,
                lhs: lhs,
                deletedHLC: deletedHLC,
                actorHash: actorHash
            )

        case 0x17:
            let unionTableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let caseTag = try r.readString()
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            let cols = try decodeColumnUpdates(from: &r)
            return .unionUpsert(
                unionTableId: unionTableId,
                globalId: globalId,
                caseTag: caseTag,
                hlc: hlc,
                actorHash: actorHash,
                columns: cols
            )

        case 0x18:
            let geoTableId = try r.readVarintUInt32()
            let parentId = try r.readUUID()
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            let count = try r.readCount(minElementBytes: 32)
            var boxes: [GeoBoundsValue] = []
            boxes.reserveCapacity(count)
            for _ in 0..<count {
                let minLat = try r.readDoubleLE()
                let maxLat = try r.readDoubleLE()
                let minLon = try r.readDoubleLE()
                let maxLon = try r.readDoubleLE()
                boxes.append(GeoBoundsValue(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon))
            }
            return .geoListReplace(geoTableId: geoTableId, parentId: parentId, hlc: hlc, actorHash: actorHash, boxes: boxes)

        case 0x19:
            let tableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let fromScope = try r.readString()
            let enterHLC = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            let cols = try decodeColumnUpdates(from: &r)
            let subInstrs = try decodeInstructionList(from: &r, isSubInstruction: true)
            return .scopeEnter(
                tableId: tableId,
                globalId: globalId,
                fromScope: fromScope,
                enterHLC: enterHLC,
                actorHash: actorHash,
                columns: cols,
                subInstructions: subInstrs
            )

        case 0x1A:
            let tableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let toScope = try r.readString()
            let exitHLC = HLC(rawValue: try r.readUInt64LE())
            let actorHash = try r.readUInt32LE()
            return .scopeExit(tableId: tableId, globalId: globalId, toScope: toScope, exitHLC: exitHLC, actorHash: actorHash)

        case 0x1B:
            let tableId = try r.readVarintUInt32()
            let globalId = try r.readUUID()
            let colId = try r.readVarintUInt32()
            let expectedValue = try decodeValue(from: &r)
            return .assertCondition(tableId: tableId, globalId: globalId, colId: colId, expectedValue: expectedValue)

        default:
            throw WireV2Error.unknownInstructionTag(tag)
        }
    }

    private func encodeColumnUpdates(_ columns: [WireV2ColumnUpdate], into w: inout ByteWriter) {
        w.writeVarint(UInt64(columns.count))
        for col in columns {
            w.writeVarint(UInt64(col.colId))
            encodeValue(col.value, into: &w)
            w.writeUInt64LE(col.colHLC.rawValue)
            w.writeUInt32LE(col.actorHash)
        }
    }

    private func decodeColumnUpdates(from r: inout ByteReader) throws -> [WireV2ColumnUpdate] {
        // Each col_mut has col_id(>=1) + tag(1) + hlc(8) + actor(4) = 14 bytes minimum.
        let count = try r.readCount(minElementBytes: 14)
        var out: [WireV2ColumnUpdate] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            let colId = try r.readVarintUInt32()
            let val = try decodeValue(from: &r)
            let hlc = HLC(rawValue: try r.readUInt64LE())
            let actor = try r.readUInt32LE()
            out.append(WireV2ColumnUpdate(colId: colId, value: val, colHLC: hlc, actorHash: actor))
        }
        return out
    }

    private func encodeValue(_ value: WireV2Value, into w: inout ByteWriter) {
        switch value {
        case .null:
            w.writeUInt8(0x00)
        case .int64(let v):
            w.writeUInt8(0x01)
            w.writeUInt64LE(UInt64(bitPattern: v))
        case .double(let d):
            w.writeUInt8(0x02)
            w.writeDoubleLE(d)
        case .string(let s):
            w.writeUInt8(0x03)
            w.writeString(s)
        case .bytes(let data):
            w.writeUInt8(0x04)
            w.writeBytes(data)
        case .uuid(let u):
            w.writeUInt8(0x05)
            w.writeUUID(u)
        case .float32Vector(let vec):
            w.writeUInt8(0x06)
            w.writeVarint(UInt64(vec.count))
            for f in vec {
                w.writeUInt32LE(f.bitPattern)
            }
        case .timestamp(let ts):
            w.writeUInt8(0x07)
            w.writeDoubleLE(ts)
        case .geoBounds(let b):
            w.writeUInt8(0x08)
            w.writeDoubleLE(b.minLat)
            w.writeDoubleLE(b.maxLat)
            w.writeDoubleLE(b.minLon)
            w.writeDoubleLE(b.maxLon)
        }
    }

    private func decodeValue(from r: inout ByteReader) throws -> WireV2Value {
        let tag = try r.readUInt8()
        switch tag {
        case 0x00:
            return .null
        case 0x01:
            return .int64(Int64(bitPattern: try r.readUInt64LE()))
        case 0x02:
            return .double(try r.readDoubleLE())
        case 0x03:
            return .string(try r.readString())
        case 0x04:
            return .bytes(try r.readBytes())
        case 0x05:
            return .uuid(try r.readUUID())
        case 0x06:
            let count = try r.readCount(minElementBytes: 4)
            var vec: [Float] = []
            vec.reserveCapacity(count)
            for _ in 0..<count {
                vec.append(Float(bitPattern: try r.readUInt32LE()))
            }
            return .float32Vector(vec)
        case 0x07:
            return .timestamp(try r.readDoubleLE())
        case 0x08:
            let minLat = try r.readDoubleLE()
            let maxLat = try r.readDoubleLE()
            let minLon = try r.readDoubleLE()
            let maxLon = try r.readDoubleLE()
            return .geoBounds(GeoBoundsValue(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon))
        default:
            throw WireV2Error.unknownValueTag(tag)
        }
    }
}

// MARK: - Low-level Canonical LEB128 + Little-Endian Primitives

private struct ByteWriter {
    var data = Data()

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt64LE(_ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    mutating func writeDoubleLE(_ value: Double) {
        writeUInt64LE(value.bitPattern)
    }

    mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    mutating func writeBytes(_ bytes: Data) {
        writeVarint(UInt64(bytes.count))
        data.append(bytes)
    }

    mutating func writeString(_ string: String) {
        let utf8 = Data(string.utf8)
        writeVarint(UInt64(utf8.count))
        data.append(utf8)
    }

    mutating func writeUUID(_ uuid: UUID) {
        var bytes = uuid.uuid
        withUnsafeBytes(of: &bytes) { data.append(contentsOf: $0) }
    }
}

private struct ByteReader {
    let bytes: [UInt8]
    var offset: Int = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    var remaining: Int {
        bytes.count - offset
    }

    mutating func readUInt8() throws -> UInt8 {
        guard offset < bytes.count else { throw WireV2Error.truncatedInput }
        let b = bytes[offset]
        offset += 1
        return b
    }

    mutating func readUInt32LE() throws -> UInt32 {
        guard remaining >= 4 else { throw WireV2Error.truncatedInput }
        let v = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        offset += 4
        return v
    }

    mutating func readUInt64LE() throws -> UInt64 {
        guard remaining >= 8 else { throw WireV2Error.truncatedInput }
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(bytes[offset + i]) << (UInt64(i) * 8)
        }
        offset += 8
        return v
    }

    mutating func readDoubleLE() throws -> Double {
        Double(bitPattern: try readUInt64LE())
    }

    /// Canonical unsigned LEB128 decoder (max 10 bytes, rejects trailing 0x00 non-canonical encodings).
    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var byteCount = 0
        while true {
            let byte = try readUInt8()
            byteCount += 1
            if byteCount > 10 {
                throw WireV2Error.varintOverflow
            }
            if shift == 63 && (byte & 0xFE) != 0 {
                throw WireV2Error.varintOverflow
            }
            if (byte & 0x80) == 0 {
                if byteCount > 1 && byte == 0x00 {
                    throw WireV2Error.nonCanonicalVarint
                }
                result |= UInt64(byte) << shift
                return result
            }
            result |= UInt64(byte & 0x7F) << shift
            shift += 7
        }
    }

    mutating func readVarintUInt32() throws -> UInt32 {
        let v = try readVarint()
        guard v <= UInt64(UInt32.max) else { throw WireV2Error.varintOverflow }
        return UInt32(v)
    }

    mutating func readCount(minElementBytes: Int = 1) throws -> Int {
        let v = try readVarint()
        let maxPossible = UInt64(remaining / max(1, minElementBytes))
        guard v <= maxPossible else { throw WireV2Error.truncatedInput }
        return Int(v)
    }

    mutating func readBytes() throws -> Data {
        let len = try readCount(minElementBytes: 1)
        let slice = bytes[offset..<(offset + len)]
        offset += len
        return Data(slice)
    }

    mutating func readString() throws -> String {
        let raw = try readBytes()
        guard let s = String(data: raw, encoding: .utf8) else {
            throw WireV2Error.invalidUTF8
        }
        return s
    }

    mutating func readUUID() throws -> UUID {
        guard remaining >= 16 else { throw WireV2Error.truncatedInput }
        let u: uuid_t = (
            bytes[offset + 0], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3],
            bytes[offset + 4], bytes[offset + 5], bytes[offset + 6], bytes[offset + 7],
            bytes[offset + 8], bytes[offset + 9], bytes[offset + 10], bytes[offset + 11],
            bytes[offset + 12], bytes[offset + 13], bytes[offset + 14], bytes[offset + 15]
        )
        offset += 16
        return UUID(uuid: u)
    }
}
