import Foundation

/// Composite key identifying one multi-tenant scope partition.
public struct TenantScopeKey: Sendable, Hashable, CustomStringConvertible {
    public let tenantId: UUID
    public let scopeKey: String

    public init(tenantId: UUID, scopeKey: String) {
        self.tenantId = tenantId
        self.scopeKey = scopeKey
    }

    public var description: String {
        "\(tenantId.uuidString.lowercased())::\(scopeKey)"
    }
}

/// One persisted transaction entry in `lattice_changelog`.
public struct ScopeChangelogEntry: Sendable, Hashable {
    public let tenantId: UUID
    public let scopeKey: String
    public let scopeSeq: Int64
    public let txHLC: HLC
    public let originActor: UInt32
    public let movedFromScope: String?
    public let instructionBytes: Data
    public let createdAt: Date?

    public init(
        tenantId: UUID,
        scopeKey: String,
        scopeSeq: Int64,
        txHLC: HLC,
        originActor: UInt32,
        movedFromScope: String? = nil,
        instructionBytes: Data,
        createdAt: Date? = nil
    ) {
        self.tenantId = tenantId
        self.scopeKey = scopeKey
        self.scopeSeq = scopeSeq
        self.txHLC = txHLC
        self.originActor = originActor
        self.movedFromScope = movedFromScope
        self.instructionBytes = instructionBytes
        self.createdAt = createdAt
    }

    public func decodeInstructions(using codec: WireV2Codec = WireV2Codec()) throws -> [WireV2Instruction] {
        try codec.decodeInstructions(instructionBytes)
    }
}

public struct SyncV2SubscribeRequest: Sendable, Hashable {
    public let tenantId: UUID
    public let scopeKey: String
    public let clientSeq: Int64

    public init(tenantId: UUID, scopeKey: String, clientSeq: Int64) {
        self.tenantId = tenantId
        self.scopeKey = scopeKey
        self.clientSeq = clientSeq
    }
}

public struct SyncV2BootstrapSnapshot: Sendable, Hashable {
    public let scopeKey: String
    public let watermarkSeq: Int64
    public let snapshotHLC: HLC
    public let estimatedRows: UInt64
    public let chunks: [[WireV2Instruction]]

    public init(
        scopeKey: String,
        watermarkSeq: Int64,
        snapshotHLC: HLC = .zero,
        estimatedRows: UInt64,
        chunks: [[WireV2Instruction]]
    ) {
        self.scopeKey = scopeKey
        self.watermarkSeq = watermarkSeq
        self.snapshotHLC = snapshotHLC
        self.estimatedRows = estimatedRows
        self.chunks = chunks
    }

    /// Converts the snapshot into the exact `BOOTSTRAP_BEGIN -> BOOTSTRAP_CHUNK* -> BOOTSTRAP_END` frame sequence.
    public func toFrames(requestId: UInt8 = 0) -> [WireV2Frame] {
        var frames: [WireV2Frame] = [
            WireV2Frame(
                requestId: requestId,
                payload: .bootstrapBegin(
                    scopeKey: scopeKey,
                    watermarkSeq: UInt64(max(0, watermarkSeq)),
                    snapshotHLC: snapshotHLC,
                    estimatedRows: estimatedRows
                )
            )
        ]
        for (idx, chunk) in chunks.enumerated() {
            frames.append(
                WireV2Frame(
                    requestId: requestId,
                    payload: .bootstrapChunk(
                        scopeKey: scopeKey,
                        chunkIndex: UInt64(idx),
                        instructions: chunk
                    )
                )
            )
        }
        frames.append(
            WireV2Frame(
                requestId: requestId,
                payload: .bootstrapEnd(
                    scopeKey: scopeKey,
                    watermarkSeq: UInt64(max(0, watermarkSeq))
                )
            )
        )
        return frames
    }
}

/// Result of the **3-Branch Catch-Up Gate** for a `SUBSCRIBE(scope, client_seq)` request.
public enum CatchUpDecision: Sendable, Hashable {
    /// Branch 1: `client_seq == head_seq` (`client_seq > 0`) — scope is current;
    /// immediately emit `SUB_ACK(STREAM, head_seq)` transferring `0` bytes even if
    /// all older `lattice_changelog` partitions/rows have been pruned.
    case streamCurrent(watermarkSeq: Int64)

    /// Branch 2: Contiguous changelog catch-up (`first_retained == client_seq + 1` with no gaps
    /// through `head_seq`) — emit `SUB_ACK(STREAM, client_seq)` followed by `STREAM_TX` frames.
    case incrementalCatchUp(watermarkSeq: Int64, entries: [ScopeChangelogEntry])

    /// Branch 3: `client_seq == 0`, `client_seq > head_seq`, or pruned changelog gap —
    /// consistent snapshot streamed as `BOOTSTRAP_BEGIN..END`.
    case snapshotBootstrap(SyncV2BootstrapSnapshot)
}

/// Pure state-machine classifier for the 3-Branch Catch-Up Gate.
/// Shared across `SQLiteSyncV2Backend`, `PostgresSyncV2Backend`, and unit tests.
public enum CatchUpBranch: Sendable, Equatable {
    case streamCurrent(watermarkSeq: Int64)
    case incrementalStream(startSeq: Int64, endSeq: Int64)
    case bootstrapRequired(watermarkSeq: Int64)
}

public enum CatchUpGateEvaluator {
    /// Classifies a subscription request against the authoritative `headSeq` and retained
    /// changelog sequence numbers strictly greater than `clientSeq`.
    public static func classify(
        clientSeq: Int64,
        headSeq: Int64,
        retainedSeqsAfterClient: [Int64]
    ) -> CatchUpBranch {
        // Branch 1: quiet scope is already caught up — never requires changelog rows.
        if clientSeq > 0 && clientSeq == headSeq {
            return .streamCurrent(watermarkSeq: headSeq)
        }
        // Branch 3: cold/unbootstrapped client (`client_seq == 0`) or rewound/ahead client (`client_seq > head_seq`).
        if clientSeq <= 0 || clientSeq > headSeq {
            return .bootstrapRequired(watermarkSeq: headSeq)
        }
        // Branch 2 requires contiguous retained entries starting at `clientSeq + 1` through `headSeq`.
        guard let first = retainedSeqsAfterClient.first,
              let last = retainedSeqsAfterClient.last,
              first == clientSeq + 1,
              last >= headSeq
        else {
            return .bootstrapRequired(watermarkSeq: headSeq)
        }
        // Verify zero internal gaps (e.g. from partially dropped partitions/rows).
        var expected = first
        for seq in retainedSeqsAfterClient {
            if seq != expected {
                return .bootstrapRequired(watermarkSeq: headSeq)
            }
            expected += 1
        }
        return .incrementalStream(startSeq: first, endSeq: last)
    }
}

public struct SyncV2UploadRequest: Sendable, Hashable {
    public let tenantId: UUID
    public let txId: UInt64
    public let scopeKey: String
    public let txHLC: HLC
    public let originActor: UInt32
    public let instructions: [WireV2Instruction]

    public init(
        tenantId: UUID,
        txId: UInt64,
        scopeKey: String,
        txHLC: HLC,
        originActor: UInt32,
        instructions: [WireV2Instruction]
    ) {
        self.tenantId = tenantId
        self.txId = txId
        self.scopeKey = scopeKey
        self.txHLC = txHLC
        self.originActor = originActor
        self.instructions = instructions
    }
}

public enum SyncV2UploadResult: Sendable, Hashable {
    case ack(
        txId: UInt64,
        scopeSeq: Int64,
        serverHLC: HLC,
        secondaryScopeSeqs: [String: Int64] = [:]
    )
    case nack(
        txId: UInt64,
        code: WireV2NackCode,
        reason: String
    )
}

public enum ScopeStreamEvent: Sendable, Hashable {
    case transaction(ScopeChangelogEntry)
    case ephemeralDelta(scopeKey: String, streamId: UUID, seq: UInt64, payload: Data)
    case scopeRevoked(scopeKey: String, reason: String)
}
