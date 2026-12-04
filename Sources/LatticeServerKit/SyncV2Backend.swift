import Foundation
import Vapor

// MARK: - Storage-Agnostic SyncV2Backend Contract

/// Storage-agnostic Sync v2 backend contract implemented by both `SQLiteSyncV2Backend`
/// (Personal Mac `OrbitalHostService`, LAN `hud-relay`, deterministic tests) and
/// `LatticePostgres.PostgresSyncV2Backend` (stateless multi-pod cloud servers).
public protocol SyncV2Backend: Sendable {
    var manifest: LatticeSchemaManifest { get }

    func subscribeOrCatchUp(
        _ request: SyncV2SubscribeRequest,
        chunkSize: Int
    ) async throws -> CatchUpDecision

    func streamBootstrap(
        tenantId: UUID,
        scopeKey: String,
        chunkSize: Int
    ) -> AsyncThrowingStream<WireV2Frame, any Error>

    func applyUploadTransaction(
        _ request: SyncV2UploadRequest
    ) async throws -> SyncV2UploadResult

    func observeScopeEvents(
        tenantId: UUID,
        scopeKey: String,
        afterSeq: Int64
    ) async -> AsyncStream<ScopeStreamEvent>

    func relayEphemeralDelta(
        tenantId: UUID,
        scopeKey: String,
        streamId: UUID,
        seq: UInt64,
        payload: Data
    ) async throws

    /// Optional server actor hash advertised in `HELLO_ACK`.
    var serverActorHash: UInt32 { get }

    /// Optional server clock read for `HELLO_ACK` and `PONG`.
    func currentServerHLC() -> HLC

    /// Optional clock observation hook called during `HELLO`.
    func observeClientClock(_ clientHLC: HLC) -> HLC
}

public extension SyncV2Backend {
    var serverActorHash: UInt32 {
        HLCClock.actorHash(for: "lattice-sync-v2-server")
    }

    func currentServerHLC() -> HLC {
        HLC(physicalMs: HLCClock.systemUnixMs())
    }

    func observeClientClock(_ clientHLC: HLC) -> HLC {
        let now = HLCClock.systemUnixMs()
        let clampedRemote = min(clientHLC.physicalMs, now &+ HLCClock.defaultMaxFutureDriftMs)
        return HLC(physicalMs: max(now, clampedRemote), logical: 0)
    }
}

/// Alias matching `LatticePostgres`'s pre-integration protocol name for zero-friction conformance.
public typealias SyncV2BackendProtocol = SyncV2Backend

// MARK: - Authentication & Session Principal

/// Snapshot of HTTP upgrade metadata extracted synchronously at WebSocket upgrade time so
/// Vapor's non-`Sendable` `Request` is never retained across a long-lived connection.
public struct SyncV2UpgradeContext: Sendable {
    public let path: String
    public let headers: HTTPHeaders
    public let cookies: HTTPCookies
    public let queryString: String?
    public let peerAddress: String?
    /// Application-defined value produced by an optional `upgradeExtractor` at HTTP upgrade time
    /// (e.g., an authenticated browser session or signed WebSocket ticket).
    public let transportIdentity: (any Sendable)?

    public init(
        path: String,
        headers: HTTPHeaders = [:],
        cookies: HTTPCookies = [:],
        queryString: String? = nil,
        peerAddress: String? = nil,
        transportIdentity: (any Sendable)? = nil
    ) {
        self.path = path
        self.headers = headers
        self.cookies = cookies
        self.queryString = queryString
        self.peerAddress = peerAddress
        self.transportIdentity = transportIdentity
    }
}

/// Authenticated identity bound to a live `/sync/v2` WebSocket connection.
/// Updated in place on `AUTH_REFRESH` without disconnecting or re-bootstrapping.
public struct SyncV2Principal: Sendable, Hashable {
    public let tenantId: UUID
    public let userId: UUID
    public let sessionId: String?
    public let roles: Set<String>
    public let attributes: [String: String]
    public let expiresAt: Date?

    public init(
        tenantId: UUID,
        userId: UUID,
        sessionId: String? = nil,
        roles: Set<String> = [],
        attributes: [String: String] = [:],
        expiresAt: Date? = nil
    ) {
        self.tenantId = tenantId
        self.userId = userId
        self.sessionId = sessionId
        self.roles = roles
        self.attributes = attributes
        self.expiresAt = expiresAt
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }
}

/// Metadata supplied by a client inside its initial binary `HELLO` frame.
public struct SyncV2HelloContext: Sendable, Hashable {
    public let authMode: WireV2AuthMode
    public let token: String
    public let clientId: String
    public let actorHash: UInt32
    public let schemaDigest: Data
    public let clientHLC: HLC
    public let capabilities: WireV2Capabilities
    public let clientVersion: String

    public init(
        authMode: WireV2AuthMode,
        token: String,
        clientId: String,
        actorHash: UInt32,
        schemaDigest: Data,
        clientHLC: HLC,
        capabilities: WireV2Capabilities,
        clientVersion: String
    ) {
        self.authMode = authMode
        self.token = token
        self.clientId = clientId
        self.actorHash = actorHash
        self.schemaDigest = schemaDigest
        self.clientHLC = clientHLC
        self.capabilities = capabilities
        self.clientVersion = clientVersion
    }
}

/// Authenticates initial `HELLO` handshakes (`bearer` and `transport_managed`) and
/// in-place `AUTH_REFRESH` rotations.
public protocol SyncV2Authenticator: Sendable {
    func authenticate(
        hello: SyncV2HelloContext,
        upgrade: SyncV2UpgradeContext
    ) async throws -> SyncV2Principal

    func refresh(
        currentPrincipal: SyncV2Principal,
        authMode: WireV2AuthMode,
        token: String,
        upgrade: SyncV2UpgradeContext
    ) async throws -> SyncV2Principal
}

/// Closure-backed convenience implementation of `SyncV2Authenticator`.
public struct ClosureSyncV2Authenticator: SyncV2Authenticator {
    public typealias HelloHandler = @Sendable (SyncV2HelloContext, SyncV2UpgradeContext) async throws -> SyncV2Principal
    public typealias RefreshHandler = @Sendable (SyncV2Principal, WireV2AuthMode, String, SyncV2UpgradeContext) async throws -> SyncV2Principal

    private let onHello: HelloHandler
    private let onRefresh: RefreshHandler

    public init(
        authenticate: @escaping HelloHandler,
        refresh: RefreshHandler? = nil
    ) {
        self.onHello = authenticate
        self.onRefresh = refresh ?? { current, authMode, token, upgrade in
            let synthetic = SyncV2HelloContext(
                authMode: authMode,
                token: token,
                clientId: current.sessionId ?? "",
                actorHash: 0,
                schemaDigest: Data(),
                clientHLC: .zero,
                capabilities: [],
                clientVersion: ""
            )
            return try await authenticate(synthetic, upgrade)
        }
    }

    public func authenticate(
        hello: SyncV2HelloContext,
        upgrade: SyncV2UpgradeContext
    ) async throws -> SyncV2Principal {
        try await onHello(hello, upgrade)
    }

    public func refresh(
        currentPrincipal: SyncV2Principal,
        authMode: WireV2AuthMode,
        token: String,
        upgrade: SyncV2UpgradeContext
    ) async throws -> SyncV2Principal {
        try await onRefresh(currentPrincipal, authMode, token, upgrade)
    }
}

// MARK: - Per-Scope Authorization (`ScopeAuthorizer`)

public struct ScopePermissions: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let read = ScopePermissions(rawValue: 1 << 0)
    public static let write = ScopePermissions(rawValue: 1 << 1)
    public static let ephemeral = ScopePermissions(rawValue: 1 << 2)

    public static let readOnly: ScopePermissions = [.read]
    public static let readWrite: ScopePermissions = [.read, .write, .ephemeral]
}

public enum ScopeAuthorizationResult: Sendable, Hashable {
    case allow(ScopePermissions = .readWrite)
    case deny(status: WireV2SubAckStatus, message: String)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }

    public var permissions: ScopePermissions? {
        if case .allow(let perms) = self { return perms }
        return nil
    }
}

/// Evaluates whether an authenticated `SyncV2Principal` may subscribe to, write to, or
/// emit ephemeral deltas on a specific `scopeKey`.
public protocol ScopeAuthorizer: Sendable {
    func authorize(
        principal: SyncV2Principal,
        scopeKey: String
    ) async -> ScopeAuthorizationResult
}

/// Convenience `ScopeAuthorizer` backed by an async closure.
public struct ClosureScopeAuthorizer: ScopeAuthorizer {
    private let handler: @Sendable (SyncV2Principal, String) async -> ScopeAuthorizationResult

    public init(_ handler: @escaping @Sendable (SyncV2Principal, String) async -> ScopeAuthorizationResult) {
        self.handler = handler
    }

    public static let allowAllReadWrite = ClosureScopeAuthorizer { _, _ in .allow(.readWrite) }

    public func authorize(
        principal: SyncV2Principal,
        scopeKey: String
    ) async -> ScopeAuthorizationResult {
        await handler(principal, scopeKey)
    }
}

// MARK: - Binary WritePolicyV2 (Zero JSON Re-Parsing)

/// Context passed to custom binary `WritePolicyV2` validators.
public struct SyncV2WriteContext: Sendable, Hashable {
    public let principal: SyncV2Principal
    public let scopeKey: String
    public let txId: UInt64
    public let txHLC: HLC
    public let originActor: UInt32

    public init(
        principal: SyncV2Principal,
        scopeKey: String,
        txId: UInt64,
        txHLC: HLC,
        originActor: UInt32
    ) {
        self.principal = principal
        self.scopeKey = scopeKey
        self.txId = txId
        self.txHLC = txHLC
        self.originActor = originActor
    }
}

/// Binary write-policy gate for Sync v2 `UPLOAD_TX` instruction batches.
///
/// Enforces allowed operations, table allowlists, immutable tables, delete brakes, and scope-move
/// restrictions directly on decoded `WireV2Instruction` values with **zero JSON re-parsing**.
/// Fails closed on unknown table IDs and reserved internal table names.
public struct WritePolicyV2: Sendable {
    public enum Operation: String, Sendable, Hashable, CaseIterable {
        case insert
        case update
        case delete
        case scopeMove
        case assertCondition

        public static let all: Set<Operation> = Set(Operation.allCases)
        public static let insertAndUpdate: Set<Operation> = [.insert, .update, .assertCondition]
        public static let appendOnly: Set<Operation> = [.insert, .assertCondition]
    }

    public enum UnlistedTablePolicy: Sendable, Hashable {
        case allow
        case deny
    }

    /// Logical, SQLite, or canonical table name (matched case-insensitively) -> allowed operations.
    public var allowedOperations: [String: Set<Operation>]
    /// Treatment for manifest tables not listed in `allowedOperations`.
    public var unlistedTables: UnlistedTablePolicy
    /// Tables restricted to initial inserts (and CAS assertions) only; updates/erases/scope moves rejected.
    public var immutableTables: Set<String>
    /// Optional brake on `EraseObject` + `LinkListErase` count per `UPLOAD_TX`.
    public var maxDeletesPerTransaction: Int?
    /// Optional cap on total instructions (including nested `ScopeEnter` sub-instructions) per `UPLOAD_TX`.
    public var maxInstructionsPerTransaction: Int?
    /// Whether `ScopeEnter`, `ScopeExit`, and `colId == 0` scope moves are permitted.
    public var allowScopeMoves: Bool
    /// Optional domain-specific binary validator evaluated after mechanical rules pass.
    public var customValidator: (@Sendable (SyncV2WriteContext, [WireV2Instruction], LatticeSchemaManifest) -> String?)?

    private static let forbiddenInternalTablePrefixes = ["_lattice_", "lattice_"]
    private static let forbiddenInternalTables: Set<String> = ["auditlog", "lattice_scope_heads", "lattice_changelog"]

    public init(
        allowedOperations: [String: Set<Operation>] = [:],
        unlistedTables: UnlistedTablePolicy = .allow,
        immutableTables: Set<String> = [],
        maxDeletesPerTransaction: Int? = nil,
        maxInstructionsPerTransaction: Int? = nil,
        allowScopeMoves: Bool = true,
        customValidator: (@Sendable (SyncV2WriteContext, [WireV2Instruction], LatticeSchemaManifest) -> String?)? = nil
    ) {
        self.allowedOperations = allowedOperations
        self.unlistedTables = unlistedTables
        self.immutableTables = Set(immutableTables.map { $0.lowercased() })
        self.maxDeletesPerTransaction = maxDeletesPerTransaction
        self.maxInstructionsPerTransaction = maxInstructionsPerTransaction
        self.allowScopeMoves = allowScopeMoves
        self.customValidator = customValidator
    }

    private func allowedOps(forNames names: [String]) -> Set<Operation>? {
        for name in names {
            if let exact = allowedOperations[name] { return exact }
        }
        let lowered = Set(names.map { $0.lowercased() })
        for (k, v) in allowedOperations where lowered.contains(k.lowercased()) {
            return v
        }
        return nil
    }

    private func isImmutable(names: [String]) -> Bool {
        for name in names where immutableTables.contains(name.lowercased()) {
            return true
        }
        return false
    }

    private static func isForbiddenInternal(names: [String]) -> Bool {
        for name in names {
            let lower = name.lowercased()
            if forbiddenInternalTables.contains(lower) { return true }
            if forbiddenInternalTablePrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        }
        return false
    }

    /// Inspects a decoded binary instruction batch and returns the first policy violation, or `nil` if allowed.
    public func violation(
        context: SyncV2WriteContext,
        instructions: [WireV2Instruction],
        manifest: LatticeSchemaManifest
    ) -> String? {
        var totalInstructions = 0
        var deleteCount = 0

        func checkInstruction(_ instr: WireV2Instruction) -> String? {
            totalInstructions += 1
            if let cap = maxInstructionsPerTransaction, totalInstructions > cap {
                return "transaction exceeds the \(cap)-instruction policy limit"
            }

            let tableId = instr.targetTableId
            guard let info = manifest.tableInfo(tableId: tableId) else {
                return "unknown tableId \(tableId) rejected by write policy"
            }
            let names = [info.logicalName, info.sqliteName, info.canonicalName]
            if Self.isForbiddenInternal(names: names) {
                return "writes to internal table '\(info.logicalName)' are never permitted"
            }

            let requiredOps: [Operation]
            var isDelete = false
            var isScopeMove = false

            switch instr {
            case .insertObject(_, _, _, _, let cols):
                let changesScope = cols.contains(where: { col in
                    guard col.colId == 0 else { return false }
                    if case .string(let targetScope) = col.value, targetScope == context.scopeKey {
                        return false
                    }
                    return true
                })
                requiredOps = changesScope ? [.insert, .scopeMove] : [.insert]
                isScopeMove = changesScope
            case .updateColumns(_, _, let cols):
                let changesScope = cols.contains(where: { $0.colId == 0 })
                requiredOps = changesScope ? [.update, .scopeMove] : [.update]
                isScopeMove = changesScope
            case .eraseObject:
                requiredOps = [.delete]
                isDelete = true
            case .setLink:
                requiredOps = [.update]
            case .linkListInsert:
                requiredOps = [.insert]
            case .linkListMove:
                requiredOps = [.update]
            case .linkListErase:
                requiredOps = [.delete]
                isDelete = true
            case .unionUpsert:
                requiredOps = [.insert, .update]
            case .geoListReplace:
                requiredOps = [.update]
            case .scopeEnter:
                requiredOps = [.insert, .scopeMove]
                isScopeMove = true
            case .scopeExit:
                requiredOps = [.delete, .scopeMove]
                isScopeMove = true
            case .assertCondition:
                requiredOps = [.assertCondition]
            }

            if isScopeMove && !allowScopeMoves {
                return "scope moves are not permitted on '\(info.logicalName)'"
            }

            if isDelete {
                deleteCount += 1
                if let cap = maxDeletesPerTransaction, deleteCount > cap {
                    return "transaction exceeds the \(cap)-delete policy limit"
                }
            }

            if isImmutable(names: names) {
                switch instr {
                case .insertObject, .assertCondition:
                    break
                default:
                    return "immutable table '\(info.logicalName)' only permits insertObject and assertCondition"
                }
            }

            if let allowed = allowedOps(forNames: names) {
                for op in requiredOps {
                    if op == .assertCondition { continue }
                    guard allowed.contains(op) else {
                        return "operation '\(op.rawValue)' not permitted on table '\(info.logicalName)'"
                    }
                }
            } else if case .deny = unlistedTables {
                return "table '\(info.logicalName)' is not in the write policy allowlist"
            }

            if case .scopeEnter(_, _, _, _, _, _, let subInstructions) = instr {
                for sub in subInstructions {
                    if let subViolation = checkInstruction(sub) {
                        return subViolation
                    }
                }
            }

            return nil
        }

        for instr in instructions {
            if let violation = checkInstruction(instr) {
                return violation
            }
        }

        if let customValidator, let reason = customValidator(context, instructions, manifest) {
            return reason
        }
        return nil
    }
}
