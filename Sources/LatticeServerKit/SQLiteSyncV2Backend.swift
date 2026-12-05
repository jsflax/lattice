import CLatticeDiagnosticsSQLite
import Foundation
import Logging
import NIOConcurrencyHelpers

private let sqliteTransientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private let sqliteConstraintPrimaryKey: Int32 = SQLITE_CONSTRAINT | (6 << 8) // 1555
private let sqliteConstraintUnique: Int32 = SQLITE_CONSTRAINT | (8 << 8)     // 2067

public struct SQLiteSyncV2Configuration: Sendable {
    public var defaultBootstrapChunkSize: Int
    public var maxFutureDriftMs: UInt64
    public var clockSkewPolicy: ClockSkewPolicy
    public var serverActorId: String
    public var busyTimeoutMs: Int32
    /// Rolling changelog retention window used by `pruneExpiredChangelog(now:)`. Defaults to 7 days.
    public var changelogRetentionSeconds: TimeInterval

    public init(
        defaultBootstrapChunkSize: Int = 256,
        maxFutureDriftMs: UInt64 = HLCClock.defaultMaxFutureDriftMs,
        clockSkewPolicy: ClockSkewPolicy = .reject,
        serverActorId: String = "lattice-sqlite-server",
        busyTimeoutMs: Int32 = 5_000,
        changelogRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    ) {
        self.defaultBootstrapChunkSize = max(1, defaultBootstrapChunkSize)
        self.maxFutureDriftMs = maxFutureDriftMs
        self.clockSkewPolicy = clockSkewPolicy
        self.serverActorId = serverActorId
        self.busyTimeoutMs = max(100, busyTimeoutMs)
        self.changelogRetentionSeconds = max(0, changelogRetentionSeconds)
    }
}

public enum SQLiteSyncV2Error: Error, Sendable, CustomStringConvertible {
    case openFailed(path: String, code: Int32, message: String)
    case sqlError(code: Int32, extendedCode: Int32, message: String, sql: String)
    case unknownTableId(UInt32)
    case unknownColumnId(table: String, colId: UInt32)
    case typeMismatch(column: String, expected: String, got: WireV2Value)
    case closed

    public var description: String {
        switch self {
        case .openFailed(let path, let code, let message):
            return "SQLite open failed for '\(path)' (code \(code)): \(message)"
        case .sqlError(let code, let ext, let message, let sql):
            return "SQLite error (\(code)/\(ext)): \(message) [SQL: \(sql)]"
        case .unknownTableId(let id):
            return "Unknown tableId \(id) in schema manifest"
        case .unknownColumnId(let table, let colId):
            return "Unknown colId \(colId) on table '\(table)'"
        case .typeMismatch(let col, let expected, let got):
            return "Type mismatch for column '\(col)': expected \(expected), got \(got)"
        case .closed:
            return "SQLiteSyncV2Backend has been closed"
        }
    }
}

// MARK: - In-Process ScopeHub (O(1) Live Fan-Out + Ephemeral Sideband)

/// In-process pub/sub coordinator for `SQLiteSyncV2Backend` (Personal Mac `OrbitalHostService`,
/// LAN `hud-relay`, and deterministic parity tests).
///
/// Guarantees gap-free, duplicate-free, strictly monotonic `scopeSeq` delivery across the
/// bootstrap/catch-up -> live handoff boundary and zero-SQLite RAM relay for `EPHEMERAL_DELTA`.
public actor SQLiteScopeHub {
    private struct Subscriber {
        let id: UUID
        var lastDeliveredSeq: Int64
        var isCatchingUp: Bool
        var bufferedCommits: [ScopeChangelogEntry]
        let continuation: AsyncStream<ScopeStreamEvent>.Continuation
    }

    private var subscribers: [TenantScopeKey: [UUID: Subscriber]] = [:]

    public init() {}

    /// Registers a subscriber in catch-up staging mode so concurrent live commits are buffered
    /// until `completeCatchUp` merges them cleanly with the SQLite changelog tail.
    internal func beginSubscribe(
        tenantId: UUID,
        scopeKey: String,
        afterSeq: Int64
    ) -> (id: UUID, stream: AsyncStream<ScopeStreamEvent>) {
        let key = TenantScopeKey(tenantId: tenantId, scopeKey: scopeKey)
        let subId = UUID()
        let (stream, continuation) = AsyncStream<ScopeStreamEvent>.makeStream(bufferingPolicy: .unbounded)
        subscribers[key, default: [:]][subId] = Subscriber(
            id: subId,
            lastDeliveredSeq: afterSeq,
            isCatchingUp: true,
            bufferedCommits: [],
            continuation: continuation
        )
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.removeSubscriber(key: key, id: subId)
            }
        }
        return (subId, stream)
    }

    /// Merges the initial SQLite changelog catch-up rows with any concurrent live commits that
    /// landed during registration, emitting each distinct `scopeSeq > afterSeq` strictly in order.
    internal func completeCatchUp(
        tenantId: UUID,
        scopeKey: String,
        subscriberId: UUID,
        initialEntries: [ScopeChangelogEntry]
    ) {
        let key = TenantScopeKey(tenantId: tenantId, scopeKey: scopeKey)
        guard var sub = subscribers[key]?[subscriberId] else { return }

        var bySeq: [Int64: ScopeChangelogEntry] = [:]
        for entry in initialEntries where entry.scopeSeq > sub.lastDeliveredSeq {
            bySeq[entry.scopeSeq] = entry
        }
        for entry in sub.bufferedCommits where entry.scopeSeq > sub.lastDeliveredSeq {
            bySeq[entry.scopeSeq] = entry
        }
        sub.bufferedCommits.removeAll()
        sub.isCatchingUp = false

        for seq in bySeq.keys.sorted() {
            guard let entry = bySeq[seq], entry.scopeSeq > sub.lastDeliveredSeq else { continue }
            sub.lastDeliveredSeq = entry.scopeSeq
            sub.continuation.yield(.transaction(entry))
        }
        subscribers[key]?[subscriberId] = sub
    }

    /// Fans out newly committed changelog rows to all subscribers on each touched scope.
    public func publishCommits(_ entries: [ScopeChangelogEntry]) {
        guard !entries.isEmpty else { return }
        let grouped = Dictionary(grouping: entries) { TenantScopeKey(tenantId: $0.tenantId, scopeKey: $0.scopeKey) }
        for (key, scopeEntries) in grouped {
            guard var map = subscribers[key], !map.isEmpty else { continue }
            let sorted = scopeEntries.sorted { $0.scopeSeq < $1.scopeSeq }
            for (subId, var sub) in map {
                if sub.isCatchingUp {
                    sub.bufferedCommits.append(contentsOf: sorted)
                } else {
                    for entry in sorted where entry.scopeSeq > sub.lastDeliveredSeq {
                        sub.lastDeliveredSeq = entry.scopeSeq
                        sub.continuation.yield(.transaction(entry))
                    }
                }
                map[subId] = sub
            }
            subscribers[key] = map
        }
    }

    /// Pure in-memory sideband relay for unlogged ephemeral deltas (e.g. 20 Hz LLM tokens).
    public func publishEphemeral(
        tenantId: UUID,
        scopeKey: String,
        streamId: UUID,
        seq: UInt64,
        payload: Data
    ) {
        let key = TenantScopeKey(tenantId: tenantId, scopeKey: scopeKey)
        guard let map = subscribers[key], !map.isEmpty else { return }
        let event = ScopeStreamEvent.ephemeralDelta(
            scopeKey: scopeKey,
            streamId: streamId,
            seq: seq,
            payload: payload
        )
        for (_, sub) in map {
            sub.continuation.yield(event)
        }
    }

    /// Immediately revokes a scope across all local subscribers and terminates their streams.
    public func revokeScope(tenantId: UUID, scopeKey: String, reason: String) {
        let key = TenantScopeKey(tenantId: tenantId, scopeKey: scopeKey)
        guard let map = subscribers.removeValue(forKey: key) else { return }
        for (_, sub) in map {
            sub.continuation.yield(.scopeRevoked(scopeKey: scopeKey, reason: reason))
            sub.continuation.finish()
        }
    }

    public func subscriberCount(tenantId: UUID, scopeKey: String) -> Int {
        subscribers[TenantScopeKey(tenantId: tenantId, scopeKey: scopeKey)]?.count ?? 0
    }

    public var totalActiveScopes: Int {
        subscribers.count
    }

    public func stopAll() {
        for (_, map) in subscribers {
            for (_, sub) in map {
                sub.continuation.finish()
            }
        }
        subscribers.removeAll()
    }

    private func removeSubscriber(key: TenantScopeKey, id: UUID) {
        subscribers[key]?.removeValue(forKey: id)
        if subscribers[key]?.isEmpty == true {
            subscribers.removeValue(forKey: key)
        }
    }
}

// MARK: - Low-Level Safe SQLite3 Handle Wrapper

private final class SQLiteHandle: @unchecked Sendable {
    private var db: OpaquePointer?
    let path: String
    let isReadOnly: Bool

    init(path: String, readOnly: Bool, busyTimeoutMs: Int32) throws {
        self.path = path
        self.isReadOnly = readOnly
        var rawDB: OpaquePointer?
        let flags: Int32 = readOnly
            ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
        let rc = sqlite3_open_v2(path, &rawDB, flags, nil)
        guard rc == SQLITE_OK, let opened = rawDB else {
            let msg = rawDB.flatMap { sqlite3_errmsg($0).map { String(cString: $0) } } ?? "unknown sqlite open error"
            if let rawDB { sqlite3_close_v2(rawDB) }
            throw SQLiteSyncV2Error.openFailed(path: path, code: rc, message: msg)
        }
        self.db = opened
        sqlite3_extended_result_codes(opened, 1)
        sqlite3_busy_timeout(opened, busyTimeoutMs)
        _ = lattice_sqlite_disable_dqs(opened)
        if readOnly {
            try execute("PRAGMA query_only = ON;")
        } else {
            if !Self.isInMemoryPath(path) {
                try execute("PRAGMA journal_mode = WAL;")
                try execute("PRAGMA synchronous = NORMAL;")
            }
            try execute("PRAGMA foreign_keys = OFF;")
        }
    }

    deinit {
        close()
    }

    static func isInMemoryPath(_ path: String) -> Bool {
        path == ":memory:" || path.isEmpty || path.contains("mode=memory")
    }

    func close() {
        if let opened = db {
            sqlite3_close_v2(opened)
            db = nil
        }
    }

    func rawPointer() throws -> OpaquePointer {
        guard let db else { throw SQLiteSyncV2Error.closed }
        return db
    }

    func lastErrorMessage() -> String {
        guard let db, let cStr = sqlite3_errmsg(db) else { return "sqlite error" }
        return String(cString: cStr)
    }

    func execute(_ sql: String) throws {
        let handle = try rawPointer()
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let ext = sqlite3_extended_errcode(handle)
            let msg: String
            if let errPtr {
                msg = String(cString: errPtr)
                sqlite3_free(errPtr)
            } else {
                msg = lastErrorMessage()
            }
            throw SQLiteSyncV2Error.sqlError(code: rc, extendedCode: ext, message: msg, sql: sql)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        let handle = try rawPointer()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            let ext = sqlite3_extended_errcode(handle)
            throw SQLiteSyncV2Error.sqlError(code: rc, extendedCode: ext, message: lastErrorMessage(), sql: sql)
        }
        return SQLiteStatement(stmt: stmt, handle: self, sql: sql)
    }

    func changes() -> Int {
        guard let db else { return 0 }
        return Int(sqlite3_changes(db))
    }
}

private enum SQLiteBindValue {
    case null
    case int64(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

private final class SQLiteStatement {
    private var stmt: OpaquePointer?
    private let handle: SQLiteHandle
    let sql: String

    init(stmt: OpaquePointer, handle: SQLiteHandle, sql: String) {
        self.stmt = stmt
        self.handle = handle
        self.sql = sql
    }

    deinit {
        if let stmt {
            sqlite3_finalize(stmt)
        }
    }

    func bind(_ values: [SQLiteBindValue]) throws {
        guard let stmt else { throw SQLiteSyncV2Error.closed }
        for (idx, val) in values.enumerated() {
            let col = Int32(idx + 1)
            let rc: Int32
            switch val {
            case .null:
                rc = sqlite3_bind_null(stmt, col)
            case .int64(let v):
                rc = sqlite3_bind_int64(stmt, col, v)
            case .double(let d):
                rc = sqlite3_bind_double(stmt, col, d)
            case .text(let s):
                rc = s.withCString { cStr in
                    sqlite3_bind_text(stmt, col, cStr, -1, sqliteTransientDestructor)
                }
            case .blob(let data):
                if data.isEmpty {
                    rc = sqlite3_bind_zeroblob(stmt, col, 0)
                } else {
                    rc = data.withUnsafeBytes { rawBuf in
                        sqlite3_bind_blob(stmt, col, rawBuf.baseAddress, Int32(rawBuf.count), sqliteTransientDestructor)
                    }
                }
            }
            guard rc == SQLITE_OK else {
                let db = try handle.rawPointer()
                throw SQLiteSyncV2Error.sqlError(
                    code: rc,
                    extendedCode: sqlite3_extended_errcode(db),
                    message: handle.lastErrorMessage(),
                    sql: sql
                )
            }
        }
    }

    /// Steps the statement, returning `true` when a row is available (`SQLITE_ROW`) and `false` on `SQLITE_DONE`.
    func step() throws -> Bool {
        guard let stmt else { throw SQLiteSyncV2Error.closed }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        let db = try handle.rawPointer()
        throw SQLiteSyncV2Error.sqlError(
            code: rc,
            extendedCode: sqlite3_extended_errcode(db),
            message: handle.lastErrorMessage(),
            sql: sql
        )
    }

    func run(_ values: [SQLiteBindValue] = []) throws {
        if !values.isEmpty {
            try bind(values)
        }
        _ = try step()
    }

    func isNull(_ col: Int32) -> Bool {
        guard let stmt else { return true }
        return sqlite3_column_type(stmt, col) == SQLITE_NULL
    }

    func int64(_ col: Int32) -> Int64? {
        guard let stmt, !isNull(col) else { return nil }
        return sqlite3_column_int64(stmt, col)
    }

    func double(_ col: Int32) -> Double? {
        guard let stmt, !isNull(col) else { return nil }
        return sqlite3_column_double(stmt, col)
    }

    func text(_ col: Int32) -> String? {
        guard let stmt, !isNull(col), let ptr = sqlite3_column_text(stmt, col) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        if len == 0 { return "" }
        let buf = UnsafeBufferPointer(start: ptr, count: len)
        return String(decoding: buf, as: UTF8.self)
    }

    func blob(_ col: Int32) -> Data? {
        guard let stmt, !isNull(col) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        if len == 0 { return Data() }
        guard let ptr = sqlite3_column_blob(stmt, col) else { return Data() }
        return Data(bytes: ptr, count: len)
    }
}

// MARK: - SQLiteSyncV2Backend

/// Embedded single-file SQLite implementation of `SyncV2Backend` with zero external dependencies.
///
/// Designed for Personal Mac `OrbitalHostService`, LAN `hud-relay`, and deterministic parity
/// testing against `LatticePostgres.PostgresSyncV2Backend`:
/// - **WAL MVCC Snapshot Isolation:** File-backed databases open a dedicated `SQLITE_OPEN_READONLY`
///   snapshot reader for `subscribeOrCatchUp` / `streamBootstrap` so concurrent live writers never
///   corrupt or block in-flight bootstraps (`BEGIN DEFERRED` snapshot = `REPEATABLE READ`).
/// - **3-Branch Catch-Up Gate:** Identical to `PostgresSyncV2Backend` via `CatchUpGateEvaluator`
///   (Branch 1 `client_seq == head_seq` -> 0 bytes even after rolling changelog prune;
///   Branch 2 contiguous `STREAM_TX`; Branch 3 consistent snapshot `BOOTSTRAP_BEGIN..END`).
/// - **Per-Column HLC LWW + Delete-Wins:** Identical `_col_hlcs` 12-byte big-endian slot merge,
///   Delete-Wins over partial `UpdateColumns`, full `InsertObject` resurrection when `hlc > _deleted_hlc`,
///   `SetLink` to-one LWW, `LinkList` fractional `ord COLLATE BINARY`, `UnionUpsert`, `GeoListReplace`,
///   `ScopeEnter`/`ScopeExit`, scoped partial `UNIQUE`, and `AssertCondition` CAS.
public final class SQLiteSyncV2Backend: SyncV2Backend, @unchecked Sendable {
    public let path: String
    public let manifest: LatticeSchemaManifest
    public let configuration: SQLiteSyncV2Configuration
    public let codec: WireV2Codec
    public let clock: HLCClock
    public let hub: SQLiteScopeHub
    public let logger: Logging.Logger

    private let writerDB: SQLiteHandle
    private let writerLock = NIOLock()
    private let usesSeparateReaderSnapshots: Bool

    /// Test-only hook invoked inside a WAL snapshot transaction immediately after `head_seq` is read
    /// and before live tables are scanned, enabling deterministic concurrent-bootstrap parity tests.
    internal let _onSnapshotHeadReadForTesting = NIOLockedValueBox<(@Sendable (String, Int64) async -> Void)?>(nil)

    public init(
        path: String,
        manifest: LatticeSchemaManifest,
        configuration: SQLiteSyncV2Configuration = SQLiteSyncV2Configuration(),
        codec: WireV2Codec = WireV2Codec(),
        hub: SQLiteScopeHub = SQLiteScopeHub(),
        clock: HLCClock? = nil,
        logger: Logging.Logger = Logging.Logger(label: "lattice.sqlite.backend")
    ) throws {
        try manifest.validate()
        if !SQLiteHandle.isInMemoryPath(path) {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        self.path = path
        self.manifest = manifest
        self.configuration = configuration
        self.codec = codec
        self.hub = hub
        self.clock = clock ?? HLCClock(
            actorId: configuration.serverActorId,
            maxFutureDriftMs: configuration.maxFutureDriftMs
        )
        self.logger = logger
        self.usesSeparateReaderSnapshots = !SQLiteHandle.isInMemoryPath(path)
        self.writerDB = try SQLiteHandle(path: path, readOnly: false, busyTimeoutMs: configuration.busyTimeoutMs)
        try migrateSchema()
    }

    public convenience init(
        fileURL: URL,
        manifest: LatticeSchemaManifest,
        configuration: SQLiteSyncV2Configuration = SQLiteSyncV2Configuration(),
        codec: WireV2Codec = WireV2Codec(),
        hub: SQLiteScopeHub = SQLiteScopeHub(),
        clock: HLCClock? = nil,
        logger: Logging.Logger = Logging.Logger(label: "lattice.sqlite.backend")
    ) throws {
        try self.init(
            path: fileURL.path,
            manifest: manifest,
            configuration: configuration,
            codec: codec,
            hub: hub,
            clock: clock,
            logger: logger
        )
    }

    public var serverActorHash: UInt32 {
        clock.actorHash
    }

    public func currentServerHLC() -> HLC {
        clock.tickLocal()
    }

    public func observeClientClock(_ clientHLC: HLC) -> HLC {
        (try? clock.observeRemote(clientHLC, rejectOnExcessDrift: false)) ?? clock.tickLocal()
    }

    public func close() async {
        await hub.stopAll()
        writerLock.withLock {
            writerDB.close()
        }
    }

    // MARK: - Schema DDL Migration

    private func migrateSchema() throws {
        try writerLock.withLock {
            try writerDB.execute("BEGIN IMMEDIATE;")
            do {
                try writerDB.execute("""
                    CREATE TABLE IF NOT EXISTS "lattice_scope_heads" (
                        "tenant_id" TEXT NOT NULL,
                        "scope_key" TEXT NOT NULL,
                        "head_seq" INTEGER NOT NULL DEFAULT 0,
                        "updated_at" REAL NOT NULL,
                        PRIMARY KEY ("tenant_id", "scope_key")
                    ) WITHOUT ROWID;
                    """)

                try writerDB.execute("""
                    CREATE TABLE IF NOT EXISTS "lattice_changelog" (
                        "tenant_id" TEXT NOT NULL,
                        "scope_key" TEXT NOT NULL,
                        "scope_seq" INTEGER NOT NULL,
                        "tx_hlc" INTEGER NOT NULL,
                        "origin_actor" INTEGER NOT NULL,
                        "moved_from_scope" TEXT,
                        "instr_bytes" BLOB NOT NULL,
                        "created_at" REAL NOT NULL,
                        PRIMARY KEY ("tenant_id", "scope_key", "scope_seq")
                    ) WITHOUT ROWID;
                    """)

                try writerDB.execute("""
                    CREATE INDEX IF NOT EXISTS "idx_lattice_changelog_created_at"
                    ON "lattice_changelog" ("created_at");
                    """)

                try writerDB.execute("""
                    CREATE TABLE IF NOT EXISTS "lt_geolist_meta" (
                        "tenant_id" TEXT NOT NULL,
                        "table_name" TEXT NOT NULL,
                        "parent_id" TEXT NOT NULL,
                        "scope_key" TEXT NOT NULL DEFAULT 'default',
                        "_hlc" INTEGER NOT NULL DEFAULT 0,
                        "_actor_hash" INTEGER NOT NULL DEFAULT 0,
                        PRIMARY KEY ("tenant_id", "table_name", "parent_id")
                    ) WITHOUT ROWID;
                    """)

                for model in manifest.models {
                    try createModelTable(model)
                    for link in model.links {
                        try createLinkTable(link)
                    }
                    for geo in model.geoLists {
                        try createGeoListTable(geo)
                    }
                }

                for unionDesc in manifest.unions {
                    try createUnionTable(unionDesc)
                }

                try writerDB.execute("COMMIT;")
            } catch {
                try? writerDB.execute("ROLLBACK;")
                throw error
            }
        }
    }

    private func createModelTable(_ model: LatticeModelDescriptor) throws {
        let qTable = PostgresIdentifier.quoted(model.pgTableName)
        var colDefs: [String] = [
            "\"tenant_id\" TEXT NOT NULL",
            "\"global_id\" TEXT NOT NULL",
            "\"scope_key\" TEXT NOT NULL DEFAULT 'default'",
            "\"_created_hlc\" INTEGER NOT NULL DEFAULT 0",
            "\"_deleted_hlc\" INTEGER NOT NULL DEFAULT 0",
            "\"_col_hlcs\" BLOB NOT NULL DEFAULT X''",
        ]
        for col in model.columns {
            if case .geoBounds = col.type {
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_min_lat")) REAL")
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_max_lat")) REAL")
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_min_lon")) REAL")
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_max_lon")) REAL")
            } else {
                colDefs.append("\(PostgresIdentifier.quoted(col.pgColumnName)) \(Self.sqliteColumnAffinity(for: col.type))")
            }
        }
        colDefs.append("PRIMARY KEY (\"tenant_id\", \"global_id\")")
        try writerDB.execute("CREATE TABLE IF NOT EXISTS \(qTable) (\n    \(colDefs.joined(separator: ",\n    "))\n);")

        let liveIdx = PostgresIdentifier.quoted("idx_\(model.pgTableName)_scope_live")
        try writerDB.execute("""
            CREATE INDEX IF NOT EXISTS \(liveIdx)
            ON \(qTable) ("tenant_id", "scope_key")
            WHERE "_created_hlc" > "_deleted_hlc";
            """)

        for (uqIdx, uq) in model.uniqueConstraints.enumerated() {
            let resolvedCols = try uq.columns.map { name -> String in
                guard let col = model.column(named: name) else {
                    throw SchemaManifestError.unknownUniqueColumn(model: model.name, column: name)
                }
                return PostgresIdentifier.quoted(col.pgColumnName)
            }
            let idxName = uq.name ?? "uq_\(model.pgTableName)_\(uqIdx)"
            let qIdx = PostgresIdentifier.quoted(idxName)
            try writerDB.execute("""
                CREATE UNIQUE INDEX IF NOT EXISTS \(qIdx)
                ON \(qTable) ("tenant_id", "scope_key", \(resolvedCols.joined(separator: ", ")))
                WHERE "_created_hlc" > "_deleted_hlc";
                """)
        }

        for col in model.columns where col.isIndexed {
            if case .geoBounds = col.type { continue }
            let qIdx = PostgresIdentifier.quoted("idx_\(model.pgTableName)_\(col.pgColumnName)")
            try writerDB.execute("""
                CREATE INDEX IF NOT EXISTS \(qIdx)
                ON \(qTable) ("tenant_id", "scope_key", \(PostgresIdentifier.quoted(col.pgColumnName)))
                WHERE "_created_hlc" > "_deleted_hlc";
                """)
        }
    }

    private func createLinkTable(_ link: LatticeLinkDescriptor) throws {
        let qTable = PostgresIdentifier.quoted(link.pgTableName)
        switch link.kind {
        case .toOne:
            try writerDB.execute("""
                CREATE TABLE IF NOT EXISTS \(qTable) (
                    "tenant_id" TEXT NOT NULL,
                    "lhs" TEXT NOT NULL,
                    "rhs" TEXT,
                    "rhs_type" TEXT,
                    "scope_key" TEXT NOT NULL DEFAULT 'default',
                    "_hlc" INTEGER NOT NULL DEFAULT 0,
                    "_actor_hash" INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY ("tenant_id", "lhs")
                ) WITHOUT ROWID;
                """)
            let qIdx = PostgresIdentifier.quoted("idx_\(link.pgTableName)_scope")
            try writerDB.execute("""
                CREATE INDEX IF NOT EXISTS \(qIdx)
                ON \(qTable) ("tenant_id", "scope_key");
                """)
        case .toMany:
            try writerDB.execute("""
                CREATE TABLE IF NOT EXISTS \(qTable) (
                    "tenant_id" TEXT NOT NULL,
                    "global_id" TEXT NOT NULL,
                    "lhs" TEXT NOT NULL,
                    "rhs" TEXT NOT NULL,
                    "rhs_type" TEXT,
                    "scope_key" TEXT NOT NULL DEFAULT 'default',
                    "ord" TEXT COLLATE BINARY NOT NULL DEFAULT '',
                    "_hlc" INTEGER NOT NULL DEFAULT 0,
                    "_actor_hash" INTEGER NOT NULL DEFAULT 0,
                    "_created_hlc" INTEGER NOT NULL DEFAULT 0,
                    "_deleted_hlc" INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY ("tenant_id", "global_id")
                ) WITHOUT ROWID;
                """)
            let qIdx = PostgresIdentifier.quoted("idx_\(link.pgTableName)_order")
            try writerDB.execute("""
                CREATE INDEX IF NOT EXISTS \(qIdx)
                ON \(qTable) ("tenant_id", "scope_key", "lhs", "ord" COLLATE BINARY, "rhs")
                WHERE "_created_hlc" > "_deleted_hlc";
                """)
        }
    }

    private func createUnionTable(_ unionDesc: LatticeUnionDescriptor) throws {
        let qTable = PostgresIdentifier.quoted(unionDesc.pgTableName)
        var colDefs: [String] = [
            "\"tenant_id\" TEXT NOT NULL",
            "\"global_id\" TEXT NOT NULL",
            "\"scope_key\" TEXT NOT NULL DEFAULT 'default'",
            "\"case_tag\" TEXT NOT NULL",
            "\"_hlc\" INTEGER NOT NULL DEFAULT 0",
            "\"_actor_hash\" INTEGER NOT NULL DEFAULT 0",
            "\"_created_hlc\" INTEGER NOT NULL DEFAULT 0",
            "\"_deleted_hlc\" INTEGER NOT NULL DEFAULT 0",
        ]
        for col in unionDesc.payloadColumns {
            if case .geoBounds = col.type {
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_min_lat")) REAL")
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_max_lat")) REAL")
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_min_lon")) REAL")
                colDefs.append("\(PostgresIdentifier.quoted("\(col.pgColumnName)_max_lon")) REAL")
            } else {
                colDefs.append("\(PostgresIdentifier.quoted(col.pgColumnName)) \(Self.sqliteColumnAffinity(for: col.type))")
            }
        }
        colDefs.append("PRIMARY KEY (\"tenant_id\", \"global_id\")")
        try writerDB.execute("CREATE TABLE IF NOT EXISTS \(qTable) (\n    \(colDefs.joined(separator: ",\n    "))\n) WITHOUT ROWID;")
    }

    private func createGeoListTable(_ geo: LatticeGeoListDescriptor) throws {
        let qTable = PostgresIdentifier.quoted(geo.pgTableName)
        try writerDB.execute("""
            CREATE TABLE IF NOT EXISTS \(qTable) (
                "tenant_id" TEXT NOT NULL,
                "parent_id" TEXT NOT NULL,
                "ord_idx" INTEGER NOT NULL,
                "scope_key" TEXT NOT NULL DEFAULT 'default',
                "min_lat" REAL NOT NULL,
                "max_lat" REAL NOT NULL,
                "min_lon" REAL NOT NULL,
                "max_lon" REAL NOT NULL,
                PRIMARY KEY ("tenant_id", "parent_id", "ord_idx")
            ) WITHOUT ROWID;
            """)
        let qIdx = PostgresIdentifier.quoted("idx_\(geo.pgTableName)_scope")
        try writerDB.execute("""
            CREATE INDEX IF NOT EXISTS \(qIdx)
            ON \(qTable) ("tenant_id", "scope_key", "parent_id", "ord_idx");
            """)
    }

    private static func sqliteColumnAffinity(for type: LatticeColumnType) -> String {
        switch type {
        case .int64, .bool: return "INTEGER"
        case .double, .timestamp: return "REAL"
        case .text, .uuid, .jsonb: return "TEXT"
        case .blob, .vector: return "BLOB"
        case .geoBounds: return "REAL"
        }
    }

    // MARK: - Changelog Rolling Retention Pruning

    /// Deletes rolling `lattice_changelog` rows older than `cutoffDate` without modifying
    /// `lattice_scope_heads`, preserving Branch 1 quiet-scope 0-byte reconnects.
    @discardableResult
    public func pruneChangelog(olderThan cutoffDate: Date) async throws -> Int {
        try writerLock.withLock {
            let stmt = try writerDB.prepare("DELETE FROM \"lattice_changelog\" WHERE \"created_at\" < ?;")
            try stmt.run([.double(cutoffDate.timeIntervalSince1970)])
            return writerDB.changes()
        }
    }

    /// Prunes expired changelog rows according to `configuration.changelogRetentionSeconds`.
    @discardableResult
    public func pruneExpiredChangelog(now: Date = Date()) async throws -> Int {
        let cutoff = now.addingTimeInterval(-configuration.changelogRetentionSeconds)
        return try await pruneChangelog(olderThan: cutoff)
    }

    /// Prunes changelog rows `scope_seq <= throughSeq` for a specific scope without modifying `lattice_scope_heads`.
    @discardableResult
    public func pruneChangelog(tenantId: UUID, scopeKey: String, throughSeq: Int64) async throws -> Int {
        try writerLock.withLock {
            let stmt = try writerDB.prepare("""
                DELETE FROM "lattice_changelog"
                WHERE "tenant_id" = ? AND "scope_key" = ? AND "scope_seq" <= ?;
                """)
            try stmt.run([.text(Self.uuidText(tenantId)), .text(scopeKey), .int64(throughSeq)])
            return writerDB.changes()
        }
    }

    /// Returns the number of retained changelog rows for a scope (useful for tests and diagnostics).
    public func retainedChangelogCount(tenantId: UUID, scopeKey: String) async throws -> Int {
        try withReaderHandle { db in
            let stmt = try db.prepare("""
                SELECT COUNT(*) FROM "lattice_changelog"
                WHERE "tenant_id" = ? AND "scope_key" = ?;
                """)
            try stmt.bind([.text(Self.uuidText(tenantId)), .text(scopeKey)])
            if try stmt.step(), let c = stmt.int64(0) {
                return Int(c)
            }
            return 0
        }
    }

    /// Returns the authoritative `head_seq` for a scope (0 if never written).
    public func scopeHeadSeq(tenantId: UUID, scopeKey: String) async throws -> Int64 {
        try withReaderHandle { db in
            try fetchScopeHead(on: db, tenantId: tenantId, scopeKey: scopeKey)
        }
    }

    // MARK: - 3-Branch Catch-Up Gate (`SyncV2Backend`)

    public func subscribeOrCatchUp(
        _ request: SyncV2SubscribeRequest,
        chunkSize: Int = 256
    ) async throws -> CatchUpDecision {
        let effectiveChunkSize = max(1, chunkSize)

        // Fast-path Branch 1 check: if client_seq > 0 && client_seq == head_seq,
        // return immediately transferring 0 bytes without touching lattice_changelog!
        if request.clientSeq > 0 {
            let headSeq = try withReaderHandle { db in
                try fetchScopeHead(on: db, tenantId: request.tenantId, scopeKey: request.scopeKey)
            }
            if request.clientSeq == headSeq {
                return .streamCurrent(watermarkSeq: headSeq)
            }
        }

        // For file-backed WAL databases, open a dedicated read-only snapshot connection so
        // concurrent writers can commit while this snapshot transaction holds a frozen MVCC view.
        if usesSeparateReaderSnapshots {
            let reader = try SQLiteHandle(path: path, readOnly: true, busyTimeoutMs: configuration.busyTimeoutMs)
            defer { reader.close() }

            try reader.execute("BEGIN DEFERRED;")
            do {
                let headSeq = try fetchScopeHead(on: reader, tenantId: request.tenantId, scopeKey: request.scopeKey)

                if let hook = _onSnapshotHeadReadForTesting.withLockedValue({ $0 }) {
                    await hook(request.scopeKey, headSeq)
                }

                if request.clientSeq > 0 && request.clientSeq == headSeq {
                    try reader.execute("COMMIT;")
                    return .streamCurrent(watermarkSeq: headSeq)
                }

                if request.clientSeq > 0 && request.clientSeq < headSeq {
                    let entries = try fetchChangelogEntries(
                        on: reader,
                        tenantId: request.tenantId,
                        scopeKey: request.scopeKey,
                        afterSeq: request.clientSeq
                    )
                    let branch = CatchUpGateEvaluator.classify(
                        clientSeq: request.clientSeq,
                        headSeq: headSeq,
                        retainedSeqsAfterClient: entries.map(\.scopeSeq)
                    )
                    if case .incrementalStream(_, let endSeq) = branch {
                        try reader.execute("COMMIT;")
                        return .incrementalCatchUp(watermarkSeq: endSeq, entries: entries)
                    }
                }

                let snapshot = try readBootstrapSnapshot(
                    on: reader,
                    tenantId: request.tenantId,
                    scopeKey: request.scopeKey,
                    watermarkSeq: headSeq,
                    chunkSize: effectiveChunkSize
                )
                try reader.execute("COMMIT;")
                return .snapshotBootstrap(snapshot)
            } catch {
                try? reader.execute("ROLLBACK;")
                throw error
            }
        } else {
            // In-memory database: single serialized connection guarantees atomic snapshot consistency.
            return try writerLock.withLock {
                try writerDB.execute("BEGIN DEFERRED;")
                do {
                    let headSeq = try fetchScopeHead(on: writerDB, tenantId: request.tenantId, scopeKey: request.scopeKey)
                    if request.clientSeq > 0 && request.clientSeq == headSeq {
                        try writerDB.execute("COMMIT;")
                        return .streamCurrent(watermarkSeq: headSeq)
                    }
                    if request.clientSeq > 0 && request.clientSeq < headSeq {
                        let entries = try fetchChangelogEntries(
                            on: writerDB,
                            tenantId: request.tenantId,
                            scopeKey: request.scopeKey,
                            afterSeq: request.clientSeq
                        )
                        let branch = CatchUpGateEvaluator.classify(
                            clientSeq: request.clientSeq,
                            headSeq: headSeq,
                            retainedSeqsAfterClient: entries.map(\.scopeSeq)
                        )
                        if case .incrementalStream(_, let endSeq) = branch {
                            try writerDB.execute("COMMIT;")
                            return .incrementalCatchUp(watermarkSeq: endSeq, entries: entries)
                        }
                    }
                    let snapshot = try readBootstrapSnapshot(
                        on: writerDB,
                        tenantId: request.tenantId,
                        scopeKey: request.scopeKey,
                        watermarkSeq: headSeq,
                        chunkSize: effectiveChunkSize
                    )
                    try writerDB.execute("COMMIT;")
                    return .snapshotBootstrap(snapshot)
                } catch {
                    try? writerDB.execute("ROLLBACK;")
                    throw error
                }
            }
        }
    }

    public func streamBootstrap(
        tenantId: UUID,
        scopeKey: String,
        chunkSize: Int = 256
    ) -> AsyncThrowingStream<WireV2Frame, any Error> {
        let effectiveChunkSize = max(1, chunkSize)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let decision = try await self.subscribeOrCatchUp(
                        SyncV2SubscribeRequest(tenantId: tenantId, scopeKey: scopeKey, clientSeq: 0),
                        chunkSize: effectiveChunkSize
                    )
                    switch decision {
                    case .snapshotBootstrap(let snapshot):
                        for frame in snapshot.toFrames() {
                            continuation.yield(frame)
                        }
                    case .streamCurrent(let watermarkSeq), .incrementalCatchUp(let watermarkSeq, _):
                        let empty = SyncV2BootstrapSnapshot(
                            scopeKey: scopeKey,
                            watermarkSeq: watermarkSeq,
                            estimatedRows: 0,
                            chunks: []
                        )
                        for frame in empty.toFrames() {
                            continuation.yield(frame)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Live Event Observation & Ephemeral Sideband (`SyncV2Backend`)

    public func observeScopeEvents(
        tenantId: UUID,
        scopeKey: String,
        afterSeq: Int64
    ) async -> AsyncStream<ScopeStreamEvent> {
        let (subId, stream) = await hub.beginSubscribe(tenantId: tenantId, scopeKey: scopeKey, afterSeq: afterSeq)
        let tailEntries = (try? withReaderHandle { db in
            try fetchChangelogEntries(on: db, tenantId: tenantId, scopeKey: scopeKey, afterSeq: afterSeq)
        }) ?? []
        await hub.completeCatchUp(
            tenantId: tenantId,
            scopeKey: scopeKey,
            subscriberId: subId,
            initialEntries: tailEntries
        )
        return stream
    }

    public func relayEphemeralDelta(
        tenantId: UUID,
        scopeKey: String,
        streamId: UUID,
        seq: UInt64,
        payload: Data
    ) async throws {
        await hub.publishEphemeral(
            tenantId: tenantId,
            scopeKey: scopeKey,
            streamId: streamId,
            seq: seq,
            payload: payload
        )
    }

    public func revokeScope(tenantId: UUID, scopeKey: String, reason: String) async {
        await hub.revokeScope(tenantId: tenantId, scopeKey: scopeKey, reason: reason)
    }

    // MARK: - Atomic UPLOAD_TX Applier (`SyncV2Backend`)

    private struct CASConflictInternalError: Error {
        let reason: String
    }

    private struct PolicyViolationInternalError: Error {
        let reason: String
    }

    private struct ScopeMoveRecord {
        let model: LatticeModelDescriptor
        let globalId: UUID
        let fromScope: String
        let toScope: String
    }

    public func applyUploadTransaction(
        _ request: SyncV2UploadRequest
    ) async throws -> SyncV2UploadResult {
        guard !request.scopeKey.isEmpty else {
            return .nack(txId: request.txId, code: .policy, reason: "scopeKey must not be empty")
        }

        // 1. Validate schema references (fail fast with NACK(.schema)).
        if let schemaErr = validateInstructionSchema(request.instructions) {
            return .nack(txId: request.txId, code: .schema, reason: schemaErr)
        }

        // 2. Reject client-uploaded server-synthesized ScopeEnter/ScopeExit instructions.
        //    Clients trigger scope moves by updating colId 0 (`scopeKey`) on a live row owned by request.scopeKey.
        for instr in request.instructions {
            switch instr {
            case .scopeEnter, .scopeExit:
                return .nack(
                    txId: request.txId,
                    code: .policy,
                    reason: "ScopeEnter and ScopeExit are server-synthesized; move rows by updating colId 0 (scopeKey)"
                )
            default:
                break
            }
        }

        // 3. Validate & sanitize ALL HLCs (txHLC, per-instruction HLCs, per-column HLCs, and nested sub-instructions)
        //    against bit-63 corruption (always rejected) and future drift (`clockSkewPolicy`).
        let sanitizedRequest: SyncV2UploadRequest
        let serverHLC: HLC
        do {
            let validated = try validateAndSanitizeHLCs(request: request)
            sanitizedRequest = validated.request
            serverHLC = validated.serverHLC
        } catch let policyErr as PolicyViolationInternalError {
            return .nack(txId: request.txId, code: .policy, reason: policyErr.reason)
        } catch let hlcErr as HLCError {
            return .nack(txId: request.txId, code: .policy, reason: hlcErr.description)
        }

        // 4. Execute atomic SQLite transaction under serialized writer lock.
        let committedOutcome: (primarySeq: Int64, secondarySeqs: [String: Int64], entries: [ScopeChangelogEntry])
        do {
            committedOutcome = try writerLock.withLock {
                try executeUploadTransactionLocked(request: sanitizedRequest)
            }
        } catch let casErr as CASConflictInternalError {
            return .nack(txId: request.txId, code: .casConflict, reason: casErr.reason)
        } catch let policyErr as PolicyViolationInternalError {
            return .nack(txId: request.txId, code: .policy, reason: policyErr.reason)
        } catch let sqlErr as SQLiteSyncV2Error {
            switch sqlErr {
            case .sqlError(let code, let ext, let message, _):
                if ext == sqliteConstraintUnique || ext == sqliteConstraintPrimaryKey || code == SQLITE_CONSTRAINT {
                    return .nack(txId: request.txId, code: .casConflict, reason: "Scoped unique constraint violation: \(message)")
                }
                if code == SQLITE_BUSY || code == SQLITE_LOCKED {
                    return .nack(txId: request.txId, code: .transient, reason: "Database busy: \(message)")
                }
                throw sqlErr
            case .unknownTableId, .unknownColumnId, .typeMismatch:
                return .nack(txId: request.txId, code: .schema, reason: sqlErr.description)
            case .openFailed, .closed:
                throw sqlErr
            }
        }

        // 5. Fan out committed changelog entries to in-process live subscribers AFTER COMMIT.
        await hub.publishCommits(committedOutcome.entries)

        return .ack(
            txId: request.txId,
            scopeSeq: committedOutcome.primarySeq,
            serverHLC: serverHLC,
            secondaryScopeSeqs: committedOutcome.secondarySeqs
        )
    }

    /// Validates and (when `clockSkewPolicy == .clamp`) clamps every HLC inside an upload transaction.
    /// Bit-63-set HLCs are ALWAYS rejected with `PolicyViolationInternalError` to preserve signed 64-bit SQL ordering.
    private func validateAndSanitizeHLCs(
        request: SyncV2UploadRequest
    ) throws -> (request: SyncV2UploadRequest, serverHLC: HLC) {
        let nowMs = HLCClock.systemUnixMs()
        let maxAllowedMs = min(nowMs &+ configuration.maxFutureDriftMs, HLC.maxPhysicalMs)
        let rejectOnDrift = configuration.clockSkewPolicy == .reject
        var maxObservedHLC = HLC.zero

        func check(_ hlc: HLC, label: String) throws -> HLC {
            if (hlc.rawValue & (UInt64(1) << 63)) != 0 {
                throw PolicyViolationInternalError(
                    reason: "Invalid \(label): bit 63 must be 0 for signed 64-bit SQL parity"
                )
            }
            let effective: HLC
            if hlc.physicalMs > maxAllowedMs {
                if rejectOnDrift {
                    throw HLCError.clockSkewExceeded(
                        remoteMs: hlc.physicalMs,
                        localMs: nowMs,
                        maxDriftMs: configuration.maxFutureDriftMs
                    )
                }
                effective = HLC(physicalMs: maxAllowedMs, logical: 0)
            } else {
                effective = hlc
            }
            if effective > maxObservedHLC {
                maxObservedHLC = effective
            }
            return effective
        }

        func sanitizeColumns(_ cols: [WireV2ColumnUpdate]) throws -> [WireV2ColumnUpdate] {
            try cols.map { col in
                let checked = try check(col.colHLC, label: "colHLC(col \(col.colId))")
                return WireV2ColumnUpdate(colId: col.colId, value: col.value, colHLC: checked, actorHash: col.actorHash)
            }
        }

        func sanitizeInstruction(_ instr: WireV2Instruction) throws -> WireV2Instruction {
            switch instr {
            case .insertObject(let tid, let gid, let hlc, let actor, let cols):
                return .insertObject(
                    tableId: tid,
                    globalId: gid,
                    hlc: try check(hlc, label: "InsertObject.hlc"),
                    actorHash: actor,
                    columns: try sanitizeColumns(cols)
                )
            case .updateColumns(let tid, let gid, let cols):
                return .updateColumns(tableId: tid, globalId: gid, columns: try sanitizeColumns(cols))
            case .eraseObject(let tid, let gid, let delHLC, let actor):
                return .eraseObject(
                    tableId: tid,
                    globalId: gid,
                    deletedHLC: try check(delHLC, label: "EraseObject.deletedHLC"),
                    actorHash: actor
                )
            case .setLink(let lid, let lhs, let rhs, let rhsType, let hlc, let actor):
                return .setLink(
                    linkTableId: lid,
                    lhs: lhs,
                    rhs: rhs,
                    rhsTypeId: rhsType,
                    hlc: try check(hlc, label: "SetLink.hlc"),
                    actorHash: actor
                )
            case .linkListInsert(let lid, let gid, let lhs, let rhs, let rhsType, let ord, let hlc, let actor):
                return .linkListInsert(
                    linkTableId: lid,
                    globalId: gid,
                    lhs: lhs,
                    rhs: rhs,
                    rhsTypeId: rhsType,
                    ord: ord,
                    hlc: try check(hlc, label: "LinkListInsert.hlc"),
                    actorHash: actor
                )
            case .linkListMove(let lid, let gid, let lhs, let newOrd, let hlc, let actor):
                return .linkListMove(
                    linkTableId: lid,
                    globalId: gid,
                    lhs: lhs,
                    newOrd: newOrd,
                    hlc: try check(hlc, label: "LinkListMove.hlc"),
                    actorHash: actor
                )
            case .linkListErase(let lid, let gid, let lhs, let delHLC, let actor):
                return .linkListErase(
                    linkTableId: lid,
                    globalId: gid,
                    lhs: lhs,
                    deletedHLC: try check(delHLC, label: "LinkListErase.deletedHLC"),
                    actorHash: actor
                )
            case .unionUpsert(let uid, let gid, let tag, let hlc, let actor, let cols):
                return .unionUpsert(
                    unionTableId: uid,
                    globalId: gid,
                    caseTag: tag,
                    hlc: try check(hlc, label: "UnionUpsert.hlc"),
                    actorHash: actor,
                    columns: try sanitizeColumns(cols)
                )
            case .geoListReplace(let gid, let pid, let hlc, let actor, let boxes):
                return .geoListReplace(
                    geoTableId: gid,
                    parentId: pid,
                    hlc: try check(hlc, label: "GeoListReplace.hlc"),
                    actorHash: actor,
                    boxes: boxes
                )
            case .scopeEnter(let tid, let gid, let from, let enterHLC, let actor, let cols, let subs):
                return .scopeEnter(
                    tableId: tid,
                    globalId: gid,
                    fromScope: from,
                    enterHLC: try check(enterHLC, label: "ScopeEnter.enterHLC"),
                    actorHash: actor,
                    columns: try sanitizeColumns(cols),
                    subInstructions: try subs.map(sanitizeInstruction)
                )
            case .scopeExit(let tid, let gid, let to, let exitHLC, let actor):
                return .scopeExit(
                    tableId: tid,
                    globalId: gid,
                    toScope: to,
                    exitHLC: try check(exitHLC, label: "ScopeExit.exitHLC"),
                    actorHash: actor
                )
            case .assertCondition:
                return instr
            }
        }

        let sanitizedTxHLC = try check(request.txHLC, label: "txHLC")
        let sanitizedInstrs = try request.instructions.map(sanitizeInstruction)
        let serverHLC = try clock.observeRemote(
            maxObservedHLC,
            nowMs: nowMs,
            rejectOnExcessDrift: rejectOnDrift
        )
        let sanitized = SyncV2UploadRequest(
            tenantId: request.tenantId,
            txId: request.txId,
            scopeKey: request.scopeKey,
            txHLC: sanitizedTxHLC,
            originActor: request.originActor,
            instructions: sanitizedInstrs
        )
        return (sanitized, serverHLC)
    }

    private func executeUploadTransactionLocked(
        request: SyncV2UploadRequest
    ) throws -> (primarySeq: Int64, secondarySeqs: [String: Int64], entries: [ScopeChangelogEntry]) {
        try writerDB.execute("BEGIN IMMEDIATE;")
        do {
            // A. Verify strict scope ownership for ALL existing rows targeted by this transaction and
            //    snapshot previous live scopes for rows whose scope_key may change.
            //    A client uploading to `request.scopeKey` may ONLY mutate rows owned by `request.scopeKey`
            //    (cross-scope moves must upload under `request.scopeKey == oldScope` with `colId 0 -> newScope`).
            var previousScopes: [String: String] = [:]
            for instr in request.instructions {
                switch instr {
                case .insertObject(let tableId, let globalId, _, let rowActor, let cols):
                    guard let model = manifest.model(tableId: tableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(tableId)
                    }
                    let effectiveActor = rowActor != 0 ? rowActor : request.originActor
                    let explicitScope = try Self.extractScopeKey(from: cols, defaultActorHash: effectiveActor)
                    if let existing = try fetchExistingRowScope(
                        on: writerDB,
                        model: model,
                        tenantId: request.tenantId,
                        globalId: globalId
                    ) {
                        guard existing.scopeKey == request.scopeKey else {
                            throw PolicyViolationInternalError(
                                reason: "Cross-scope write denied: row \(globalId) in '\(model.name)' does not belong to scope '\(request.scopeKey)'"
                            )
                        }
                        if existing.isAlive {
                            previousScopes["\(tableId):\(globalId.uuidString)"] = existing.scopeKey
                        } else if let explicitScope, explicitScope != request.scopeKey {
                            throw PolicyViolationInternalError(
                                reason: "Resurrecting InsertObject scope_key '\(explicitScope)' must match upload scope '\(request.scopeKey)'"
                            )
                        }
                    } else if let explicitScope, explicitScope != request.scopeKey {
                        throw PolicyViolationInternalError(
                            reason: "InsertObject scope_key '\(explicitScope)' must match upload scope '\(request.scopeKey)'"
                        )
                    }

                case .updateColumns(let tableId, let globalId, let cols):
                    guard let model = manifest.model(tableId: tableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(tableId)
                    }
                    _ = try Self.extractScopeKey(from: cols, defaultActorHash: request.originActor)
                    if let existing = try fetchExistingRowScope(
                        on: writerDB,
                        model: model,
                        tenantId: request.tenantId,
                        globalId: globalId
                    ) {
                        guard existing.scopeKey == request.scopeKey else {
                            throw PolicyViolationInternalError(
                                reason: "Cross-scope update denied: row \(globalId) in '\(model.name)' does not belong to scope '\(request.scopeKey)'"
                            )
                        }
                        if existing.isAlive {
                            previousScopes["\(tableId):\(globalId.uuidString)"] = existing.scopeKey
                        }
                    }

                case .eraseObject(let tableId, let globalId, _, _):
                    guard let model = manifest.model(tableId: tableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(tableId)
                    }
                    if let existing = try fetchExistingRowScope(
                        on: writerDB,
                        model: model,
                        tenantId: request.tenantId,
                        globalId: globalId
                    ) {
                        guard existing.scopeKey == request.scopeKey else {
                            throw PolicyViolationInternalError(
                                reason: "Cross-scope erase denied: row \(globalId) in '\(model.name)' does not belong to scope '\(request.scopeKey)'"
                            )
                        }
                    }

                case .setLink(let linkTableId, let lhs, _, _, _, _):
                    guard let link = manifest.link(tableId: linkTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(linkTableId)
                    }
                    try verifyScopeOwnershipForSideRow(
                        on: writerDB,
                        tableName: link.pgTableName,
                        keyColumn: "lhs",
                        keyId: lhs,
                        ownerModelName: link.ownerModel,
                        ownerId: lhs,
                        tenantId: request.tenantId,
                        expectedScope: request.scopeKey
                    )

                case .linkListInsert(let linkTableId, let globalId, let lhs, _, _, _, _, _),
                     .linkListMove(let linkTableId, let globalId, let lhs, _, _, _),
                     .linkListErase(let linkTableId, let globalId, let lhs, _, _):
                    guard let link = manifest.link(tableId: linkTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(linkTableId)
                    }
                    try verifyScopeOwnershipForSideRow(
                        on: writerDB,
                        tableName: link.pgTableName,
                        keyColumn: "global_id",
                        keyId: globalId,
                        ownerModelName: link.ownerModel,
                        ownerId: lhs,
                        tenantId: request.tenantId,
                        expectedScope: request.scopeKey
                    )

                case .unionUpsert(let unionTableId, let globalId, _, _, _, _):
                    guard let unionDesc = manifest.union(tableId: unionTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(unionTableId)
                    }
                    try verifyScopeOwnershipForSideRow(
                        on: writerDB,
                        tableName: unionDesc.pgTableName,
                        keyColumn: "global_id",
                        keyId: globalId,
                        ownerModelName: nil,
                        ownerId: nil,
                        tenantId: request.tenantId,
                        expectedScope: request.scopeKey
                    )

                case .geoListReplace(let geoTableId, let parentId, _, _, _):
                    guard let geo = manifest.geoList(tableId: geoTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(geoTableId)
                    }
                    try verifyScopeOwnershipForGeoList(
                        on: writerDB,
                        geo: geo,
                        parentId: parentId,
                        tenantId: request.tenantId,
                        expectedScope: request.scopeKey
                    )

                case .scopeEnter, .scopeExit:
                    throw PolicyViolationInternalError(
                        reason: "ScopeEnter and ScopeExit are server-synthesized"
                    )

                case .assertCondition:
                    break
                }
            }

            // B. Evaluate ALL AssertCondition CAS preconditions BEFORE mutating anything.
            //    Strictly scoped to `request.scopeKey` so rows in other scopes are invisible (no read/existence oracle).
            for instr in request.instructions {
                if case .assertCondition(let tableId, let globalId, let colId, let expected) = instr {
                    let matched = try evaluateAssertCondition(
                        on: writerDB,
                        tenantId: request.tenantId,
                        scopeKey: request.scopeKey,
                        tableId: tableId,
                        globalId: globalId,
                        colId: colId,
                        expected: expected
                    )
                    if !matched {
                        throw CASConflictInternalError(
                            reason: "CAS assertion failed on table \(tableId) row \(globalId) col \(colId)"
                        )
                    }
                }
            }

            // C. Apply all data mutations and track scope moves.
            var moves: [ScopeMoveRecord] = []
            var primaryChangelogInstructions: [WireV2Instruction] = []
            let actorInt64 = Int64(request.originActor)

            for instr in request.instructions {
                switch instr {
                case .assertCondition:
                    continue

                case .insertObject(let tableId, let globalId, let rowHLC, let rowActor, let columns):
                    guard let model = manifest.model(tableId: tableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(tableId)
                    }
                    let effectiveHLC = rowHLC.rawValue != 0 ? rowHLC : request.txHLC
                    let effectiveActor = rowActor != 0 ? rowActor : request.originActor
                    let effectiveScope = try Self.extractScopeKey(from: columns, defaultActorHash: effectiveActor) ?? request.scopeKey
                    let rowKey = "\(tableId):\(globalId.uuidString)"
                    let oldScope = previousScopes[rowKey]

                    try applyInsertObject(
                        on: writerDB,
                        tenantId: request.tenantId,
                        model: model,
                        globalId: globalId,
                        scopeKey: effectiveScope,
                        txHLC: effectiveHLC,
                        actorHash: effectiveActor,
                        columns: columns
                    )

                    let currentScope = try fetchExistingLiveScope(
                        on: writerDB,
                        model: model,
                        tenantId: request.tenantId,
                        globalId: globalId
                    )
                    if let currentScope {
                        previousScopes[rowKey] = currentScope
                    }
                    if let oldScope, oldScope != effectiveScope, currentScope == effectiveScope {
                        try migrateOwnedSideTablesScope(
                            on: writerDB,
                            tenantId: request.tenantId,
                            model: model,
                            lhs: globalId,
                            newScopeKey: effectiveScope
                        )
                        moves.append(
                            ScopeMoveRecord(model: model, globalId: globalId, fromScope: oldScope, toScope: effectiveScope)
                        )
                    } else {
                        primaryChangelogInstructions.append(instr)
                    }

                case .updateColumns(let tableId, let globalId, let columns):
                    guard let model = manifest.model(tableId: tableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(tableId)
                    }
                    let rowKey = "\(tableId):\(globalId.uuidString)"
                    let oldScope = previousScopes[rowKey]
                    try applyUpdateColumns(
                        on: writerDB,
                        tenantId: request.tenantId,
                        model: model,
                        globalId: globalId,
                        actorHash: request.originActor,
                        columns: columns
                    )
                    if let oldScope,
                       let newScope = try fetchExistingLiveScope(
                           on: writerDB,
                           model: model,
                           tenantId: request.tenantId,
                           globalId: globalId
                       ),
                       newScope != oldScope {
                        previousScopes[rowKey] = newScope
                        try migrateOwnedSideTablesScope(
                            on: writerDB,
                            tenantId: request.tenantId,
                            model: model,
                            lhs: globalId,
                            newScopeKey: newScope
                        )
                        moves.append(
                            ScopeMoveRecord(model: model, globalId: globalId, fromScope: oldScope, toScope: newScope)
                        )
                    } else {
                        primaryChangelogInstructions.append(instr)
                    }

                case .eraseObject(let tableId, let globalId, let deletedHLC, _):
                    guard let model = manifest.model(tableId: tableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(tableId)
                    }
                    try applyEraseObject(
                        on: writerDB,
                        tenantId: request.tenantId,
                        model: model,
                        globalId: globalId,
                        scopeKey: request.scopeKey,
                        deletedHLC: deletedHLC
                    )
                    primaryChangelogInstructions.append(instr)

                case .setLink(let linkTableId, let lhs, let rhs, let rhsTypeId, let hlc, let linkActor):
                    guard let link = manifest.link(tableId: linkTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(linkTableId)
                    }
                    let effectiveActor = linkActor != 0 ? Int64(linkActor) : actorInt64
                    try applySetLink(
                        on: writerDB,
                        tenantId: request.tenantId,
                        link: link,
                        lhs: lhs,
                        rhs: rhs,
                        rhsType: manifest.rhsTypeName(for: rhsTypeId),
                        scopeKey: request.scopeKey,
                        hlc: hlc,
                        actorHash: effectiveActor
                    )
                    primaryChangelogInstructions.append(instr)

                case .linkListInsert(let linkTableId, let globalId, let lhs, let rhs, let rhsTypeId, let ord, let hlc, let linkActor):
                    guard let link = manifest.link(tableId: linkTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(linkTableId)
                    }
                    let effectiveActor = linkActor != 0 ? Int64(linkActor) : actorInt64
                    try applyLinkListInsert(
                        on: writerDB,
                        tenantId: request.tenantId,
                        link: link,
                        globalId: globalId,
                        lhs: lhs,
                        rhs: rhs,
                        rhsType: manifest.rhsTypeName(for: rhsTypeId),
                        scopeKey: request.scopeKey,
                        ord: ord,
                        hlc: hlc,
                        actorHash: effectiveActor
                    )
                    primaryChangelogInstructions.append(instr)

                case .linkListMove(let linkTableId, let globalId, _, let newOrd, let hlc, let linkActor):
                    guard let link = manifest.link(tableId: linkTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(linkTableId)
                    }
                    let effectiveActor = linkActor != 0 ? Int64(linkActor) : actorInt64
                    try applyLinkListMove(
                        on: writerDB,
                        tenantId: request.tenantId,
                        link: link,
                        globalId: globalId,
                        newOrd: newOrd,
                        hlc: hlc,
                        actorHash: effectiveActor
                    )
                    primaryChangelogInstructions.append(instr)

                case .linkListErase(let linkTableId, let globalId, _, let deletedHLC, _):
                    guard let link = manifest.link(tableId: linkTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(linkTableId)
                    }
                    try applyLinkListErase(
                        on: writerDB,
                        tenantId: request.tenantId,
                        link: link,
                        globalId: globalId,
                        scopeKey: request.scopeKey,
                        deletedHLC: deletedHLC
                    )
                    primaryChangelogInstructions.append(instr)

                case .unionUpsert(let unionTableId, let globalId, let caseTag, let hlc, let uActor, let columns):
                    guard let unionDesc = manifest.union(tableId: unionTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(unionTableId)
                    }
                    let effectiveActor = uActor != 0 ? Int64(uActor) : actorInt64
                    try applyUnionUpsert(
                        on: writerDB,
                        tenantId: request.tenantId,
                        unionDesc: unionDesc,
                        globalId: globalId,
                        scopeKey: request.scopeKey,
                        caseTag: caseTag,
                        columns: columns,
                        hlc: hlc,
                        actorHash: effectiveActor
                    )
                    primaryChangelogInstructions.append(instr)

                case .geoListReplace(let geoTableId, let parentId, let hlc, let gActor, let boxes):
                    guard let geo = manifest.geoList(tableId: geoTableId) else {
                        throw SQLiteSyncV2Error.unknownTableId(geoTableId)
                    }
                    let effectiveActor = gActor != 0 ? Int64(gActor) : actorInt64
                    try applyGeoListReplace(
                        on: writerDB,
                        tenantId: request.tenantId,
                        geo: geo,
                        parentId: parentId,
                        scopeKey: request.scopeKey,
                        boxes: boxes,
                        hlc: hlc,
                        actorHash: effectiveActor
                    )
                    primaryChangelogInstructions.append(instr)

                case .scopeEnter, .scopeExit:
                    throw PolicyViolationInternalError(
                        reason: "ScopeEnter and ScopeExit are server-synthesized"
                    )
                }
            }

            // D. Build per-scope changelog batches (synthesizing ScopeExit + hydrated ScopeEnter on moves).
            var scopeBatches: [String: (movedFrom: String?, instructions: [WireV2Instruction])] = [:]
            if !primaryChangelogInstructions.isEmpty {
                scopeBatches[request.scopeKey] = (nil, primaryChangelogInstructions)
            }

            for move in moves {
                let exitInstr = WireV2Instruction.scopeExit(
                    tableId: move.model.tableId,
                    globalId: move.globalId,
                    toScope: move.toScope,
                    exitHLC: request.txHLC,
                    actorHash: request.originActor
                )
                var fromBatch = scopeBatches[move.fromScope] ?? (move.fromScope, [])
                fromBatch.movedFrom = move.fromScope
                fromBatch.instructions.append(exitInstr)
                scopeBatches[move.fromScope] = fromBatch

                if let enterInstr = try hydrateScopeEnter(
                    on: writerDB,
                    tenantId: request.tenantId,
                    model: move.model,
                    globalId: move.globalId,
                    fromScope: move.fromScope,
                    enterHLC: request.txHLC,
                    actorHash: request.originActor
                ) {
                    var toBatch = scopeBatches[move.toScope] ?? (move.fromScope, [])
                    toBatch.movedFrom = move.fromScope
                    toBatch.instructions.append(enterInstr)
                    scopeBatches[move.toScope] = toBatch
                }
            }

            if scopeBatches[request.scopeKey] == nil {
                scopeBatches[request.scopeKey] = (nil, [])
            }

            // E. Atomically bump `lattice_scope_heads` and append `lattice_changelog`.
            let now = Date()
            var primarySeq: Int64 = 0
            var secondarySeqs: [String: Int64] = [:]
            var committedEntries: [ScopeChangelogEntry] = []

            for scopeKey in scopeBatches.keys.sorted() {
                guard let batch = scopeBatches[scopeKey] else { continue }
                let newSeq = try bumpScopeHead(
                    on: writerDB,
                    tenantId: request.tenantId,
                    scopeKey: scopeKey,
                    now: now
                )
                let instrBytes = try codec.encodeInstructions(batch.instructions)
                try appendChangelogRow(
                    on: writerDB,
                    tenantId: request.tenantId,
                    scopeKey: scopeKey,
                    scopeSeq: newSeq,
                    txHLC: request.txHLC,
                    originActor: request.originActor,
                    movedFromScope: batch.movedFrom,
                    instrBytes: instrBytes,
                    createdAt: now
                )
                committedEntries.append(
                    ScopeChangelogEntry(
                        tenantId: request.tenantId,
                        scopeKey: scopeKey,
                        scopeSeq: newSeq,
                        txHLC: request.txHLC,
                        originActor: request.originActor,
                        movedFromScope: batch.movedFrom,
                        instructionBytes: instrBytes,
                        createdAt: now
                    )
                )
                if scopeKey == request.scopeKey {
                    primarySeq = newSeq
                } else {
                    secondarySeqs[scopeKey] = newSeq
                }
            }

            try writerDB.execute("COMMIT;")
            return (primarySeq, secondarySeqs, committedEntries)
        } catch {
            try? writerDB.execute("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Instruction Schema Validation

    private func validateInstructionSchema(_ instructions: [WireV2Instruction]) -> String? {
        for instr in instructions {
            switch instr {
            case .insertObject(let tableId, _, _, _, let cols),
                 .updateColumns(let tableId, _, let cols):
                guard let model = manifest.model(tableId: tableId) else {
                    return "Unknown model tableId \(tableId)"
                }
                for col in cols where col.colId != 0 {
                    guard col.colId <= UInt32(UInt16.max),
                          model.column(id: UInt16(col.colId)) != nil else {
                        return "Unknown column id \(col.colId) on model '\(model.name)'"
                    }
                }
            case .eraseObject(let tableId, _, _, _),
                 .scopeExit(let tableId, _, _, _, _):
                guard manifest.model(tableId: tableId) != nil else {
                    return "Unknown model tableId \(tableId)"
                }
            case .setLink(let linkId, _, _, _, _, _):
                guard let link = manifest.link(tableId: linkId), link.kind == .toOne else {
                    return "Unknown or non-toOne link tableId \(linkId)"
                }
            case .linkListInsert(let linkId, _, _, _, _, _, _, _),
                 .linkListMove(let linkId, _, _, _, _, _),
                 .linkListErase(let linkId, _, _, _, _):
                guard let link = manifest.link(tableId: linkId), link.kind == .toMany else {
                    return "Unknown or non-toMany link tableId \(linkId)"
                }
            case .unionUpsert(let unionId, _, _, _, _, let cols):
                guard let unionDesc = manifest.union(tableId: unionId) else {
                    return "Unknown union tableId \(unionId)"
                }
                for col in cols {
                    guard col.colId <= UInt32(UInt16.max),
                          unionDesc.payloadColumns.contains(where: { $0.id == UInt16(col.colId) }) else {
                        return "Unknown payload column id \(col.colId) on union '\(unionDesc.name)'"
                    }
                }
            case .geoListReplace(let geoId, _, _, _, _):
                guard manifest.geoList(tableId: geoId) != nil else {
                    return "Unknown geo-list tableId \(geoId)"
                }
            case .scopeEnter(let tableId, _, _, _, _, let cols, let subInstructions):
                guard let model = manifest.model(tableId: tableId) else {
                    return "Unknown model tableId \(tableId)"
                }
                for col in cols where col.colId != 0 {
                    guard col.colId <= UInt32(UInt16.max),
                          model.column(id: UInt16(col.colId)) != nil else {
                        return "Unknown column id \(col.colId) on model '\(model.name)'"
                    }
                }
                if let nestedErr = validateInstructionSchema(subInstructions) {
                    return nestedErr
                }
            case .assertCondition(let tableId, _, let colId, _):
                guard let model = manifest.model(tableId: tableId) else {
                    return "Unknown model tableId \(tableId)"
                }
                if colId != 0 {
                    guard colId <= UInt32(UInt16.max),
                          model.column(id: UInt16(colId)) != nil else {
                        return "Unknown column id \(colId) on model '\(model.name)'"
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Scope Head & Changelog Queries

    private func withReaderHandle<T>(_ body: (SQLiteHandle) throws -> T) throws -> T {
        if usesSeparateReaderSnapshots {
            let reader = try SQLiteHandle(path: path, readOnly: true, busyTimeoutMs: configuration.busyTimeoutMs)
            defer { reader.close() }
            return try body(reader)
        } else {
            return try writerLock.withLock {
                try body(writerDB)
            }
        }
    }

    private func fetchScopeHead(on db: SQLiteHandle, tenantId: UUID, scopeKey: String) throws -> Int64 {
        let stmt = try db.prepare("""
            SELECT "head_seq" FROM "lattice_scope_heads"
            WHERE "tenant_id" = ? AND "scope_key" = ?;
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(scopeKey)])
        if try stmt.step(), let seq = stmt.int64(0) {
            return seq
        }
        return 0
    }

    private func bumpScopeHead(
        on db: SQLiteHandle,
        tenantId: UUID,
        scopeKey: String,
        now: Date
    ) throws -> Int64 {
        let tenantText = Self.uuidText(tenantId)
        let ts = now.timeIntervalSince1970
        let ins = try db.prepare("""
            INSERT INTO "lattice_scope_heads" ("tenant_id", "scope_key", "head_seq", "updated_at")
            VALUES (?, ?, 1, ?)
            ON CONFLICT ("tenant_id", "scope_key") DO UPDATE SET
                "head_seq" = "lattice_scope_heads"."head_seq" + 1,
                "updated_at" = excluded."updated_at"
            RETURNING "head_seq";
            """)
        try ins.bind([.text(tenantText), .text(scopeKey), .double(ts)])
        if try ins.step(), let seq = ins.int64(0) {
            return seq
        }
        return 1
    }

    private func appendChangelogRow(
        on db: SQLiteHandle,
        tenantId: UUID,
        scopeKey: String,
        scopeSeq: Int64,
        txHLC: HLC,
        originActor: UInt32,
        movedFromScope: String?,
        instrBytes: Data,
        createdAt: Date
    ) throws {
        let stmt = try db.prepare("""
            INSERT INTO "lattice_changelog" (
                "tenant_id", "scope_key", "scope_seq", "tx_hlc",
                "origin_actor", "moved_from_scope", "instr_bytes", "created_at"
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """)
        try stmt.run([
            .text(Self.uuidText(tenantId)),
            .text(scopeKey),
            .int64(scopeSeq),
            .int64(txHLC.signedInt64),
            .int64(Int64(originActor)),
            movedFromScope.map(SQLiteBindValue.text) ?? .null,
            .blob(instrBytes),
            .double(createdAt.timeIntervalSince1970),
        ])
    }

    private func fetchChangelogEntries(
        on db: SQLiteHandle,
        tenantId: UUID,
        scopeKey: String,
        afterSeq: Int64
    ) throws -> [ScopeChangelogEntry] {
        let stmt = try db.prepare("""
            SELECT "scope_seq", "tx_hlc", "origin_actor", "moved_from_scope", "instr_bytes", "created_at"
            FROM "lattice_changelog"
            WHERE "tenant_id" = ? AND "scope_key" = ? AND "scope_seq" > ?
            ORDER BY "scope_seq" ASC;
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(scopeKey), .int64(afterSeq)])
        var out: [ScopeChangelogEntry] = []
        while try stmt.step() {
            let seq = stmt.int64(0) ?? 0
            let hlc = HLC(signedInt64: stmt.int64(1) ?? 0)
            let actor = UInt32(truncatingIfNeeded: stmt.int64(2) ?? 0)
            let movedFrom = stmt.text(3)
            let instrBytes = stmt.blob(4) ?? Data()
            let createdAt = stmt.double(5).map { Date(timeIntervalSince1970: $0) }
            out.append(
                ScopeChangelogEntry(
                    tenantId: tenantId,
                    scopeKey: scopeKey,
                    scopeSeq: seq,
                    txHLC: hlc,
                    originActor: actor,
                    movedFromScope: movedFrom,
                    instructionBytes: instrBytes,
                    createdAt: createdAt
                )
            )
        }
        return out
    }

    // MARK: - Model Row LWW Storage Helpers

    private struct StoredModelRow {
        var scopeKey: String
        var createdHLC: HLC
        var deletedHLC: HLC
        var colHLCs: ColumnHLCVector
        var values: [UInt16: WireV2Value]

        var isAlive: Bool { createdHLC > deletedHLC }
    }

    private func fetchModelRow(
        on db: SQLiteHandle,
        model: LatticeModelDescriptor,
        tenantId: UUID,
        globalId: UUID
    ) throws -> StoredModelRow? {
        let qTable = PostgresIdentifier.quoted(model.pgTableName)
        let selectCols = ["\"scope_key\"", "\"_created_hlc\"", "\"_deleted_hlc\"", "\"_col_hlcs\""]
            + model.columns.flatMap(Self.selectColumnNames)
        let stmt = try db.prepare("""
            SELECT \(selectCols.joined(separator: ", "))
            FROM \(qTable)
            WHERE "tenant_id" = ? AND "global_id" = ?;
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(Self.uuidText(globalId))])
        guard try stmt.step() else { return nil }
        let scopeKey = stmt.text(0) ?? "default"
        let createdHLC = HLC(signedInt64: stmt.int64(1) ?? 0)
        let deletedHLC = HLC(signedInt64: stmt.int64(2) ?? 0)
        let colHLCData = stmt.blob(3) ?? Data()
        let hlcVec = try ColumnHLCVector(bytes: Array(colHLCData))
        var cursor: Int32 = 4
        var values: [UInt16: WireV2Value] = [:]
        for col in model.columns {
            values[col.id] = Self.readColumnValue(col, from: stmt, cursor: &cursor)
        }
        return StoredModelRow(
            scopeKey: scopeKey,
            createdHLC: createdHLC,
            deletedHLC: deletedHLC,
            colHLCs: hlcVec,
            values: values
        )
    }

    private func writeModelRow(
        on db: SQLiteHandle,
        model: LatticeModelDescriptor,
        tenantId: UUID,
        globalId: UUID,
        row: StoredModelRow
    ) throws {
        let qTable = PostgresIdentifier.quoted(model.pgTableName)
        var colNames: [String] = [
            "\"tenant_id\"", "\"global_id\"", "\"scope_key\"",
            "\"_created_hlc\"", "\"_deleted_hlc\"", "\"_col_hlcs\"",
        ]
        var binds: [SQLiteBindValue] = [
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(globalId)),
            .text(row.scopeKey),
            .int64(row.createdHLC.signedInt64),
            .int64(row.deletedHLC.signedInt64),
            .blob(Data(row.colHLCs.encodeBytes())),
        ]
        for col in model.columns {
            let val = row.values[col.id] ?? .null
            if case .geoBounds = col.type {
                colNames.append(contentsOf: Self.selectColumnNames(for: col))
                switch val {
                case .null:
                    binds.append(contentsOf: [.null, .null, .null, .null])
                case .geoBounds(let b):
                    binds.append(contentsOf: [.double(b.minLat), .double(b.maxLat), .double(b.minLon), .double(b.maxLon)])
                default:
                    throw SQLiteSyncV2Error.typeMismatch(column: col.name, expected: "geoBounds", got: val)
                }
            } else {
                colNames.append(PostgresIdentifier.quoted(col.pgColumnName))
                binds.append(try Self.bindColumnValue(val, column: col))
            }
        }
        let placeholders = Array(repeating: "?", count: colNames.count).joined(separator: ", ")
        let updateCols = colNames.dropFirst(2).map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        let stmt = try db.prepare("""
            INSERT INTO \(qTable) (\(colNames.joined(separator: ", ")))
            VALUES (\(placeholders))
            ON CONFLICT ("tenant_id", "global_id") DO UPDATE SET \(updateCols);
            """)
        try stmt.run(binds)
    }

    private func fetchExistingRowScope(
        on db: SQLiteHandle,
        model: LatticeModelDescriptor,
        tenantId: UUID,
        globalId: UUID
    ) throws -> (scopeKey: String, isAlive: Bool)? {
        let qTable = PostgresIdentifier.quoted(model.pgTableName)
        let stmt = try db.prepare("""
            SELECT "scope_key", "_created_hlc", "_deleted_hlc" FROM \(qTable)
            WHERE "tenant_id" = ? AND "global_id" = ?;
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(Self.uuidText(globalId))])
        guard try stmt.step(), let scope = stmt.text(0) else { return nil }
        let created = HLC(signedInt64: stmt.int64(1) ?? 0)
        let deleted = HLC(signedInt64: stmt.int64(2) ?? 0)
        return (scope, created > deleted)
    }

    private func verifyScopeOwnershipForSideRow(
        on db: SQLiteHandle,
        tableName: String,
        keyColumn: String,
        keyId: UUID,
        ownerModelName: String?,
        ownerId: UUID?,
        tenantId: UUID,
        expectedScope: String
    ) throws {
        let qTable = PostgresIdentifier.quoted(tableName)
        let qKey = PostgresIdentifier.quoted(keyColumn)
        let stmt = try db.prepare("""
            SELECT "scope_key" FROM \(qTable)
            WHERE "tenant_id" = ? AND \(qKey) = ?;
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(Self.uuidText(keyId))])
        if try stmt.step(), let existingScope = stmt.text(0), existingScope != expectedScope {
            throw PolicyViolationInternalError(
                reason: "Cross-scope write denied: side row \(keyId) in '\(tableName)' does not belong to scope '\(expectedScope)'"
            )
        }
        if let ownerModelName, let ownerId, let ownerModel = manifest.model(named: ownerModelName),
           let ownerRow = try fetchExistingRowScope(on: db, model: ownerModel, tenantId: tenantId, globalId: ownerId),
           ownerRow.scopeKey != expectedScope {
            throw PolicyViolationInternalError(
                reason: "Cross-scope write denied: owner \(ownerId) in '\(ownerModel.name)' does not belong to scope '\(expectedScope)'"
            )
        }
    }

    private func verifyScopeOwnershipForGeoList(
        on db: SQLiteHandle,
        geo: LatticeGeoListDescriptor,
        parentId: UUID,
        tenantId: UUID,
        expectedScope: String
    ) throws {
        let stmt = try db.prepare("""
            SELECT "scope_key" FROM "lt_geolist_meta"
            WHERE "tenant_id" = ? AND "table_name" = ? AND "parent_id" = ?;
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(geo.pgTableName), .text(Self.uuidText(parentId))])
        if try stmt.step(), let existingScope = stmt.text(0), existingScope != expectedScope {
            throw PolicyViolationInternalError(
                reason: "Cross-scope write denied: geo-list \(parentId) in '\(geo.pgTableName)' does not belong to scope '\(expectedScope)'"
            )
        }
        if let ownerModel = manifest.model(named: geo.ownerModel),
           let ownerRow = try fetchExistingRowScope(on: db, model: ownerModel, tenantId: tenantId, globalId: parentId),
           ownerRow.scopeKey != expectedScope {
            throw PolicyViolationInternalError(
                reason: "Cross-scope write denied: owner \(parentId) in '\(ownerModel.name)' does not belong to scope '\(expectedScope)'"
            )
        }
    }

    private func fetchExistingLiveScope(
        on db: SQLiteHandle,
        model: LatticeModelDescriptor,
        tenantId: UUID,
        globalId: UUID
    ) throws -> String? {
        let qTable = PostgresIdentifier.quoted(model.pgTableName)
        let stmt = try db.prepare("""
            SELECT "scope_key" FROM \(qTable)
            WHERE "tenant_id" = ? AND "global_id" = ? AND "_created_hlc" > "_deleted_hlc";
            """)
        try stmt.bind([.text(Self.uuidText(tenantId)), .text(Self.uuidText(globalId))])
        guard try stmt.step() else { return nil }
        return stmt.text(0)
    }

    private func evaluateAssertCondition(
        on db: SQLiteHandle,
        tenantId: UUID,
        scopeKey: String,
        tableId: UInt32,
        globalId: UUID,
        colId: UInt32,
        expected: WireV2Value
    ) throws -> Bool {
        guard let model = manifest.model(tableId: tableId) else {
            throw SQLiteSyncV2Error.unknownTableId(tableId)
        }
        // Strictly filter by `row.scopeKey == scopeKey` so rows in unauthorized scopes are completely
        // invisible (returning identical CAS failure as non-existent rows — zero existence/value oracle).
        guard let row = try fetchModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId),
              row.isAlive,
              row.scopeKey == scopeKey else {
            return false
        }
        if colId == 0 {
            return WireV2Value.string(row.scopeKey) == expected
        }
        guard colId <= UInt32(UInt16.max), let col = model.column(id: UInt16(colId)) else {
            throw SQLiteSyncV2Error.unknownColumnId(table: model.name, colId: colId)
        }
        let actual = row.values[col.id] ?? .null
        return actual == expected
    }

    private func applyInsertObject(
        on db: SQLiteHandle,
        tenantId: UUID,
        model: LatticeModelDescriptor,
        globalId: UUID,
        scopeKey: String,
        txHLC: HLC,
        actorHash: UInt32,
        columns: [WireV2ColumnUpdate]
    ) throws {
        var bestScopeUpd: WireV2ColumnUpdate?
        var updateByColId: [UInt16: WireV2ColumnUpdate] = [:]
        for upd in columns {
            let updActor = upd.actorHash != 0 ? upd.actorHash : actorHash
            let updStamp = HLCStamp(hlc: upd.colHLC, actorHash: updActor)
            if upd.colId == 0 {
                if let prev = bestScopeUpd {
                    let prevActor = prev.actorHash != 0 ? prev.actorHash : actorHash
                    if updStamp > HLCStamp(hlc: prev.colHLC, actorHash: prevActor) {
                        bestScopeUpd = upd
                    }
                } else {
                    bestScopeUpd = upd
                }
            } else {
                let key = UInt16(upd.colId)
                if let prev = updateByColId[key] {
                    let prevActor = prev.actorHash != 0 ? prev.actorHash : actorHash
                    if updStamp > HLCStamp(hlc: prev.colHLC, actorHash: prevActor) {
                        updateByColId[key] = upd
                    }
                } else {
                    updateByColId[key] = upd
                }
            }
        }
        let scopeHLC = bestScopeUpd?.colHLC ?? txHLC
        let scopeActor = (bestScopeUpd?.actorHash ?? 0) != 0 ? bestScopeUpd!.actorHash : actorHash
        let scopeStamp = HLCStamp(hlc: scopeHLC, actorHash: scopeActor)

        if var existing = try fetchModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId) {
            let isResurrecting = (existing.createdHLC <= existing.deletedHLC) && (txHLC > existing.deletedHLC)
            if txHLC > existing.createdHLC {
                existing.createdHLC = txHLC
            }
            if isResurrecting {
                existing.scopeKey = scopeKey
                var freshHLCs = ColumnHLCVector(slotCount: model.hlcSlotCount)
                freshHLCs.set(scopeStamp, at: 0)
                var freshValues: [UInt16: WireV2Value] = [:]
                for col in model.columns {
                    if let upd = updateByColId[col.id] {
                        let colActor = upd.actorHash != 0 ? upd.actorHash : actorHash
                        freshValues[col.id] = upd.value
                        freshHLCs.set(HLCStamp(hlc: upd.colHLC, actorHash: colActor), at: Int(col.id))
                    } else {
                        // Omitted columns reset to NULL on resurrection with HLCStamp.zero so
                        // subsequent explicit updates win cleanly (parity with LatticeCore & LatticePostgres).
                        freshValues[col.id] = .null
                        freshHLCs.set(.zero, at: Int(col.id))
                    }
                }
                existing.values = freshValues
                existing.colHLCs = freshHLCs
            } else if txHLC > existing.deletedHLC {
                if scopeHLC > existing.deletedHLC && scopeStamp > existing.colHLCs.stamp(at: 0) {
                    existing.scopeKey = scopeKey
                    existing.colHLCs.set(scopeStamp, at: 0)
                }
                // On a live row, only merge columns explicitly present in `InsertObject` —
                // omitted columns carry HLC 0 and never stomp existing live fields!
                for col in model.columns {
                    guard let upd = updateByColId[col.id] else { continue }
                    let colActor = upd.actorHash != 0 ? upd.actorHash : actorHash
                    let incoming = HLCStamp(hlc: upd.colHLC, actorHash: colActor)
                    if upd.colHLC > existing.deletedHLC && incoming > existing.colHLCs.stamp(at: Int(col.id)) {
                        existing.values[col.id] = upd.value
                        existing.colHLCs.set(incoming, at: Int(col.id))
                    }
                }
            }
            try writeModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId, row: existing)
        } else {
            var hlcVec = ColumnHLCVector(slotCount: model.hlcSlotCount)
            hlcVec.set(scopeStamp, at: 0)
            var values: [UInt16: WireV2Value] = [:]
            for col in model.columns {
                if let upd = updateByColId[col.id] {
                    let colActor = upd.actorHash != 0 ? upd.actorHash : actorHash
                    values[col.id] = upd.value
                    hlcVec.set(HLCStamp(hlc: upd.colHLC, actorHash: colActor), at: Int(col.id))
                } else {
                    values[col.id] = .null
                    hlcVec.set(.zero, at: Int(col.id))
                }
            }
            let row = StoredModelRow(
                scopeKey: scopeKey,
                createdHLC: txHLC,
                deletedHLC: .zero,
                colHLCs: hlcVec,
                values: values
            )
            try writeModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId, row: row)
        }
    }

    private func applyUpdateColumns(
        on db: SQLiteHandle,
        tenantId: UUID,
        model: LatticeModelDescriptor,
        globalId: UUID,
        actorHash: UInt32,
        columns: [WireV2ColumnUpdate]
    ) throws {
        guard !columns.isEmpty else { return }
        // CRITICAL: Delete-Wins over partial updates — never mutate or resurrect a tombstoned/missing row!
        guard var existing = try fetchModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId),
              existing.isAlive else {
            return
        }
        for upd in columns {
            let colActor = upd.actorHash != 0 ? upd.actorHash : actorHash
            let incoming = HLCStamp(hlc: upd.colHLC, actorHash: colActor)
            guard upd.colHLC > existing.deletedHLC,
                  incoming > existing.colHLCs.stamp(at: Int(upd.colId)) else {
                continue
            }
            if upd.colId == 0 {
                guard case .string(let newScope) = upd.value else {
                    throw SQLiteSyncV2Error.typeMismatch(column: "scope_key", expected: "string", got: upd.value)
                }
                guard !newScope.isEmpty else {
                    throw PolicyViolationInternalError(reason: "scope_key (colId 0) must not be empty")
                }
                existing.scopeKey = newScope
                existing.colHLCs.set(incoming, at: 0)
            } else {
                guard upd.colId <= UInt32(UInt16.max), let col = model.column(id: UInt16(upd.colId)) else {
                    throw SQLiteSyncV2Error.unknownColumnId(table: model.name, colId: upd.colId)
                }
                // Validate value compatibility before writing
                if case .geoBounds = col.type {
                    switch upd.value {
                    case .null, .geoBounds: break
                    default: throw SQLiteSyncV2Error.typeMismatch(column: col.name, expected: "geoBounds", got: upd.value)
                    }
                } else {
                    _ = try Self.bindColumnValue(upd.value, column: col)
                }
                existing.values[col.id] = upd.value
                existing.colHLCs.set(incoming, at: Int(col.id))
            }
        }
        try writeModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId, row: existing)
    }

    private func applyEraseObject(
        on db: SQLiteHandle,
        tenantId: UUID,
        model: LatticeModelDescriptor,
        globalId: UUID,
        scopeKey: String,
        deletedHLC: HLC
    ) throws {
        let qTable = PostgresIdentifier.quoted(model.pgTableName)
        let stmt = try db.prepare("""
            INSERT INTO \(qTable) ("tenant_id", "global_id", "scope_key", "_created_hlc", "_deleted_hlc", "_col_hlcs")
            VALUES (?, ?, ?, 0, ?, X'')
            ON CONFLICT ("tenant_id", "global_id") DO UPDATE SET
                "_deleted_hlc" = MAX(\(qTable)."_deleted_hlc", excluded."_deleted_hlc");
            """)
        try stmt.run([
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(globalId)),
            .text(scopeKey),
            .int64(deletedHLC.signedInt64),
        ])
    }

    // MARK: - Link / Union / GeoList Appliers

    private func applySetLink(
        on db: SQLiteHandle,
        tenantId: UUID,
        link: LatticeLinkDescriptor,
        lhs: UUID,
        rhs: UUID?,
        rhsType: String?,
        scopeKey: String,
        hlc: HLC,
        actorHash: Int64
    ) throws {
        let qTable = PostgresIdentifier.quoted(link.pgTableName)
        let stmt = try db.prepare("""
            INSERT INTO \(qTable) ("tenant_id", "lhs", "rhs", "rhs_type", "scope_key", "_hlc", "_actor_hash")
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT ("tenant_id", "lhs") DO UPDATE SET
                "rhs" = excluded."rhs",
                "rhs_type" = excluded."rhs_type",
                "scope_key" = excluded."scope_key",
                "_hlc" = excluded."_hlc",
                "_actor_hash" = excluded."_actor_hash"
            WHERE excluded."_hlc" > \(qTable)."_hlc"
               OR (excluded."_hlc" = \(qTable)."_hlc" AND excluded."_actor_hash" > \(qTable)."_actor_hash");
            """)
        try stmt.run([
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(lhs)),
            rhs.map { .text(Self.uuidText($0)) } ?? .null,
            rhsType.map(SQLiteBindValue.text) ?? .null,
            .text(scopeKey),
            .int64(hlc.signedInt64),
            .int64(actorHash),
        ])
    }

    private func applyLinkListInsert(
        on db: SQLiteHandle,
        tenantId: UUID,
        link: LatticeLinkDescriptor,
        globalId: UUID,
        lhs: UUID,
        rhs: UUID,
        rhsType: String?,
        scopeKey: String,
        ord: String,
        hlc: HLC,
        actorHash: Int64
    ) throws {
        let qTable = PostgresIdentifier.quoted(link.pgTableName)
        let hlcVal = hlc.signedInt64
        let isResurrecting = """
            (\(qTable)."_created_hlc" <= \(qTable)."_deleted_hlc" AND excluded."_created_hlc" > \(qTable)."_deleted_hlc")
            """
        let wins = """
            (\(isResurrecting)
             OR (excluded."_hlc" > \(qTable)."_deleted_hlc"
                 AND (excluded."_hlc" > \(qTable)."_hlc"
                      OR (excluded."_hlc" = \(qTable)."_hlc" AND excluded."_actor_hash" > \(qTable)."_actor_hash"))))
            """
        let stmt = try db.prepare("""
            INSERT INTO \(qTable) (
                "tenant_id", "global_id", "lhs", "rhs", "rhs_type",
                "scope_key", "ord", "_hlc", "_actor_hash", "_created_hlc", "_deleted_hlc"
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
            ON CONFLICT ("tenant_id", "global_id") DO UPDATE SET
                "_created_hlc" = MAX(\(qTable)."_created_hlc", excluded."_created_hlc"),
                "lhs" = CASE WHEN \(wins) THEN excluded."lhs" ELSE \(qTable)."lhs" END,
                "rhs" = CASE WHEN \(wins) THEN excluded."rhs" ELSE \(qTable)."rhs" END,
                "rhs_type" = CASE WHEN \(wins) THEN excluded."rhs_type" ELSE \(qTable)."rhs_type" END,
                "scope_key" = CASE WHEN \(wins) THEN excluded."scope_key" ELSE \(qTable)."scope_key" END,
                "ord" = CASE WHEN \(wins) THEN excluded."ord" ELSE \(qTable)."ord" END,
                "_hlc" = CASE WHEN \(wins) THEN excluded."_hlc" ELSE \(qTable)."_hlc" END,
                "_actor_hash" = CASE WHEN \(wins) THEN excluded."_actor_hash" ELSE \(qTable)."_actor_hash" END;
            """)
        try stmt.run([
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(globalId)),
            .text(Self.uuidText(lhs)),
            .text(Self.uuidText(rhs)),
            rhsType.map(SQLiteBindValue.text) ?? .null,
            .text(scopeKey),
            .text(ord),
            .int64(hlcVal),
            .int64(actorHash),
            .int64(hlcVal),
        ])
    }

    private func applyLinkListMove(
        on db: SQLiteHandle,
        tenantId: UUID,
        link: LatticeLinkDescriptor,
        globalId: UUID,
        newOrd: String,
        hlc: HLC,
        actorHash: Int64
    ) throws {
        let qTable = PostgresIdentifier.quoted(link.pgTableName)
        let stmt = try db.prepare("""
            UPDATE \(qTable)
            SET "ord" = ?, "_hlc" = ?, "_actor_hash" = ?
            WHERE "tenant_id" = ?
              AND "global_id" = ?
              AND "_created_hlc" > "_deleted_hlc"
              AND ? > "_deleted_hlc"
              AND (? > "_hlc" OR (? = "_hlc" AND ? > "_actor_hash"));
            """)
        let hlcVal = hlc.signedInt64
        try stmt.run([
            .text(newOrd),
            .int64(hlcVal),
            .int64(actorHash),
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(globalId)),
            .int64(hlcVal),
            .int64(hlcVal),
            .int64(hlcVal),
            .int64(actorHash),
        ])
    }

    private func applyLinkListErase(
        on db: SQLiteHandle,
        tenantId: UUID,
        link: LatticeLinkDescriptor,
        globalId: UUID,
        scopeKey: String,
        deletedHLC: HLC
    ) throws {
        let qTable = PostgresIdentifier.quoted(link.pgTableName)
        let zeroUUID = "00000000-0000-0000-0000-000000000000"
        let stmt = try db.prepare("""
            INSERT INTO \(qTable) (
                "tenant_id", "global_id", "lhs", "rhs", "scope_key",
                "ord", "_hlc", "_actor_hash", "_created_hlc", "_deleted_hlc"
            ) VALUES (?, ?, ?, ?, ?, '', 0, 0, 0, ?)
            ON CONFLICT ("tenant_id", "global_id") DO UPDATE SET
                "_deleted_hlc" = MAX(\(qTable)."_deleted_hlc", excluded."_deleted_hlc");
            """)
        try stmt.run([
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(globalId)),
            .text(zeroUUID),
            .text(zeroUUID),
            .text(scopeKey),
            .int64(deletedHLC.signedInt64),
        ])
    }

    private func applyUnionUpsert(
        on db: SQLiteHandle,
        tenantId: UUID,
        unionDesc: LatticeUnionDescriptor,
        globalId: UUID,
        scopeKey: String,
        caseTag: String,
        columns: [WireV2ColumnUpdate],
        hlc: HLC,
        actorHash: Int64
    ) throws {
        let qTable = PostgresIdentifier.quoted(unionDesc.pgTableName)
        var colMap: [UInt16: WireV2ColumnUpdate] = [:]
        let defaultActor = UInt32(truncatingIfNeeded: actorHash)
        for c in columns {
            let key = UInt16(c.colId)
            let cStamp = HLCStamp(hlc: c.colHLC, actorHash: c.actorHash != 0 ? c.actorHash : defaultActor)
            if let prev = colMap[key] {
                let pStamp = HLCStamp(hlc: prev.colHLC, actorHash: prev.actorHash != 0 ? prev.actorHash : defaultActor)
                if cStamp > pStamp { colMap[key] = c }
            } else {
                colMap[key] = c
            }
        }
        var insertCols = [
            "\"tenant_id\"", "\"global_id\"", "\"scope_key\"", "\"case_tag\"",
            "\"_hlc\"", "\"_actor_hash\"", "\"_created_hlc\"", "\"_deleted_hlc\"",
        ]
        var binds: [SQLiteBindValue] = [
            .text(Self.uuidText(tenantId)),
            .text(Self.uuidText(globalId)),
            .text(scopeKey),
            .text(caseTag),
            .int64(hlc.signedInt64),
            .int64(actorHash),
            .int64(hlc.signedInt64),
            .int64(0),
        ]
        var updateSets = [
            "\"scope_key\" = excluded.\"scope_key\"",
            "\"case_tag\" = excluded.\"case_tag\"",
            "\"_hlc\" = excluded.\"_hlc\"",
            "\"_actor_hash\" = excluded.\"_actor_hash\"",
            "\"_created_hlc\" = MAX(\(qTable).\"_created_hlc\", excluded.\"_created_hlc\")",
        ]
        for col in unionDesc.payloadColumns {
            let val = colMap[col.id]?.value ?? .null
            if case .geoBounds = col.type {
                let names = Self.selectColumnNames(for: col)
                insertCols.append(contentsOf: names)
                switch val {
                case .null:
                    binds.append(contentsOf: [.null, .null, .null, .null])
                case .geoBounds(let b):
                    binds.append(contentsOf: [.double(b.minLat), .double(b.maxLat), .double(b.minLon), .double(b.maxLon)])
                default:
                    throw SQLiteSyncV2Error.typeMismatch(column: col.name, expected: "geoBounds", got: val)
                }
                for n in names {
                    updateSets.append("\(n) = excluded.\(n)")
                }
            } else {
                let qCol = PostgresIdentifier.quoted(col.pgColumnName)
                insertCols.append(qCol)
                binds.append(try Self.bindColumnValue(val, column: col))
                updateSets.append("\(qCol) = excluded.\(qCol)")
            }
        }
        let placeholders = Array(repeating: "?", count: insertCols.count).joined(separator: ", ")
        let stmt = try db.prepare("""
            INSERT INTO \(qTable) (\(insertCols.joined(separator: ", ")))
            VALUES (\(placeholders))
            ON CONFLICT ("tenant_id", "global_id") DO UPDATE SET
                \(updateSets.joined(separator: ",\n    "))
            WHERE excluded."_hlc" > \(qTable)."_deleted_hlc"
              AND (excluded."_hlc" > \(qTable)."_hlc"
                   OR (excluded."_hlc" = \(qTable)."_hlc" AND excluded."_actor_hash" > \(qTable)."_actor_hash"));
            """)
        try stmt.run(binds)
    }

    private func applyGeoListReplace(
        on db: SQLiteHandle,
        tenantId: UUID,
        geo: LatticeGeoListDescriptor,
        parentId: UUID,
        scopeKey: String,
        boxes: [GeoBoundsValue],
        hlc: HLC,
        actorHash: Int64
    ) throws {
        let tenantText = Self.uuidText(tenantId)
        let parentText = Self.uuidText(parentId)
        let metaStmt = try db.prepare("""
            INSERT INTO "lt_geolist_meta" ("tenant_id", "table_name", "parent_id", "scope_key", "_hlc", "_actor_hash")
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT ("tenant_id", "table_name", "parent_id") DO UPDATE SET
                "scope_key" = excluded."scope_key",
                "_hlc" = excluded."_hlc",
                "_actor_hash" = excluded."_actor_hash"
            WHERE excluded."_hlc" > "lt_geolist_meta"."_hlc"
               OR (excluded."_hlc" = "lt_geolist_meta"."_hlc" AND excluded."_actor_hash" > "lt_geolist_meta"."_actor_hash")
            RETURNING "_hlc";
            """)
        try metaStmt.bind([
            .text(tenantText),
            .text(geo.pgTableName),
            .text(parentText),
            .text(scopeKey),
            .int64(hlc.signedInt64),
            .int64(actorHash),
        ])
        guard try metaStmt.step() else { return }

        let qTable = PostgresIdentifier.quoted(geo.pgTableName)
        let del = try db.prepare("DELETE FROM \(qTable) WHERE \"tenant_id\" = ? AND \"parent_id\" = ?;")
        try del.run([.text(tenantText), .text(parentText)])

        for (idx, box) in boxes.enumerated() {
            let ins = try db.prepare("""
                INSERT INTO \(qTable) (
                    "tenant_id", "parent_id", "ord_idx", "scope_key",
                    "min_lat", "max_lat", "min_lon", "max_lon"
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                """)
            try ins.run([
                .text(tenantText),
                .text(parentText),
                .int64(Int64(idx)),
                .text(scopeKey),
                .double(box.minLat),
                .double(box.maxLat),
                .double(box.minLon),
                .double(box.maxLon),
            ])
        }
    }

    private func migrateOwnedSideTablesScope(
        on db: SQLiteHandle,
        tenantId: UUID,
        model: LatticeModelDescriptor,
        lhs: UUID,
        newScopeKey: String
    ) throws {
        let tenantText = Self.uuidText(tenantId)
        let lhsText = Self.uuidText(lhs)
        for link in model.links {
            let qTable = PostgresIdentifier.quoted(link.pgTableName)
            let stmt = try db.prepare("""
                UPDATE \(qTable) SET "scope_key" = ? WHERE "tenant_id" = ? AND "lhs" = ?;
                """)
            try stmt.run([.text(newScopeKey), .text(tenantText), .text(lhsText)])
        }
        for geo in model.geoLists {
            let qTable = PostgresIdentifier.quoted(geo.pgTableName)
            let stmt = try db.prepare("""
                UPDATE \(qTable) SET "scope_key" = ? WHERE "tenant_id" = ? AND "parent_id" = ?;
                """)
            try stmt.run([.text(newScopeKey), .text(tenantText), .text(lhsText)])
            let metaStmt = try db.prepare("""
                UPDATE "lt_geolist_meta" SET "scope_key" = ?
                WHERE "tenant_id" = ? AND "table_name" = ? AND "parent_id" = ?;
                """)
            try metaStmt.run([.text(newScopeKey), .text(tenantText), .text(geo.pgTableName), .text(lhsText)])
        }
    }

    private func hydrateScopeEnter(
        on db: SQLiteHandle,
        tenantId: UUID,
        model: LatticeModelDescriptor,
        globalId: UUID,
        fromScope: String,
        enterHLC: HLC,
        actorHash: UInt32
    ) throws -> WireV2Instruction? {
        guard let row = try fetchModelRow(on: db, model: model, tenantId: tenantId, globalId: globalId),
              row.isAlive else {
            return nil
        }
        let scopeStamp = row.colHLCs.stamp(at: 0)
        var updates: [WireV2ColumnUpdate] = [
            WireV2ColumnUpdate(colId: 0, value: .string(row.scopeKey), colHLC: scopeStamp.hlc, actorHash: scopeStamp.actorHash)
        ]
        for col in model.columns {
            let stamp = row.colHLCs.stamp(at: Int(col.id))
            updates.append(
                WireV2ColumnUpdate(
                    colId: UInt32(col.id),
                    value: row.values[col.id] ?? .null,
                    colHLC: stamp.hlc,
                    actorHash: stamp.actorHash
                )
            )
        }

        let tenantText = Self.uuidText(tenantId)
        let gidText = Self.uuidText(globalId)
        var subInstrs: [WireV2Instruction] = []

        for link in model.links {
            let qLink = PostgresIdentifier.quoted(link.pgTableName)
            switch link.kind {
            case .toOne:
                let stmt = try db.prepare("""
                    SELECT "lhs", "rhs", "rhs_type", "_hlc", "_actor_hash"
                    FROM \(qLink)
                    WHERE "tenant_id" = ? AND "lhs" = ? AND "rhs" IS NOT NULL;
                    """)
                try stmt.bind([.text(tenantText), .text(gidText)])
                while try stmt.step() {
                    guard let lhsStr = stmt.text(0), let lhsUUID = UUID(uuidString: lhsStr),
                          let rhsStr = stmt.text(1), let rhsUUID = UUID(uuidString: rhsStr) else { continue }
                    let rhsType = stmt.text(2)
                    let hlc = HLC(signedInt64: stmt.int64(3) ?? 0)
                    let actor = UInt32(truncatingIfNeeded: stmt.int64(4) ?? 0)
                    subInstrs.append(
                        .setLink(
                            linkTableId: link.tableId,
                            lhs: lhsUUID,
                            rhs: rhsUUID,
                            rhsTypeId: manifest.rhsTypeId(for: rhsType),
                            hlc: hlc,
                            actorHash: actor
                        )
                    )
                }
            case .toMany:
                let stmt = try db.prepare("""
                    SELECT "global_id", "lhs", "rhs", "rhs_type", "ord", "_hlc", "_actor_hash"
                    FROM \(qLink)
                    WHERE "tenant_id" = ? AND "lhs" = ? AND "_created_hlc" > "_deleted_hlc"
                    ORDER BY "ord" COLLATE BINARY ASC, "rhs" ASC;
                    """)
                try stmt.bind([.text(tenantText), .text(gidText)])
                while try stmt.step() {
                    guard let idStr = stmt.text(0), let linkId = UUID(uuidString: idStr),
                          let lStr = stmt.text(1), let lUUID = UUID(uuidString: lStr),
                          let rStr = stmt.text(2), let rUUID = UUID(uuidString: rStr) else { continue }
                    let rhsType = stmt.text(3)
                    let ord = stmt.text(4) ?? ""
                    let hlc = HLC(signedInt64: stmt.int64(5) ?? 0)
                    let actor = UInt32(truncatingIfNeeded: stmt.int64(6) ?? 0)
                    subInstrs.append(
                        .linkListInsert(
                            linkTableId: link.tableId,
                            globalId: linkId,
                            lhs: lUUID,
                            rhs: rUUID,
                            rhsTypeId: manifest.rhsTypeId(for: rhsType),
                            ord: ord,
                            hlc: hlc,
                            actorHash: actor
                        )
                    )
                }
            }
        }

        for geo in model.geoLists {
            let qGeo = PostgresIdentifier.quoted(geo.pgTableName)
            let stmt = try db.prepare("""
                SELECT g."min_lat", g."max_lat", g."min_lon", g."max_lon",
                       COALESCE(m."_hlc", 0), COALESCE(m."_actor_hash", 0)
                FROM \(qGeo) g
                LEFT JOIN "lt_geolist_meta" m
                  ON m."tenant_id" = g."tenant_id"
                 AND m."table_name" = ?
                 AND m."parent_id" = g."parent_id"
                WHERE g."tenant_id" = ? AND g."parent_id" = ?
                ORDER BY g."ord_idx" ASC;
                """)
            try stmt.bind([.text(geo.pgTableName), .text(tenantText), .text(gidText)])
            var boxes: [GeoBoundsValue] = []
            var gHLC: HLC = .zero
            var gActor: UInt32 = 0
            while try stmt.step() {
                if let minLat = stmt.double(0), let maxLat = stmt.double(1),
                   let minLon = stmt.double(2), let maxLon = stmt.double(3) {
                    boxes.append(GeoBoundsValue(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon))
                    gHLC = HLC(signedInt64: stmt.int64(4) ?? 0)
                    gActor = UInt32(truncatingIfNeeded: stmt.int64(5) ?? 0)
                }
            }
            if !boxes.isEmpty {
                subInstrs.append(
                    .geoListReplace(geoTableId: geo.tableId, parentId: globalId, hlc: gHLC, actorHash: gActor, boxes: boxes)
                )
            }
        }

        return .scopeEnter(
            tableId: model.tableId,
            globalId: globalId,
            fromScope: fromScope,
            enterHLC: enterHLC,
            actorHash: actorHash,
            columns: updates,
            subInstructions: subInstrs
        )
    }

    // MARK: - Consistent MVCC Snapshot Bootstrap Reader

    private func readBootstrapSnapshot(
        on db: SQLiteHandle,
        tenantId: UUID,
        scopeKey: String,
        watermarkSeq: Int64,
        chunkSize: Int
    ) throws -> SyncV2BootstrapSnapshot {
        let tenantText = Self.uuidText(tenantId)
        var allInstructions: [WireV2Instruction] = []
        var maxSnapshotHLC: HLC = clock.current

        // 1. Live model rows in this scope
        for model in manifest.models.sorted(by: { $0.tableId < $1.tableId }) {
            let qTable = PostgresIdentifier.quoted(model.pgTableName)
            let selectCols = ["\"global_id\"", "\"scope_key\"", "\"_created_hlc\"", "\"_col_hlcs\""]
                + model.columns.flatMap(Self.selectColumnNames)
            let stmt = try db.prepare("""
                SELECT \(selectCols.joined(separator: ", "))
                FROM \(qTable)
                WHERE "tenant_id" = ? AND "scope_key" = ? AND "_created_hlc" > "_deleted_hlc"
                ORDER BY "global_id" ASC;
                """)
            try stmt.bind([.text(tenantText), .text(scopeKey)])
            while try stmt.step() {
                guard let gidStr = stmt.text(0), let gid = UUID(uuidString: gidStr) else { continue }
                let rowScope = stmt.text(1) ?? scopeKey
                let createdHLC = HLC(signedInt64: stmt.int64(2) ?? 0)
                let colHLCData = stmt.blob(3) ?? Data()
                let hlcVec = try ColumnHLCVector(bytes: Array(colHLCData))
                if createdHLC > maxSnapshotHLC { maxSnapshotHLC = createdHLC }

                let scopeStamp = hlcVec.stamp(at: 0)
                var updates: [WireV2ColumnUpdate] = [
                    WireV2ColumnUpdate(colId: 0, value: .string(rowScope), colHLC: scopeStamp.hlc, actorHash: scopeStamp.actorHash)
                ]
                var cursor: Int32 = 4
                for col in model.columns {
                    let val = Self.readColumnValue(col, from: stmt, cursor: &cursor)
                    let stamp = hlcVec.stamp(at: Int(col.id))
                    updates.append(
                        WireV2ColumnUpdate(colId: UInt32(col.id), value: val, colHLC: stamp.hlc, actorHash: stamp.actorHash)
                    )
                }
                allInstructions.append(
                    .insertObject(
                        tableId: model.tableId,
                        globalId: gid,
                        hlc: createdHLC,
                        actorHash: scopeStamp.actorHash,
                        columns: updates
                    )
                )
            }
        }

        // 2. Live links (to-one and to-many) in this scope
        for link in manifest.allLinks.sorted(by: { $0.tableId < $1.tableId }) {
            let qTable = PostgresIdentifier.quoted(link.pgTableName)
            switch link.kind {
            case .toOne:
                let stmt = try db.prepare("""
                    SELECT "lhs", "rhs", "rhs_type", "_hlc", "_actor_hash"
                    FROM \(qTable)
                    WHERE "tenant_id" = ? AND "scope_key" = ? AND "rhs" IS NOT NULL
                    ORDER BY "lhs" ASC;
                    """)
                try stmt.bind([.text(tenantText), .text(scopeKey)])
                while try stmt.step() {
                    guard let lStr = stmt.text(0), let lhs = UUID(uuidString: lStr),
                          let rStr = stmt.text(1), let rhs = UUID(uuidString: rStr) else { continue }
                    let rhsType = stmt.text(2)
                    let hlc = HLC(signedInt64: stmt.int64(3) ?? 0)
                    let actor = UInt32(truncatingIfNeeded: stmt.int64(4) ?? 0)
                    if hlc > maxSnapshotHLC { maxSnapshotHLC = hlc }
                    allInstructions.append(
                        .setLink(
                            linkTableId: link.tableId,
                            lhs: lhs,
                            rhs: rhs,
                            rhsTypeId: manifest.rhsTypeId(for: rhsType),
                            hlc: hlc,
                            actorHash: actor
                        )
                    )
                }
            case .toMany:
                let stmt = try db.prepare("""
                    SELECT "global_id", "lhs", "rhs", "rhs_type", "ord", "_hlc", "_actor_hash"
                    FROM \(qTable)
                    WHERE "tenant_id" = ? AND "scope_key" = ? AND "_created_hlc" > "_deleted_hlc"
                    ORDER BY "lhs" ASC, "ord" COLLATE BINARY ASC, "rhs" ASC;
                    """)
                try stmt.bind([.text(tenantText), .text(scopeKey)])
                while try stmt.step() {
                    guard let gStr = stmt.text(0), let gid = UUID(uuidString: gStr),
                          let lStr = stmt.text(1), let lhs = UUID(uuidString: lStr),
                          let rStr = stmt.text(2), let rhs = UUID(uuidString: rStr) else { continue }
                    let rhsType = stmt.text(3)
                    let ord = stmt.text(4) ?? ""
                    let hlc = HLC(signedInt64: stmt.int64(5) ?? 0)
                    let actor = UInt32(truncatingIfNeeded: stmt.int64(6) ?? 0)
                    if hlc > maxSnapshotHLC { maxSnapshotHLC = hlc }
                    allInstructions.append(
                        .linkListInsert(
                            linkTableId: link.tableId,
                            globalId: gid,
                            lhs: lhs,
                            rhs: rhs,
                            rhsTypeId: manifest.rhsTypeId(for: rhsType),
                            ord: ord,
                            hlc: hlc,
                            actorHash: actor
                        )
                    )
                }
            }
        }

        // 3. Live unions in this scope
        for unionDesc in manifest.unions.sorted(by: { $0.tableId < $1.tableId }) {
            let qTable = PostgresIdentifier.quoted(unionDesc.pgTableName)
            let selectCols = ["\"global_id\"", "\"case_tag\"", "\"_hlc\"", "\"_actor_hash\""]
                + unionDesc.payloadColumns.flatMap(Self.selectColumnNames)
            let stmt = try db.prepare("""
                SELECT \(selectCols.joined(separator: ", "))
                FROM \(qTable)
                WHERE "tenant_id" = ? AND "scope_key" = ? AND "_created_hlc" > "_deleted_hlc"
                ORDER BY "global_id" ASC;
                """)
            try stmt.bind([.text(tenantText), .text(scopeKey)])
            while try stmt.step() {
                guard let gStr = stmt.text(0), let gid = UUID(uuidString: gStr) else { continue }
                let caseTag = stmt.text(1) ?? ""
                let hlc = HLC(signedInt64: stmt.int64(2) ?? 0)
                let actor = UInt32(truncatingIfNeeded: stmt.int64(3) ?? 0)
                if hlc > maxSnapshotHLC { maxSnapshotHLC = hlc }
                var cursor: Int32 = 4
                var colUpdates: [WireV2ColumnUpdate] = []
                for col in unionDesc.payloadColumns {
                    let val = Self.readColumnValue(col, from: stmt, cursor: &cursor)
                    colUpdates.append(WireV2ColumnUpdate(colId: UInt32(col.id), value: val, colHLC: hlc, actorHash: actor))
                }
                allInstructions.append(
                    .unionUpsert(
                        unionTableId: unionDesc.tableId,
                        globalId: gid,
                        caseTag: caseTag,
                        hlc: hlc,
                        actorHash: actor,
                        columns: colUpdates
                    )
                )
            }
        }

        // 4. Geo-list groups in this scope
        for geo in manifest.allGeoLists.sorted(by: { $0.tableId < $1.tableId }) {
            let qTable = PostgresIdentifier.quoted(geo.pgTableName)
            let stmt = try db.prepare("""
                SELECT g."parent_id", g."min_lat", g."max_lat", g."min_lon", g."max_lon",
                       COALESCE(m."_hlc", 0), COALESCE(m."_actor_hash", 0)
                FROM \(qTable) g
                LEFT JOIN "lt_geolist_meta" m
                  ON m."tenant_id" = g."tenant_id"
                 AND m."table_name" = ?
                 AND m."parent_id" = g."parent_id"
                WHERE g."tenant_id" = ? AND g."scope_key" = ?
                ORDER BY g."parent_id" ASC, g."ord_idx" ASC;
                """)
            try stmt.bind([.text(geo.pgTableName), .text(tenantText), .text(scopeKey)])
            var currentParent: UUID?
            var currentBoxes: [GeoBoundsValue] = []
            var currentHLC: HLC = .zero
            var currentActor: UInt32 = 0
            while try stmt.step() {
                guard let pStr = stmt.text(0), let pid = UUID(uuidString: pStr),
                      let minLat = stmt.double(1), let maxLat = stmt.double(2),
                      let minLon = stmt.double(3), let maxLon = stmt.double(4) else { continue }
                if let cp = currentParent, cp != pid {
                    allInstructions.append(
                        .geoListReplace(geoTableId: geo.tableId, parentId: cp, hlc: currentHLC, actorHash: currentActor, boxes: currentBoxes)
                    )
                    currentBoxes = []
                }
                currentParent = pid
                currentHLC = HLC(signedInt64: stmt.int64(5) ?? 0)
                currentActor = UInt32(truncatingIfNeeded: stmt.int64(6) ?? 0)
                if currentHLC > maxSnapshotHLC { maxSnapshotHLC = currentHLC }
                currentBoxes.append(GeoBoundsValue(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon))
            }
            if let cp = currentParent {
                allInstructions.append(
                    .geoListReplace(geoTableId: geo.tableId, parentId: cp, hlc: currentHLC, actorHash: currentActor, boxes: currentBoxes)
                )
            }
        }

        var chunks: [[WireV2Instruction]] = []
        if !allInstructions.isEmpty {
            var idx = 0
            while idx < allInstructions.count {
                let end = min(idx + chunkSize, allInstructions.count)
                chunks.append(Array(allInstructions[idx..<end]))
                idx = end
            }
        }

        return SyncV2BootstrapSnapshot(
            scopeKey: scopeKey,
            watermarkSeq: watermarkSeq,
            snapshotHLC: maxSnapshotHLC,
            estimatedRows: UInt64(allInstructions.count),
            chunks: chunks
        )
    }

    // MARK: - Column Encoding & Decoding Helpers

    private static func uuidText(_ uuid: UUID) -> String {
        uuid.uuidString.lowercased()
    }

    private static func extractScopeKey(
        from columns: [WireV2ColumnUpdate],
        defaultActorHash: UInt32
    ) throws -> String? {
        var best: (scope: String, stamp: HLCStamp)?
        for col in columns where col.colId == 0 {
            guard case .string(let s) = col.value else {
                throw SQLiteSyncV2Error.typeMismatch(column: "scope_key", expected: "string", got: col.value)
            }
            guard !s.isEmpty else {
                throw PolicyViolationInternalError(reason: "scope_key (colId 0) must not be empty")
            }
            let actor = col.actorHash != 0 ? col.actorHash : defaultActorHash
            let stamp = HLCStamp(hlc: col.colHLC, actorHash: actor)
            if let prev = best {
                if stamp > prev.stamp { best = (s, stamp) }
            } else {
                best = (s, stamp)
            }
        }
        return best?.scope
    }

    private static func selectColumnNames(for col: LatticeColumnDescriptor) -> [String] {
        switch col.type {
        case .geoBounds:
            return [
                PostgresIdentifier.quoted("\(col.pgColumnName)_min_lat"),
                PostgresIdentifier.quoted("\(col.pgColumnName)_max_lat"),
                PostgresIdentifier.quoted("\(col.pgColumnName)_min_lon"),
                PostgresIdentifier.quoted("\(col.pgColumnName)_max_lon"),
            ]
        default:
            return [PostgresIdentifier.quoted(col.pgColumnName)]
        }
    }

    private static func bindColumnValue(_ value: WireV2Value, column: LatticeColumnDescriptor) throws -> SQLiteBindValue {
        if case .null = value { return .null }
        switch column.type {
        case .int64:
            guard case .int64(let v) = value else {
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "int64", got: value)
            }
            return .int64(v)
        case .bool:
            guard case .int64(let i) = value else {
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "bool(int64)", got: value)
            }
            return .int64(i != 0 ? 1 : 0)
        case .double:
            switch value {
            case .double(let d): return .double(d)
            case .timestamp(let t): return .double(t)
            case .int64(let i): return .double(Double(i))
            default:
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "double", got: value)
            }
        case .timestamp:
            switch value {
            case .timestamp(let t): return .double(t)
            case .double(let d): return .double(d)
            default:
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "timestamp", got: value)
            }
        case .text, .jsonb:
            switch value {
            case .string(let s): return .text(s)
            case .uuid(let u): return .text(Self.uuidText(u))
            default:
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "text", got: value)
            }
        case .uuid:
            switch value {
            case .uuid(let u): return .text(Self.uuidText(u))
            case .string(let s):
                guard let u = UUID(uuidString: s) else {
                    throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "uuid", got: value)
                }
                return .text(Self.uuidText(u))
            default:
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "uuid", got: value)
            }
        case .blob:
            guard case .bytes(let data) = value else {
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "bytes", got: value)
            }
            return .blob(data)
        case .vector:
            guard case .float32Vector(let vec) = value else {
                throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "float32Vector", got: value)
            }
            return .blob(encodeFloat32Bytes(vec))
        case .geoBounds:
            throw SQLiteSyncV2Error.typeMismatch(column: column.name, expected: "geoBounds(4-col)", got: value)
        }
    }

    private static func readColumnValue(
        _ col: LatticeColumnDescriptor,
        from stmt: SQLiteStatement,
        cursor: inout Int32
    ) -> WireV2Value {
        switch col.type {
        case .int64:
            defer { cursor += 1 }
            guard let v = stmt.int64(cursor) else { return .null }
            return .int64(v)
        case .bool:
            defer { cursor += 1 }
            guard let v = stmt.int64(cursor) else { return .null }
            return .bool(v != 0)
        case .double:
            defer { cursor += 1 }
            guard let v = stmt.double(cursor) else { return .null }
            return .double(v)
        case .timestamp:
            defer { cursor += 1 }
            guard let v = stmt.double(cursor) else { return .null }
            return .timestamp(v)
        case .text:
            defer { cursor += 1 }
            guard let v = stmt.text(cursor) else { return .null }
            return .string(v)
        case .jsonb:
            defer { cursor += 1 }
            guard let v = stmt.text(cursor) else { return .null }
            return .json(v)
        case .uuid:
            defer { cursor += 1 }
            guard let s = stmt.text(cursor), let u = UUID(uuidString: s) else { return .null }
            return .uuid(u)
        case .blob:
            defer { cursor += 1 }
            guard let d = stmt.blob(cursor) else { return .null }
            return .bytes(d)
        case .vector:
            defer { cursor += 1 }
            guard let d = stmt.blob(cursor) else { return .null }
            return .float32Vector(decodeFloat32Bytes(d))
        case .geoBounds:
            defer { cursor += 4 }
            guard let minLat = stmt.double(cursor),
                  let maxLat = stmt.double(cursor + 1),
                  let minLon = stmt.double(cursor + 2),
                  let maxLon = stmt.double(cursor + 3) else { return .null }
            return .geoBounds(GeoBoundsValue(minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon))
        }
    }

    private static func encodeFloat32Bytes(_ vec: [Float]) -> Data {
        var out = Data()
        out.reserveCapacity(vec.count * 4)
        for f in vec {
            var le = f.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        return out
    }

    private static func decodeFloat32Bytes(_ data: Data) -> [Float] {
        let count = data.count / 4
        var out: [Float] = []
        out.reserveCapacity(count)
        let bytes = Array(data)
        for i in 0..<count {
            let base = i * 4
            let bits = UInt32(bytes[base])
                | (UInt32(bytes[base + 1]) << 8)
                | (UInt32(bytes[base + 2]) << 16)
                | (UInt32(bytes[base + 3]) << 24)
            out.append(Float(bitPattern: bits))
        }
        return out
    }
}
