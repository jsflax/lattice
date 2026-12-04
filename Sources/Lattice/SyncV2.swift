import Foundation
#if canImport(Combine)
import Combine
#endif

// MARK: - Sync v2 & Scope Management Types

/// Authentication mode negotiated inside the binary Sync v2 `HELLO` / `AUTH_REFRESH` frames.
public enum SyncV2AuthMode: Int32, Sendable, Equatable, Hashable {
    /// Bearer token carried inside `HELLO` / `AUTH_REFRESH` and HTTP `Authorization` header.
    case bearer = 0
    /// Transport-managed authentication (e.g., mTLS, relay broker, or LAN pairing).
    case transportManaged = 1
}

/// Authentication credential bundle for Sync v2 handshake and in-place token rotation.
public enum SyncV2Auth: Sendable, Equatable, Hashable {
    case bearer(String)
    case transportManaged

    public var mode: SyncV2AuthMode {
        switch self {
        case .bearer: return .bearer
        case .transportManaged: return .transportManaged
        }
    }

    public var token: String? {
        switch self {
        case .bearer(let token): return token
        case .transportManaged: return nil
        }
    }
}

/// Lifecycle state of a Sync v2 WebSocket session (mirrors `lattice::sync_v2_state`).
public enum SyncV2State: Int32, Sendable, Equatable, Hashable {
    case disconnected = 0
    case connecting = 1
    case awaitingHelloAck = 2
    case ready = 3
    case closing = 4
    case closed = 5
}

/// Persisted per-scope subscription state in `_lattice_scopes.state`.
public enum ScopeState: Int32, Sendable, Equatable, Hashable {
    case unsubscribed = 0
    case subscribing = 1
    case active = 2
    case bootstrapping = 3
    case denied = 4
}

/// Server subscription acknowledgement status in `SUB_ACK` (mirrors `wire_v2::sub_status`).
public enum SyncV2SubStatus: Int32, Sendable, Equatable, Hashable {
    case stream = 0
    case bootstrap = 1
    case deniedAuth = 2
    case deniedPolicy = 3
    case deniedNotFound = 4

    /// Returns `true` for any server denial status (`deniedAuth`, `deniedPolicy`, or `deniedNotFound`).
    public var isDenied: Bool {
        switch self {
        case .stream, .bootstrap: return false
        case .deniedAuth, .deniedPolicy, .deniedNotFound: return true
        }
    }
}

/// Event emitted when the server acknowledges or denies a scope subscription.
public struct SyncV2ScopeEvent: Sendable, Equatable, Hashable {
    public let scopeKey: String
    public let status: SyncV2SubStatus
    public let watermarkSeq: UInt64
    public let errorMessage: String

    public init(scopeKey: String, status: SyncV2SubStatus, watermarkSeq: UInt64, errorMessage: String = "") {
        self.scopeKey = scopeKey
        self.status = status
        self.watermarkSeq = watermarkSeq
        self.errorMessage = errorMessage
    }
}

/// Snapshot of a scope's persisted Sync v2 state from `_lattice_scopes`.
public struct ScopeStatus: Sendable, Equatable, Hashable {
    public let scopeKey: String
    public let watermarkSeq: UInt64
    public let state: ScopeState
    public let lastAccessedAt: Double
    public let isPinned: Bool

    public init(scopeKey: String, watermarkSeq: UInt64, state: ScopeState, lastAccessedAt: Double, isPinned: Bool) {
        self.scopeKey = scopeKey
        self.watermarkSeq = watermarkSeq
        self.state = state
        self.lastAccessedAt = lastAccessedAt
        self.isPinned = isPinned
    }
}

/// Summary of local rows removed by ``Lattice/evict(scopeKey:)`` (`EVICT != DELETE`).
public struct EvictScopeResult: Sendable, Equatable, Hashable {
    public let modelRowsDeleted: Int64
    public let linkRowsDeleted: Int64
    public let unionRowsDeleted: Int64
    public let geoListRowsDeleted: Int64
    public let vecRowsDeleted: Int64
    public let hlcRowsDeleted: Int64

    public var totalRowsDeleted: Int64 {
        modelRowsDeleted + linkRowsDeleted + unionRowsDeleted + geoListRowsDeleted + vecRowsDeleted + hlcRowsDeleted
    }

    public init(
        modelRowsDeleted: Int64 = 0,
        linkRowsDeleted: Int64 = 0,
        unionRowsDeleted: Int64 = 0,
        geoListRowsDeleted: Int64 = 0,
        vecRowsDeleted: Int64 = 0,
        hlcRowsDeleted: Int64 = 0
    ) {
        self.modelRowsDeleted = modelRowsDeleted
        self.linkRowsDeleted = linkRowsDeleted
        self.unionRowsDeleted = unionRowsDeleted
        self.geoListRowsDeleted = geoListRowsDeleted
        self.vecRowsDeleted = vecRowsDeleted
        self.hlcRowsDeleted = hlcRowsDeleted
    }
}

/// Unlogged ephemeral sideband payload delivered over Sync v2 (e.g., 20 Hz LLM token streaming).
public struct EphemeralDelta: Sendable, Equatable, Hashable {
    public let scopeKey: String
    public let streamId: UUID
    public let seq: UInt64
    public let payload: Data

    public init(scopeKey: String, streamId: UUID, seq: UInt64, payload: Data) {
        self.scopeKey = scopeKey
        self.streamId = streamId
        self.seq = seq
        self.payload = payload
    }
}

/// Configuration for enabling binary Sync v2 (`lattice.sync.v2`) on an open ``Lattice`` store.
public struct SyncV2Configuration: Sendable, Equatable, Hashable {
    /// WebSocket endpoint (e.g., `wss://example.com/sync/v2`).
    public var endpoint: URL
    /// Authentication mode and optional bearer token carried inside binary `HELLO`.
    public var auth: SyncV2Auth
    /// Stable client/device identifier used to derive `actor_hash` when `actorHash == 0`.
    public var clientId: String
    /// Optional explicit 32-bit actor hash (0 derives deterministic FNV-1a from `clientId`).
    public var actorHash: UInt32
    /// Optional schema digest sent in `HELLO`.
    public var schemaDigest: Data
    /// Optional lowercase 64-hex SHA-256 leaf certificate pin (Apple transports only).
    public var pinnedServerCertificateSHA256: String?
    /// Scopes to subscribe immediately upon `HELLO_ACK` (merged with active scopes in `_lattice_scopes`).
    public var initialScopes: [String]
    /// Maximum uncompressed frame size in bytes (0 uses core default 4 MiB).
    public var maxFrameBytes: Int
    /// Advertise zstd frame compression capability above 1 KiB.
    public var enableZstd: Bool
    /// Advertise table/column ID interning capability.
    public var enableIntern: Bool
    /// Automatically reconnect on transient disconnects.
    public var autoReconnect: Bool

    public init(
        endpoint: URL,
        auth: SyncV2Auth = .transportManaged,
        clientId: String = "lattice-swift-client",
        actorHash: UInt32 = 0,
        schemaDigest: Data = Data(),
        pinnedServerCertificateSHA256: String? = nil,
        initialScopes: [String] = [],
        maxFrameBytes: Int = 0,
        enableZstd: Bool = false,
        enableIntern: Bool = true,
        autoReconnect: Bool = true
    ) {
        self.endpoint = endpoint
        self.auth = auth
        self.clientId = clientId
        self.actorHash = actorHash
        self.schemaDigest = schemaDigest
        self.pinnedServerCertificateSHA256 = pinnedServerCertificateSHA256
        self.initialScopes = initialScopes
        self.maxFrameBytes = maxFrameBytes
        self.enableZstd = enableZstd
        self.enableIntern = enableIntern
        self.autoReconnect = autoReconnect
    }
}

// MARK: - Ephemeral Sequence Counter

/// Monotonic per-(store, streamId) sequence generator for callers that omit explicit `seq`
/// when calling ``Lattice/sendEphemeral(scopeKey:streamId:payload:)``.
internal enum _EphemeralSequenceTracker {
    private struct Key: Hashable {
        let storeIdentity: Int64
        let streamId: UUID
    }

    private static let lock = UnfairLock<[Key: UInt64]>(initialState: [:])

    static func nextSeq(storeIdentity: Int64, streamId: UUID) -> UInt64 {
        lock.withLockUnchecked { table in
            let key = Key(storeIdentity: storeIdentity, streamId: streamId)
            let next = (table[key] ?? 0) &+ 1
            table[key] = next
            return next
        }
    }
}

// MARK: - Lattice Sync v2 & Scope Operations

extension Lattice {
    /// The default scope key for unscoped / legacy rows (`"default"`).
    public static let defaultScopeKey = "default"

    private func _requireSyncV2Backend() throws -> any SyncV2SessionBackend {
        guard let syncV2 = backend as? any SyncV2SessionBackend else {
            throw Lattice.Error.databaseError("Sync v2 is unsupported by this backend")
        }
        return syncV2
    }

    private func _requireScopedStorageBackend() throws -> any ScopedStorageBackend {
        guard let scoped = backend as? any ScopedStorageBackend else {
            throw Lattice.Error.databaseError("Scoped storage is unsupported by this backend")
        }
        return scoped
    }

    /// Attach and start the binary Sync v2 (`lattice.sync.v2`) engine on this open store.
    /// Uses the registered Swift WebSocket transport factory automatically.
    public func enableSyncV2(_ configuration: SyncV2Configuration) throws {
        if let pin = configuration.pinnedServerCertificateSHA256 {
            guard LatticeTLSPin.isValid(pin), configuration.endpoint.scheme == "wss" else {
                throw LatticeTLSPin.ConfigurationError.invalidPin
            }
            #if !canImport(Security)
            throw LatticeTLSPin.ConfigurationError.unsupportedPlatform
            #endif
        }
        try _requireSyncV2Backend().enableSyncV2(configuration)
    }

    /// Stop and detach the binary Sync v2 engine on this store while leaving local storage open.
    public func disableSyncV2() throws {
        try _requireSyncV2Backend().disableSyncV2()
    }

    /// Current Sync v2 session state.
    public var syncV2State: SyncV2State {
        (backend as? any SyncV2SessionBackend)?.syncV2State() ?? .disconnected
    }

    /// Whether the Sync v2 session has completed `HELLO`/`HELLO_ACK` and is ready to sync.
    public var isSyncV2Connected: Bool {
        (backend as? any SyncV2SessionBackend)?.isSyncV2Connected() ?? false
    }

    /// Dynamically subscribe to one or more scopes on this store.
    /// Works both online (sends `SUBSCRIBE`) and offline (persists in `_lattice_scopes`
    /// so subscriptions activate immediately upon reconnect).
    public func subscribe(scopes: [String]) throws {
        guard scopes.allSatisfy({ !$0.isEmpty }) else {
            throw Lattice.Error.databaseError("Scope keys must not be empty")
        }
        try _requireSyncV2Backend().subscribeScopes(scopes)
    }

    /// Convenience single-scope overload of ``subscribe(scopes:)``.
    public func subscribe(scope scopeKey: String) throws {
        try subscribe(scopes: [scopeKey])
    }

    /// Dynamically unsubscribe from one or more scopes on this store without deleting local rows.
    public func unsubscribe(scopes: [String]) throws {
        guard scopes.allSatisfy({ !$0.isEmpty }) else {
            throw Lattice.Error.databaseError("Scope keys must not be empty")
        }
        try _requireSyncV2Backend().unsubscribeScopes(scopes)
    }

    /// Convenience single-scope overload of ``unsubscribe(scopes:)``.
    public func unsubscribe(scope scopeKey: String) throws {
        try unsubscribe(scopes: [scopeKey])
    }

    /// Outbox-suppressed local eviction of a cold scope (`EVICT != DELETE`).
    ///
    /// Unsubscribes `scopeKey` if active on Sync v2, deletes all local model,
    /// link, virtual-link, union, geo-list, `fts5`, `vec0`, `rtree`, and
    /// `_lattice_hlc_meta` rows belonging to `scopeKey`, and resets its
    /// `_lattice_scopes` watermark to `0` without emitting upstream deletes.
    @discardableResult
    public func evict(scopeKey: String) throws -> EvictScopeResult {
        guard !scopeKey.isEmpty else {
            throw Lattice.Error.databaseError("Scope key must not be empty")
        }
        let result = try _requireScopedStorageBackend().evictScope(scopeKey)
        // Eviction deletes local rows directly in core — invalidate live result
        // shapes on this handle so facades re-read the evicted scope cleanly.
        GenerationCoordinatorRegistry.noteWrite(path: backend.path, tables: nil)
        return result
    }

    /// Record a scope access timestamp in `_lattice_scopes` for cold-scope LRU policies.
    public func touchScope(_ scopeKey: String) {
        guard !scopeKey.isEmpty else { return }
        (backend as? any ScopedStorageBackend)?.touchScope(scopeKey)
    }

    /// Inspect persisted local Sync v2 status (watermark, state, pin flag) for `scopeKey`.
    public func scopeStatus(for scopeKey: String) throws -> ScopeStatus? {
        guard !scopeKey.isEmpty else {
            throw Lattice.Error.databaseError("Scope key must not be empty")
        }
        return try _requireSyncV2Backend().scopeStatus(for: scopeKey)
    }

    /// List all scope records currently tracked in `_lattice_scopes`.
    public func listScopes() throws -> [ScopeStatus] {
        try _requireSyncV2Backend().listScopes()
    }

    /// Mark a scope as pinned (exempt from cold-scope LRU eviction) or unpinned.
    public func setScopePinned(_ scopeKey: String, pinned: Bool) throws {
        guard !scopeKey.isEmpty else {
            throw Lattice.Error.databaseError("Scope key must not be empty")
        }
        try _requireSyncV2Backend().setScopePinned(scopeKey, pinned: pinned)
    }

    /// Send an unlogged `EPHEMERAL_DELTA` frame over Sync v2 (zero SQLite / outbox writes).
    /// Ideal for 20 Hz LLM token / stdout streaming before durable turn-boundary commits.
    public func sendEphemeral(scopeKey: String, streamId: UUID, seq: UInt64, payload: Data) throws {
        guard !scopeKey.isEmpty else {
            throw Lattice.Error.databaseError("Scope key must not be empty")
        }
        try _requireSyncV2Backend().sendEphemeral(
            scopeKey: scopeKey,
            streamId: streamId,
            seq: seq,
            payload: payload
        )
    }

    /// Send an unlogged `EPHEMERAL_DELTA` frame with an automatically incremented
    /// per-stream monotonic sequence number.
    public func sendEphemeral(scopeKey: String, streamId: UUID, payload: Data) throws {
        let next = _EphemeralSequenceTracker.nextSeq(storeIdentity: backend.identityHash, streamId: streamId)
        try sendEphemeral(scopeKey: scopeKey, streamId: streamId, seq: next, payload: payload)
    }

    /// Observe inbound `EPHEMERAL_DELTA` frames delivered over Sync v2.
    /// Pass `scopeKey` to receive only deltas for that scope, or `nil` for all scopes.
    public func observeEphemeral(
        scopeKey: String? = nil,
        _ handler: @escaping @Sendable (EphemeralDelta) -> Void
    ) -> AnyCancellable {
        guard let syncV2 = backend as? any SyncV2SessionBackend else {
            return AnyCancellable {}
        }
        let token = syncV2.addEphemeralObserver { delta in
            if let filter = scopeKey, delta.scopeKey != filter {
                return
            }
            handler(delta)
        }
        return AnyCancellable {
            syncV2.removeEphemeralObserver(token: token)
        }
    }

    /// Structured-concurrency `AsyncStream` of inbound `EPHEMERAL_DELTA` frames.
    /// Pass `scopeKey` to filter to a single scope, or `nil` for all scopes.
    public func ephemeralStream(scopeKey: String? = nil) -> AsyncStream<EphemeralDelta> {
        guard let syncV2 = backend as? any SyncV2SessionBackend else {
            return AsyncStream { $0.finish() }
        }
        return AsyncStream { continuation in
            let token = syncV2.addEphemeralObserver { delta in
                if let filter = scopeKey, delta.scopeKey != filter {
                    return
                }
                continuation.yield(delta)
            }
            continuation.onTermination = { _ in
                syncV2.removeEphemeralObserver(token: token)
            }
        }
    }

    /// Rotate Sync v2 authentication credentials in-place via `AUTH_REFRESH`
    /// without dropping the active WebSocket connection.
    public func refreshSyncAuth(_ auth: SyncV2Auth) throws {
        try _requireSyncV2Backend().refreshSyncV2Auth(mode: auth.mode, token: auth.token)
    }

    /// Convenience overload to rotate a Sync v2 bearer token in-place.
    public func refreshSyncAuth(token: String) throws {
        try refreshSyncAuth(.bearer(token))
    }

    /// Convenience overload matching raw mode + optional token.
    public func refreshSyncAuth(mode: SyncV2AuthMode, token: String? = nil) throws {
        try _requireSyncV2Backend().refreshSyncV2Auth(mode: mode, token: token)
    }

    /// Register a callback for Sync v2 connection state transitions (`nil` clears).
    public func onSyncV2StateChange(_ handler: (@Sendable (SyncV2State) -> Void)?) {
        (backend as? any SyncV2SessionBackend)?.setOnSyncV2StateChange(handler)
    }

    /// Register a callback for Sync v2 per-scope `SUB_ACK` events (`nil` clears).
    public func onSyncV2ScopeState(_ handler: (@Sendable (SyncV2ScopeEvent) -> Void)?) {
        (backend as? any SyncV2SessionBackend)?.setOnSyncV2ScopeState(handler)
    }

    /// Register a callback for Sync v2 protocol/transport errors (`nil` clears).
    public func onSyncV2Error(_ handler: (@Sendable (String) -> Void)?) {
        (backend as? any SyncV2SessionBackend)?.setOnSyncV2Error(handler)
    }
}
