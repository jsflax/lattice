import CLatticeDiagnosticsSQLite
import Foundation
import Lattice
import NIOConcurrencyHelpers
import Vapor
import XCTest
@testable import LatticeServerKit

// MARK: - Swift @Model for Real Client <-> ServerKit Sync v2 E2E

@Model final class SyncV2E2ENote {
    var title: String = ""
    var priority: Int = 0

    init(title: String = "", priority: Int = 0) {
        self.title = title
        self.priority = priority
    }
}

// MARK: - Thread-Safe Event Collector

private final class SwiftClientSyncV2Collector: Sendable {
    private struct State: Sendable {
        var states: [SyncV2State] = []
        var scopeEvents: [SyncV2ScopeEvent] = []
        var ephemerals: [EphemeralDelta] = []
        var errors: [String] = []
    }

    private let box = NIOLockedValueBox(State())

    func recordState(_ state: SyncV2State) {
        box.withLockedValue { $0.states.append(state) }
    }

    func recordScopeEvent(_ event: SyncV2ScopeEvent) {
        box.withLockedValue { $0.scopeEvents.append(event) }
    }

    func recordEphemeral(_ delta: EphemeralDelta) {
        box.withLockedValue { $0.ephemerals.append(delta) }
    }

    func recordError(_ err: String) {
        box.withLockedValue { $0.errors.append(err) }
    }

    func scopeEvents(for scopeKey: String) -> [SyncV2ScopeEvent] {
        box.withLockedValue { $0.scopeEvents.filter { $0.scopeKey == scopeKey } }
    }

    func clearScopeEvents() {
        box.withLockedValue { $0.scopeEvents.removeAll() }
    }

    func ephemerals() -> [EphemeralDelta] {
        box.withLockedValue { $0.ephemerals }
    }

    func states() -> [SyncV2State] {
        box.withLockedValue { $0.states }
    }

    func errors() -> [String] {
        box.withLockedValue { $0.errors }
    }
}

// MARK: - Real Swift Client <-> Vapor SyncV2Router + SQLiteSyncV2Backend E2E Tests

final class SyncV2ClientServerE2ETests: XCTestCase {

    /// Deliberately uses `tableId: 7` and column order `title=1, priority=2` (reverse of
    /// LatticeCore's alphabetical local order `priority=1, title=2`) so `HELLO_ACK` intern-table
    /// remapping is verified end-to-end on every `UPLOAD_TX`, `BOOTSTRAP_CHUNK`, and `STREAM_TX`.
    private func makeNoteManifest() -> LatticeSchemaManifest {
        LatticeSchemaManifest(
            schemaVersion: 1,
            models: [
                LatticeModelDescriptor(
                    tableId: 7,
                    name: "SyncV2E2ENote",
                    sqliteTableName: "SyncV2E2ENote",
                    columns: [
                        LatticeColumnDescriptor(id: 1, name: "title", type: .text, nullable: false),
                        LatticeColumnDescriptor(id: 2, name: "priority", type: .int64, nullable: false),
                    ]
                )
            ]
        )
    }

    private func withRunningApp<T>(
        configure: (Application) throws -> Void,
        body: (Application, Int) async throws -> T
    ) async throws -> T {
        let app = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 0
        app.http.server.configuration.shutdownTimeout = .seconds(2)
        do {
            try configure(app)
            try await app.startup()
            guard let port = app.http.server.shared.localAddress?.port else {
                throw Abort(.internalServerError, reason: "Ephemeral Vapor port missing")
            }
            let result = try await body(app, port)
            try await app.asyncShutdown()
            return result
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(6),
        interval: Duration = .milliseconds(25),
        description: String,
        _ condition: () throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try condition() {
                return
            }
            try await Task.sleep(for: interval)
        }
        XCTFail("Timed out waiting for: \(description)")
    }

    /// Reads exact row count of `_lattice_sync_outbox_v2` directly from a client SQLite store.
    private func outboxRowCount(at dbURL: URL, scopeKey: String? = nil) throws -> Int64 {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "SyncV2E2E", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Failed to open \(dbURL.path)"])
        }
        defer { sqlite3_close(db) }

        let sql = scopeKey == nil
            ? "SELECT COUNT(*) FROM _lattice_sync_outbox_v2;"
            : "SELECT COUNT(*) FROM _lattice_sync_outbox_v2 WHERE scope_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        if let scopeKey {
            scopeKey.withCString { cstr in
                _ = sqlite3_bind_text(stmt, 1, cstr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    // MARK: - Sync v1 RelayApply Backwards Compatibility (#97)

    func testSyncV1RelayApplyDefaultsToFullAuditLogUnlessCustomized() {
        let defaultCfg = SyncRelayApplyPolicy.configuration(fileURL: nil, storeConfiguration: nil)
        XCTAssertEqual(defaultCfg.localHistory, .fullAuditLog)
        XCTAssertEqual(defaultCfg.busyTimeoutMs, SyncRelayApplyPolicy.busyTimeoutMs)

        let uncustomizedMountCfg = SyncRelayApplyPolicy.configuration(
            fileURL: URL(fileURLWithPath: "/tmp/sync-v1-relay-test.sqlite"),
            storeConfiguration: { url in Lattice.Configuration(fileURL: url) }
        )
        XCTAssertEqual(uncustomizedMountCfg.localHistory, .fullAuditLog)

        let explicitNoneCfg = SyncRelayApplyPolicy.configuration(
            fileURL: URL(fileURLWithPath: "/tmp/sync-v1-relay-none.sqlite"),
            storeConfiguration: { url in
                var cfg = Lattice.Configuration(fileURL: url)
                cfg.localHistory = .none
                return cfg
            }
        )
        XCTAssertEqual(explicitNoneCfg.localHistory, .none)

        let explicitRingCfg = SyncRelayApplyPolicy.configuration(
            fileURL: URL(fileURLWithPath: "/tmp/sync-v1-relay-ring.sqlite"),
            storeConfiguration: { url in
                Lattice.Configuration(fileURL: url, localHistory: .boundedHeaderRing(maxRows: 512))
            }
        )
        XCTAssertEqual(explicitRingCfg.localHistory, .boundedHeaderRing(maxRows: 512))
    }

    // MARK: - Full Real Swift Client <-> Vapor SyncV2Router + SQLiteSyncV2Backend E2E

    func testRealSwiftClientToServerKitFullE2ELifecycle() async throws {
        let tenant = UUID()
        let userA = UUID()
        let userB = UUID()
        let manifest = makeNoteManifest()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lattice-syncv2-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serverDBPath = tempDir.appendingPathComponent("server.sqlite").path
        let clientAURL = tempDir.appendingPathComponent("clientA.sqlite")
        let clientBURL = tempDir.appendingPathComponent("clientB.sqlite")

        let backend = try SQLiteSyncV2Backend(path: serverDBPath, manifest: manifest)

        // Pre-seed server with 1 row in room:alpha and 1 row in room:beta
        let seedAlphaId = UUID()
        let seedBetaId = UUID()
        let hSeed = HLC(physicalMs: HLCClock.systemUnixMs())

        let seedAlphaRes = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant,
            txId: 1,
            scopeKey: "room:alpha",
            txHLC: hSeed,
            originActor: 100,
            instructions: [
                .insertObject(tableId: 7, globalId: seedAlphaId, hlc: hSeed, actorHash: 100, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("Seed Alpha"), colHLC: hSeed, actorHash: 100),
                    WireV2ColumnUpdate(colId: 2, value: .int64(10), colHLC: hSeed, actorHash: 100),
                ])
            ]
        ))
        guard case .ack(1, 1, _, _) = seedAlphaRes else {
            await backend.close()
            return XCTFail("Failed seeding room:alpha: \(seedAlphaRes)")
        }

        let seedBetaRes = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant,
            txId: 2,
            scopeKey: "room:beta",
            txHLC: hSeed,
            originActor: 100,
            instructions: [
                .insertObject(tableId: 7, globalId: seedBetaId, hlc: hSeed, actorHash: 100, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("Seed Beta"), colHLC: hSeed, actorHash: 100),
                    WireV2ColumnUpdate(colId: 2, value: .int64(20), colHLC: hSeed, actorHash: 100),
                ])
            ]
        ))
        guard case .ack(2, 1, _, _) = seedBetaRes else {
            await backend.close()
            return XCTFail("Failed seeding room:beta: \(seedBetaRes)")
        }

        // Token-gated authenticator: tok-a-v1 grants room:alpha only; tok-a-v2 (via AUTH_REFRESH) unlocks room:beta!
        let authLog = NIOLockedValueBox<[String]>([])
        let authenticator = ClosureSyncV2Authenticator { hello, _ in
            authLog.withLockedValue { $0.append(hello.token) }
            switch hello.token {
            case "tok-a-v1":
                return SyncV2Principal(tenantId: tenant, userId: userA, sessionId: hello.clientId, roles: ["alpha"])
            case "tok-a-v2":
                return SyncV2Principal(tenantId: tenant, userId: userA, sessionId: hello.clientId, roles: ["alpha", "beta"])
            case "tok-b-v1":
                return SyncV2Principal(tenantId: tenant, userId: userB, sessionId: hello.clientId, roles: ["alpha"])
            default:
                throw Abort(.unauthorized, reason: "invalid bearer token")
            }
        }

        let authorizer = ClosureScopeAuthorizer { principal, scopeKey in
            if scopeKey == "room:alpha", principal.roles.contains("alpha") {
                return .allow(.readWrite)
            }
            if scopeKey == "room:beta", principal.roles.contains("beta") {
                return .allow(.readWrite)
            }
            return .deny(status: .deniedAuth, message: "scope unauthorized")
        }

        let relayHandleBox = NIOLockedValueBox<SyncV2RelayHandle?>(nil)

        do {
            try await withRunningApp(
                configure: { app in
                    let handle = app.configureSyncV2Relay(
                        path: ["sync", "v2"],
                        backend: backend,
                        authenticator: authenticator,
                        authorizer: authorizer
                    )
                    relayHandleBox.withLockedValue { $0 = handle }
                },
                body: { _, port in
                    let endpoint = URL(string: "ws://127.0.0.1:\(port)/sync/v2")!

                    let clientA = try Lattice(SyncV2E2ENote.self, configuration: .init(fileURL: clientAURL))
                    let clientB = try Lattice(SyncV2E2ENote.self, configuration: .init(fileURL: clientBURL))
                    defer {
                        try? clientA.disableSyncV2()
                        try? clientB.disableSyncV2()
                        clientA.close()
                        clientB.close()
                    }

                    let collectorA = SwiftClientSyncV2Collector()
                    let collectorB = SwiftClientSyncV2Collector()
                    clientA.onSyncV2StateChange { collectorA.recordState($0) }
                    clientA.onSyncV2ScopeState { collectorA.recordScopeEvent($0) }
                    clientA.onSyncV2Error { collectorA.recordError($0) }
                    clientB.onSyncV2StateChange { collectorB.recordState($0) }
                    clientB.onSyncV2ScopeState { collectorB.recordScopeEvent($0) }
                    clientB.onSyncV2Error { collectorB.recordError($0) }

                    let ephTokenB = clientB.observeEphemeral(scopeKey: "room:alpha") { delta in
                        collectorB.recordEphemeral(delta)
                    }
                    defer { ephTokenB.cancel() }

                    // 1. Live HELLO + Branch 3 BOOTSTRAP on both real Swift clients
                    try clientA.enableSyncV2(SyncV2Configuration(
                        endpoint: endpoint,
                        auth: .bearer("tok-a-v1"),
                        clientId: "swift-e2e-client-a",
                        initialScopes: ["room:alpha"]
                    ))
                    try clientB.enableSyncV2(SyncV2Configuration(
                        endpoint: endpoint,
                        auth: .bearer("tok-b-v1"),
                        clientId: "swift-e2e-client-b",
                        initialScopes: ["room:alpha"]
                    ))

                    try await waitUntil(description: "clientA and clientB bootstrap Seed Alpha (watermark 1)") {
                        let aNotes = clientA.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot()
                        let bNotes = clientB.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot()
                        let aSeq = try clientA.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                        let bSeq = try clientB.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                        return clientA.isSyncV2Connected
                            && clientB.isSyncV2Connected
                            && aSeq == 1
                            && bSeq == 1
                            && aNotes.count == 1
                            && bNotes.count == 1
                    }

                    XCTAssertEqual(clientA.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot().first?.title, "Seed Alpha")
                    XCTAssertEqual(clientA.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot().first?.priority, 10)
                    XCTAssertEqual(clientA.scoped("room:beta").count(SyncV2E2ENote.self), 0, "room:beta must not leak into clientA")
                    XCTAssertTrue(collectorA.scopeEvents(for: "room:alpha").contains { $0.status == .bootstrap })
                    XCTAssertEqual(collectorA.errors(), [], "Unexpected clientA sync errors: \(collectorA.errors())")
                    XCTAssertEqual(collectorB.errors(), [], "Unexpected clientB sync errors: \(collectorB.errors())")

                    // 2. Client A local write -> UPLOAD_TX -> ACK -> 0-row outbox -> Peer Client B live STREAM_TX
                    let noteFromA = SyncV2E2ENote(title: "From Client A", priority: 42)
                    try clientA.scoped("room:alpha").add(noteFromA)

                    try await waitUntil(description: "clientA ACK drains outbox to 0 and clientB receives STREAM_TX (seq 2)") {
                        let outboxA = try self.outboxRowCount(at: clientAURL)
                        let aSeq = try clientA.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                        let bSeq = try clientB.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                        let bTitles = Set(clientB.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot().map(\.title))
                        return outboxA == 0 && aSeq == 2 && bSeq == 2 && bTitles.contains("From Client A")
                    }

                    let syncedOnB = clientB.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot()
                        .first(where: { $0.title == "From Client A" })
                    XCTAssertEqual(syncedOnB?.priority, 42)

                    // 2b. Client A column update -> UPLOAD_TX -> ACK -> 0-row outbox -> Client B live STREAM_TX
                    noteFromA.title = "Updated By A"
                    noteFromA.priority = 99

                    try await waitUntil(description: "clientA column update converges on clientB with 0 outbox") {
                        let outboxA = try self.outboxRowCount(at: clientAURL)
                        let bUpdated = clientB.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot()
                            .first(where: { $0.title == "Updated By A" && $0.priority == 99 })
                        return outboxA == 0 && bUpdated != nil
                    }

                    // 2c. Client A delete -> UPLOAD_TX -> ACK -> 0-row outbox -> Client B live STREAM_TX erase
                    XCTAssertTrue(clientA.scoped("room:alpha").delete(noteFromA))

                    try await waitUntil(description: "clientA delete converges on clientB with 0 outbox") {
                        let outboxA = try self.outboxRowCount(at: clientAURL)
                        let bNotes = clientB.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot()
                        return outboxA == 0 && bNotes.count == 1 && bNotes.first?.title == "Seed Alpha"
                    }

                    let seqAfterDelete = try clientB.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                    XCTAssertGreaterThanOrEqual(seqAfterDelete, 4)

                    // 3. Unlogged EPHEMERAL_DELTA sideband fan-out (zero SQLite / changelog writes)
                    let streamId = UUID()
                    let tokenPayload = Data("streaming-llm-token-chunk-1".utf8)
                    try clientA.scoped("room:alpha").sendEphemeral(streamId: streamId, payload: tokenPayload)

                    try await waitUntil(description: "clientB receives EPHEMERAL_DELTA from clientA") {
                        collectorB.ephemerals().contains {
                            $0.scopeKey == "room:alpha" && $0.streamId == streamId && $0.payload == tokenPayload
                        }
                    }
                    XCTAssertEqual(try outboxRowCount(at: clientAURL), 0, "EPHEMERAL_DELTA must never write outbox rows")
                    XCTAssertEqual(try clientB.scopeStatus(for: "room:alpha")?.watermarkSeq, seqAfterDelete, "EPHEMERAL_DELTA must not advance scope watermark")

                    // 4. In-place AUTH_REFRESH (zero disconnect) unlocking dynamic SUBSCRIBE("room:beta")
                    try clientA.refreshSyncAuth(.bearer("tok-a-v2"))
                    try await waitUntil(description: "server processes AUTH_REFRESH(tok-a-v2)") {
                        authLog.withLockedValue { $0.contains("tok-a-v2") }
                    }
                    XCTAssertTrue(clientA.isSyncV2Connected, "AUTH_REFRESH must not drop the WebSocket")

                    try clientA.subscribe(scope: "room:beta")
                    try await waitUntil(description: "clientA bootstraps Seed Beta after AUTH_REFRESH") {
                        let betaNotes = clientA.scoped("room:beta").objects(SyncV2E2ENote.self).snapshot()
                        let betaSeq = try clientA.scopeStatus(for: "room:beta")?.watermarkSeq ?? 0
                        return betaSeq == 1 && betaNotes.count == 1 && betaNotes.first?.title == "Seed Beta"
                    }

                    // 5. 3-Branch Catch-Up Gate on reconnect:
                    //    Branch 2 (contiguous STREAM_TX catch-up while offline) + Branch 1 (quiet 0-byte after pruned changelog)
                    try clientB.disableSyncV2()
                    collectorB.clearScopeEvents()

                    try clientA.scoped("room:alpha").add(SyncV2E2ENote(title: "While B Offline", priority: 77))
                    let expectedSeqAfterOfflineWrite = seqAfterDelete + 1
                    try await waitUntil(description: "clientA commits While B Offline") {
                        let outboxA = try self.outboxRowCount(at: clientAURL)
                        let aSeq = try clientA.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                        return outboxA == 0 && aSeq >= expectedSeqAfterOfflineWrite
                    }
                    let headSeqAfterOfflineWrite = try clientA.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0

                    // Reconnect clientB -> MUST take Branch 2 (SUB_ACK .stream, NOT .bootstrap!) and receive "While B Offline"
                    try clientB.enableSyncV2(SyncV2Configuration(
                        endpoint: endpoint,
                        auth: .bearer("tok-b-v1"),
                        clientId: "swift-e2e-client-b",
                        initialScopes: ["room:alpha"]
                    ))
                    try await waitUntil(description: "clientB catches up via Branch 2 contiguous STREAM_TX") {
                        let bSeq = try clientB.scopeStatus(for: "room:alpha")?.watermarkSeq ?? 0
                        let bTitles = Set(clientB.scoped("room:alpha").objects(SyncV2E2ENote.self).snapshot().map(\.title))
                        return bSeq == headSeqAfterOfflineWrite && bTitles.contains("While B Offline")
                    }
                    let branch2Events = collectorB.scopeEvents(for: "room:alpha")
                    XCTAssertTrue(branch2Events.contains { $0.status == .stream }, "Expected Branch 2 SUB_ACK(.stream), got \(branch2Events)")
                    XCTAssertFalse(branch2Events.contains { $0.status == .bootstrap }, "Branch 2 must not trigger full bootstrap")

                    // Branch 1: Prune ALL changelog rows on server, reconnect clientB -> quiet 0-byte SUB_ACK(.stream)
                    try clientB.disableSyncV2()
                    collectorB.clearScopeEvents()
                    let pruned = try await backend.pruneChangelog(olderThan: Date().addingTimeInterval(60))
                    XCTAssertGreaterThan(pruned, 0)

                    try clientB.enableSyncV2(SyncV2Configuration(
                        endpoint: endpoint,
                        auth: .bearer("tok-b-v1"),
                        clientId: "swift-e2e-client-b",
                        initialScopes: ["room:alpha"]
                    ))
                    try await waitUntil(description: "clientB reconnects via Branch 1 quiet 0-byte STREAM") {
                        clientB.isSyncV2Connected
                            && collectorB.scopeEvents(for: "room:alpha").contains { $0.status == .stream && $0.watermarkSeq == headSeqAfterOfflineWrite }
                    }
                    XCTAssertFalse(collectorB.scopeEvents(for: "room:alpha").contains { $0.status == .bootstrap })
                    XCTAssertEqual(clientB.scoped("room:alpha").count(SyncV2E2ENote.self), 2)

                    // 6. Live SCOPE_REVOKED -> clientA auto-evicts room:alpha while preserving room:beta
                    let handle = try XCTUnwrap(relayHandleBox.withLockedValue { $0 })
                    await handle.revokeScope(
                        tenantId: tenant,
                        userId: userA,
                        scopeKey: "room:alpha",
                        reason: .accessRevoked,
                        message: "membership removed"
                    )
                    try await waitUntil(description: "clientA evicts local room:alpha and receives denied scope event upon SCOPE_REVOKED") {
                        let alphaCount = clientA.scoped("room:alpha").count(SyncV2E2ENote.self)
                        let alphaOutbox = try self.outboxRowCount(at: clientAURL, scopeKey: "room:alpha")
                        let sawDenied = collectorA.scopeEvents(for: "room:alpha").contains {
                            $0.status.isDenied && $0.watermarkSeq == 0
                        }
                        return alphaCount == 0 && alphaOutbox == 0 && sawDenied
                    }
                    XCTAssertEqual(clientA.scoped("room:beta").count(SyncV2E2ENote.self), 1, "Revoking room:alpha must preserve room:beta")

                    // 7. Explicit local evict(scopeKey:) -> EVICT != DELETE (server room:beta stays intact!)
                    let evictRes = try clientA.evict(scopeKey: "room:beta")
                    XCTAssertEqual(evictRes.modelRowsDeleted, 1)
                    XCTAssertEqual(clientA.scoped("room:beta").count(SyncV2E2ENote.self), 0)
                    XCTAssertEqual(try clientA.scopeStatus(for: "room:beta")?.watermarkSeq ?? 0, 0)

                    // Confirm server room:beta is untouched (EVICT never sends upstream deletes)
                    let serverBeta = try await backend.subscribeOrCatchUp(
                        SyncV2SubscribeRequest(tenantId: tenant, scopeKey: "room:beta", clientSeq: 0)
                    )
                    guard case .snapshotBootstrap(let betaSnap) = serverBeta else {
                        return XCTFail("Expected server snapshot for room:beta, got \(serverBeta)")
                    }
                    XCTAssertEqual(betaSnap.chunks.flatMap({ $0 }).count, 1, "Client evict() must NEVER delete rows on server")
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }
}
