import Foundation
import NIOConcurrencyHelpers

/// Packed 64-bit Hybrid Logical Clock matching LatticeCore Sync v2 (`hlc.hpp`) and `LatticePostgres`:
/// `(unix_ms_47b << 16) | logical_16b`.
///
/// Physical milliseconds are clamped below `2^47` (valid until year 6431 CE) so bit 63 is
/// always 0, guaranteeing identical ordering between unsigned `UInt64` and SQL signed `BIGINT`/`INTEGER`.
public struct HLC: RawRepresentable, Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let rawValue: UInt64

    /// Maximum physical millisecond value that keeps bit 63 clear for signed SQL ordering.
    public static let maxPhysicalMs: UInt64 = (1 << 47) - 1

    public static let zero = HLC(rawValue: 0)

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(physicalMs: UInt64, logical: UInt16 = 0) {
        let clampedMs = min(physicalMs, Self.maxPhysicalMs)
        self.rawValue = (clampedMs << 16) | UInt64(logical)
    }

    public init(signedInt64: Int64) {
        self.rawValue = UInt64(bitPattern: signedInt64)
    }

    /// Unmasked upper 48 bits (`rawValue >> 16`) so bit-63-corrupted inputs trigger future-drift clamping.
    public var physicalMs: UInt64 {
        rawValue >> 16
    }

    public var logical: UInt16 {
        UInt16(rawValue & 0xFFFF)
    }

    public var signedInt64: Int64 {
        Int64(bitPattern: rawValue)
    }

    /// True if bit 63 is set (invalid for signed 64-bit SQL `BIGINT`/`INTEGER` parity).
    public var hasHighBitSet: Bool {
        (rawValue & (UInt64(1) << 63)) != 0
    }

    public static func < (lhs: HLC, rhs: HLC) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        "HLC(\(physicalMs):\(logical))"
    }
}

/// Totally-ordered LWW timestamp pairing a 64-bit `HLC` with a 32-bit deterministic actor tie-breaker.
public struct HLCStamp: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let hlc: HLC
    public let actorHash: UInt32

    public static let zero = HLCStamp(hlc: .zero, actorHash: 0)

    public init(hlc: HLC, actorHash: UInt32) {
        self.hlc = hlc
        self.actorHash = actorHash
    }

    public static func < (lhs: HLCStamp, rhs: HLCStamp) -> Bool {
        if lhs.hlc != rhs.hlc {
            return lhs.hlc < rhs.hlc
        }
        return lhs.actorHash < rhs.actorHash
    }

    public var description: String {
        "HLCStamp(\(hlc.physicalMs):\(hlc.logical)#\(String(format: "%08x", actorHash)))"
    }
}

public enum HLCError: Error, Sendable, Equatable, CustomStringConvertible {
    case clockSkewExceeded(remoteMs: UInt64, localMs: UInt64, maxDriftMs: UInt64)
    case invalidHighBitSet(rawValue: UInt64)
    case invalidColumnHLCBufferLength(Int)

    public var description: String {
        switch self {
        case .clockSkewExceeded(let remoteMs, let localMs, let maxDriftMs):
            return "Remote HLC physical time \(remoteMs)ms exceeds local time \(localMs)ms by more than \(maxDriftMs)ms"
        case .invalidHighBitSet(let rawValue):
            return "Remote HLC rawValue 0x\(String(rawValue, radix: 16)) has bit 63 set (must be < 2^63 for signed SQL parity)"
        case .invalidColumnHLCBufferLength(let length):
            return "Invalid _col_hlcs buffer length \(length): must be a multiple of \(ColumnHLCVector.slotByteWidth)"
        }
    }
}

public enum ClockSkewPolicy: Sendable, Equatable {
    /// Rejects uploads whose `txHLC` exceeds `serverNowMs + maxFutureDriftMs` with `NACK(.policy)`.
    case reject
    /// Clamps server clock observation without rejecting the upload.
    case clamp
}

/// Thread-safe monotonic Hybrid Logical Clock with `+300_000 ms` default future drift clamp.
public final class HLCClock: Sendable {
    public static let defaultMaxFutureDriftMs: UInt64 = 300_000

    public let actorHash: UInt32
    public let maxFutureDriftMs: UInt64

    private struct State: Sendable {
        var lastPhysicalMs: UInt64 = 0
        var lastLogical: UInt16 = 0
    }

    private let state: NIOLockedValueBox<State>
    private let wallClockMs: @Sendable () -> UInt64

    public init(
        actorHash: UInt32,
        maxFutureDriftMs: UInt64 = HLCClock.defaultMaxFutureDriftMs,
        wallClockMs: @escaping @Sendable () -> UInt64 = HLCClock.systemUnixMs
    ) {
        self.actorHash = actorHash
        self.maxFutureDriftMs = maxFutureDriftMs
        self.state = NIOLockedValueBox(State())
        self.wallClockMs = wallClockMs
    }

    public convenience init(
        actorId: String,
        maxFutureDriftMs: UInt64 = HLCClock.defaultMaxFutureDriftMs,
        wallClockMs: @escaping @Sendable () -> UInt64 = HLCClock.systemUnixMs
    ) {
        self.init(
            actorHash: Self.actorHash(for: actorId),
            maxFutureDriftMs: maxFutureDriftMs,
            wallClockMs: wallClockMs
        )
    }

    public static func systemUnixMs() -> UInt64 {
        let ms = Date().timeIntervalSince1970 * 1000.0
        guard ms > 0 else { return 0 }
        return min(UInt64(ms), HLC.maxPhysicalMs)
    }

    /// Deterministic FNV-1a 32-bit hash for actor identifiers.
    public static func actorHash(for identifier: String) -> UInt32 {
        var hash: UInt32 = 0x811c_9dc5
        for byte in identifier.utf8 {
            hash ^= UInt32(byte)
            hash &*= 0x0100_0193
        }
        return hash
    }

    public var current: HLC {
        state.withLockedValue { s in
            HLC(physicalMs: s.lastPhysicalMs, logical: s.lastLogical)
        }
    }

    /// Generates the next strictly monotonic local HLC timestamp.
    public func tickLocal(nowMs: UInt64? = nil) -> HLC {
        let now = min(nowMs ?? wallClockMs(), HLC.maxPhysicalMs)
        return state.withLockedValue { s in
            if now > s.lastPhysicalMs {
                s.lastPhysicalMs = now
                s.lastLogical = 0
            } else if s.lastLogical == UInt16.max {
                s.lastPhysicalMs = min(s.lastPhysicalMs + 1, HLC.maxPhysicalMs)
                s.lastLogical = 0
            } else {
                s.lastLogical &+= 1
            }
            return HLC(physicalMs: s.lastPhysicalMs, logical: s.lastLogical)
        }
    }

    /// Validates a remote HLC against bit-63 and future-drift limits without advancing local clock state.
    public func validateRemote(
        _ remote: HLC,
        nowMs: UInt64? = nil,
        rejectOnExcessDrift: Bool = true
    ) throws {
        if remote.hasHighBitSet {
            throw HLCError.invalidHighBitSet(rawValue: remote.rawValue)
        }
        if rejectOnExcessDrift {
            let now = min(nowMs ?? wallClockMs(), HLC.maxPhysicalMs)
            let maxAllowedMs = min(now &+ maxFutureDriftMs, HLC.maxPhysicalMs)
            if remote.physicalMs > maxAllowedMs {
                throw HLCError.clockSkewExceeded(
                    remoteMs: remote.physicalMs,
                    localMs: now,
                    maxDriftMs: maxFutureDriftMs
                )
            }
        }
    }

    /// Advances the local clock after observing a remote HLC, enforcing bit-63 and future-drift limits.
    @discardableResult
    public func observeRemote(
        _ remote: HLC,
        nowMs: UInt64? = nil,
        rejectOnExcessDrift: Bool = false
    ) throws -> HLC {
        if remote.hasHighBitSet {
            throw HLCError.invalidHighBitSet(rawValue: remote.rawValue)
        }
        let now = min(nowMs ?? wallClockMs(), HLC.maxPhysicalMs)
        let maxAllowedMs = min(now &+ maxFutureDriftMs, HLC.maxPhysicalMs)

        let effectiveRemoteMs: UInt64
        let effectiveRemoteLogical: UInt16
        if remote.physicalMs > maxAllowedMs {
            if rejectOnExcessDrift {
                throw HLCError.clockSkewExceeded(
                    remoteMs: remote.physicalMs,
                    localMs: now,
                    maxDriftMs: maxFutureDriftMs
                )
            }
            effectiveRemoteMs = maxAllowedMs
            effectiveRemoteLogical = 0
        } else {
            effectiveRemoteMs = remote.physicalMs
            effectiveRemoteLogical = remote.logical
        }

        return state.withLockedValue { s in
            let maxPhysical = max(now, max(s.lastPhysicalMs, effectiveRemoteMs))
            if maxPhysical == s.lastPhysicalMs && maxPhysical == effectiveRemoteMs {
                let nextLogical = max(s.lastLogical, effectiveRemoteLogical)
                if nextLogical == UInt16.max {
                    s.lastPhysicalMs = min(maxPhysical + 1, HLC.maxPhysicalMs)
                    s.lastLogical = 0
                } else {
                    s.lastPhysicalMs = maxPhysical
                    s.lastLogical = nextLogical + 1
                }
            } else if maxPhysical == s.lastPhysicalMs {
                if s.lastLogical == UInt16.max {
                    s.lastPhysicalMs = min(maxPhysical + 1, HLC.maxPhysicalMs)
                    s.lastLogical = 0
                } else {
                    s.lastLogical &+= 1
                }
            } else if maxPhysical == effectiveRemoteMs {
                if effectiveRemoteLogical == UInt16.max {
                    s.lastPhysicalMs = min(maxPhysical + 1, HLC.maxPhysicalMs)
                    s.lastLogical = 0
                } else {
                    s.lastPhysicalMs = maxPhysical
                    s.lastLogical = effectiveRemoteLogical + 1
                }
            } else {
                s.lastPhysicalMs = maxPhysical
                s.lastLogical = 0
            }
            return HLC(physicalMs: s.lastPhysicalMs, logical: s.lastLogical)
        }
    }
}

/// Fixed-width binary vector stored in `_col_hlcs` (`BYTEA` in Postgres, `BLOB` in SQLite).
///
/// Each column slot `i` occupies exactly 12 bytes in big-endian network order:
/// - Bytes `[0..<8]`: signed 64-bit `hlc` (`HLC.rawValue`)
/// - Bytes `[8..<12]`: unsigned 32-bit `actorHash`
///
/// Slot `0` is ALWAYS reserved for the system `scope_key` column; user model columns use
/// slots `1...N`. Matches `LatticePostgres` SQL helpers byte-for-byte.
public struct ColumnHLCVector: Sendable, Equatable {
    public static let slotByteWidth = 12

    public private(set) var slots: [HLCStamp]

    public init(slotCount: Int = 0) {
        self.slots = Array(repeating: .zero, count: max(0, slotCount))
    }

    public init(slots: [HLCStamp]) {
        self.slots = slots
    }

    public init(bytes: [UInt8]) throws {
        guard bytes.count % Self.slotByteWidth == 0 else {
            throw HLCError.invalidColumnHLCBufferLength(bytes.count)
        }
        let count = bytes.count / Self.slotByteWidth
        var decoded: [HLCStamp] = []
        decoded.reserveCapacity(count)
        for i in 0..<count {
            let base = i * Self.slotByteWidth
            var hlcRaw: UInt64 = 0
            for j in 0..<8 {
                hlcRaw = (hlcRaw << 8) | UInt64(bytes[base + j])
            }
            var actorRaw: UInt32 = 0
            for j in 0..<4 {
                actorRaw = (actorRaw << 8) | UInt32(bytes[base + 8 + j])
            }
            decoded.append(HLCStamp(hlc: HLC(rawValue: hlcRaw), actorHash: actorRaw))
        }
        self.slots = decoded
    }

    public func stamp(at columnIndex: Int) -> HLCStamp {
        guard columnIndex >= 0 && columnIndex < slots.count else {
            return .zero
        }
        return slots[columnIndex]
    }

    public mutating func set(_ stamp: HLCStamp, at columnIndex: Int) {
        precondition(columnIndex >= 0, "columnIndex must be non-negative")
        if columnIndex >= slots.count {
            slots.append(contentsOf: repeatElement(.zero, count: columnIndex - slots.count + 1))
        }
        slots[columnIndex] = stamp
    }

    public func merged(with other: ColumnHLCVector) -> ColumnHLCVector {
        let count = max(self.slots.count, other.slots.count)
        var out: [HLCStamp] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let lhs = self.stamp(at: i)
            let rhs = other.stamp(at: i)
            out.append(max(lhs, rhs))
        }
        return ColumnHLCVector(slots: out)
    }

    public func encodeBytes() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(slots.count * Self.slotByteWidth)
        for slot in slots {
            let h = slot.hlc.rawValue
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((h >> shift) & 0xFF))
            }
            let a = slot.actorHash
            for shift in stride(from: 24, through: 0, by: -8) {
                out.append(UInt8((a >> shift) & 0xFF))
            }
        }
        return out
    }
}

/// Pure Swift reference evaluator for per-column HLC LWW + Delete-Wins merge semantics.
/// Mirrors both `SQLiteSyncV2Backend` and `PostgresSyncV2Backend` identically.
public struct RowLWWState<Value: Sendable & Equatable>: Sendable, Equatable {
    public var scopeKey: String
    public var createdHLC: HLC
    public var deletedHLC: HLC
    public var colHLCs: ColumnHLCVector
    public var columns: [Int: Value]

    public init(
        scopeKey: String = "default",
        createdHLC: HLC = .zero,
        deletedHLC: HLC = .zero,
        colHLCs: ColumnHLCVector = ColumnHLCVector(),
        columns: [Int: Value] = [:]
    ) {
        self.scopeKey = scopeKey
        self.createdHLC = createdHLC
        self.deletedHLC = deletedHLC
        self.colHLCs = colHLCs
        self.columns = columns
    }

    /// A row is live iff its highest full insert/resurrection HLC strictly exceeds its highest delete HLC.
    /// Ties resolve Delete-Wins (`deletedHLC >= createdHLC` -> tombstoned).
    public var isAlive: Bool {
        createdHLC > deletedHLC
    }

    /// Applies `InsertObject`: advances `createdHLC` (resurrecting iff `txHLC > deletedHLC`)
    /// and merges each column by LWW stamp `(colHLC, actorHash)` provided `colHLC > deletedHLC`.
    public mutating func applyInsert(
        scopeKey newScopeKey: String,
        txHLC: HLC,
        actorHash: UInt32,
        columnUpdates: [(columnIndex: Int, value: Value, colHLC: HLC)]
    ) {
        let isResurrecting = (createdHLC <= deletedHLC) && (txHLC > deletedHLC)
        if txHLC > createdHLC {
            createdHLC = txHLC
        }
        if isResurrecting {
            columns.removeAll()
            colHLCs = ColumnHLCVector()
        }
        let scopeStamp = HLCStamp(hlc: txHLC, actorHash: actorHash)
        if isResurrecting || (txHLC > deletedHLC && scopeStamp > colHLCs.stamp(at: 0)) {
            scopeKey = newScopeKey
            colHLCs.set(scopeStamp, at: 0)
        }
        for update in columnUpdates {
            let incoming = HLCStamp(hlc: update.colHLC, actorHash: actorHash)
            if isResurrecting || (update.colHLC > deletedHLC && incoming > colHLCs.stamp(at: update.columnIndex)) {
                columns[update.columnIndex] = update.value
                colHLCs.set(incoming, at: update.columnIndex)
            }
        }
    }

    /// Applies partial `UpdateColumns`: Delete-Wins over partial updates.
    /// Never advances `createdHLC` and never modifies a tombstoned row.
    public mutating func applyUpdate(
        newScopeKey: String? = nil,
        scopeKeyHLC: HLC? = nil,
        actorHash: UInt32,
        columnUpdates: [(columnIndex: Int, value: Value, colHLC: HLC)]
    ) {
        guard isAlive else { return }
        if let newScopeKey, let scopeKeyHLC {
            let incoming = HLCStamp(hlc: scopeKeyHLC, actorHash: actorHash)
            if scopeKeyHLC > deletedHLC && incoming > colHLCs.stamp(at: 0) {
                scopeKey = newScopeKey
                colHLCs.set(incoming, at: 0)
            }
        }
        for update in columnUpdates {
            let incoming = HLCStamp(hlc: update.colHLC, actorHash: actorHash)
            if update.colHLC > deletedHLC && incoming > colHLCs.stamp(at: update.columnIndex) {
                columns[update.columnIndex] = update.value
                colHLCs.set(incoming, at: update.columnIndex)
            }
        }
    }

    /// Applies `EraseObject`: monotonically advances `deletedHLC`.
    public mutating func applyErase(deletedHLC incomingDeleteHLC: HLC) {
        if incomingDeleteHLC > deletedHLC {
            deletedHLC = incomingDeleteHLC
        }
    }
}

/// Lexicographic fractional-index key generator over ASCII `COLLATE "C"` / `COLLATE BINARY`
/// base-62 alphabet for `LinkList` ordering (`ord TEXT`).
public enum FractionalIndex {
    /// Strictly ascending ASCII order: `'0'..'9' < 'A'..'Z' < 'a'..'z'`.
    public static let alphabet: [UInt8] = Array(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8
    )

    private static let indexMap: [UInt8: Int] = {
        var map: [UInt8: Int] = [:]
        for (idx, byte) in alphabet.enumerated() {
            map[byte] = idx
        }
        return map
    }()

    /// Returns `true` iff `key` is non-empty, contains only base-62 ASCII characters, and does not end in `'0'`.
    public static func isValidKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let bytes = Array(key.utf8)
        guard bytes.last != alphabet[0] else { return false }
        return bytes.allSatisfy { indexMap[$0] != nil }
    }

    /// Computes a lexicographically strictly intermediate key `k` such that `a < k < b`
    /// under byte-wise ASCII ordering. Both non-empty bounds must be valid canonical keys
    /// (in particular, never ending in `'0'`, matching `LatticeCore`'s `hlc.hpp`).
    public static func between(_ a: String?, _ b: String?) -> String {
        let lhs = Array((a ?? "").utf8)
        let rhs = Array((b ?? "").utf8)
        let minIdx = 0
        let maxIdx = alphabet.count

        if !lhs.isEmpty {
            precondition(
                lhs.last != alphabet[0],
                "FractionalIndex.between requires lower bound not to end in '0' (got \(a ?? ""))"
            )
        }
        if !rhs.isEmpty {
            precondition(
                rhs.last != alphabet[0],
                "FractionalIndex.between requires upper bound not to end in '0' (got \(b ?? ""))"
            )
        }
        if !lhs.isEmpty && !rhs.isEmpty {
            precondition(
                lhs.lexicographicallyPrecedes(rhs),
                "FractionalIndex.between requires a < b in ASCII order (got \(a ?? "") >= \(b ?? ""))"
            )
        }

        var result: [UInt8] = []
        var i = 0
        while true {
            let dA = i < lhs.count ? (indexMap[lhs[i]] ?? minIdx) : minIdx
            let dB = i < rhs.count ? (indexMap[rhs[i]] ?? maxIdx) : maxIdx

            if dA == dB {
                result.append(alphabet[dA])
                i += 1
                continue
            }

            if dB - dA > 1 {
                let mid = dA + (dB - dA) / 2
                result.append(alphabet[mid])
                return String(decoding: result, as: UTF8.self)
            }

            result.append(alphabet[dA])
            var j = i + 1
            while true {
                let tailA = j < lhs.count ? (indexMap[lhs[j]] ?? minIdx) : minIdx
                if tailA < alphabet.count - 1 {
                    let mid = tailA + (alphabet.count - tailA) / 2
                    result.append(alphabet[mid])
                    return String(decoding: result, as: UTF8.self)
                }
                result.append(alphabet[alphabet.count - 1])
                j += 1
            }
        }
    }

    /// Generates `count` evenly spaced strictly ascending keys for bulk link-list backfill.
    public static func generateKeys(count: Int) -> [String] {
        guard count > 0 else { return [] }
        var width = 1
        var capacity = alphabet.count - 1
        while capacity < count + 1 {
            width += 1
            capacity = capacity * alphabet.count
        }
        var keys: [String] = []
        keys.reserveCapacity(count)
        let base = alphabet.count
        for rank in 1...count {
            var value = rank
            var chars = [UInt8](repeating: alphabet[0], count: width)
            for pos in stride(from: width - 1, through: 0, by: -1) {
                chars[pos] = alphabet[value % base]
                value /= base
            }
            // Append midpoint sentinel 'V' so no generated key ever ends in '0' (matches LatticeCore hlc.hpp invariant).
            chars.append(UInt8(ascii: "V"))
            keys.append(String(decoding: chars, as: UTF8.self))
        }
        return keys
    }
}
