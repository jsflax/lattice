import Foundation
import Lattice
import NIOConcurrencyHelpers
import NIOCore
import NIOWebSocket
import Vapor
import XCTest
@testable import LatticeServerKit

// MARK: - Test Binary WebSocket Client Harness

private actor SyncV2TestClient {
    private let ws: WebSocket
    private let codec: WireV2Codec
    private var incoming: [WireV2Frame] = []
    private var waiters: [CheckedContinuation<WireV2Frame?, Never>] = []
    private var closed = false
    private var closeWaiters: [CheckedContinuation<WebSocketErrorCode?, Never>] = []

    init(ws: WebSocket, codec: WireV2Codec = WireV2Codec()) {
        self.ws = ws
        self.codec = codec
    }

    nonisolated func attachOnEventLoop() {
        ws.onBinary { [weak self] _, bb in
            guard let self else { return }
            let data = Data(buffer: bb)
            Task {
                await self.handleBinary(data)
            }
        }
        ws.onClose.whenComplete { [weak self] _ in
            guard let self else { return }
            let code = self.ws.closeCode
            Task {
                await self.handleClose(code: code)
            }
        }
    }

    private func handleBinary(_ data: Data) {
        guard let frame = try? codec.decodeFrame(data) else { return }
        if !waiters.isEmpty {
            let cont = waiters.removeFirst()
            cont.resume(returning: frame)
        } else {
            incoming.append(frame)
        }
    }

    private func handleClose(code: WebSocketErrorCode?) {
        closed = true
        let pending = waiters
        waiters.removeAll()
        for w in pending { w.resume(returning: nil) }
        let cw = closeWaiters
        closeWaiters.removeAll()
        for w in cw { w.resume(returning: code) }
    }

    func send(_ frame: WireV2Frame) async throws {
        let encoded = try codec.encodeFrame(frame)
        let promise = ws.eventLoop.makePromise(of: Void.self)
        ws.send(raw: encoded, opcode: .binary, promise: promise)
        try await promise.futureResult.get()
    }

    func nextFrame(timeoutSeconds: Double = 5.0) async throws -> WireV2Frame {
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        if closed {
            throw CancellationError()
        }
        return try await withThrowingTaskGroup(of: WireV2Frame?.self) { group in
            group.addTask {
                await self.awaitNextRawFrame()
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let frame = first else {
                throw CancellationError()
            }
            return frame
        }
    }

    private func awaitNextRawFrame() async -> WireV2Frame? {
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        if closed { return nil }
        return await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func waitForClose(timeoutSeconds: Double = 5.0) async throws -> WebSocketErrorCode? {
        if closed { return ws.closeCode }
        return try await withThrowingTaskGroup(of: WebSocketErrorCode?.self) { group in
            group.addTask {
                await self.awaitCloseRaw()
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func awaitCloseRaw() async -> WebSocketErrorCode? {
        if closed { return ws.closeCode }
        return await withCheckedContinuation { cont in
            closeWaiters.append(cont)
        }
    }

    func close() async {
        if !ws.isClosed {
            try? await ws.close()
        }
    }
}

final class SyncV2RouterE2ETests: XCTestCase {
    private func makeManifest() -> LatticeSchemaManifest {
        LatticeSchemaManifest(
            schemaVersion: 1,
            models: [
                LatticeModelDescriptor(
                    tableId: 1,
                    name: "Room",
                    columns: [
                        LatticeColumnDescriptor(id: 1, name: "title", type: .text),
                        LatticeColumnDescriptor(id: 2, name: "version", type: .int64),
                    ]
                ),
                LatticeModelDescriptor(
                    tableId: 2,
                    name: "ImmutableNote",
                    columns: [
                        LatticeColumnDescriptor(id: 1, name: "body", type: .text),
                    ]
                ),
            ]
        )
    }

    private func connectClient(
        port: Int,
        path: String = "/sync/v2",
        headers: HTTPHeaders = ["Sec-WebSocket-Protocol": WireV2Codec.subprotocol],
        eventLoopGroup: any EventLoopGroup
    ) async throws -> SyncV2TestClient {
        let config = WebSocketClient.Configuration(maxFrameSize: 16 * 1024 * 1024)
        return try await withCheckedThrowingContinuation { cont in
            WebSocket.connect(
                to: "ws://127.0.0.1:\(port)\(path)",
                headers: headers,
                configuration: config,
                on: eventLoopGroup
            ) { ws in
                let client = SyncV2TestClient(ws: ws)
                client.attachOnEventLoop()
                cont.resume(returning: client)
            }.whenFailure { err in
                cont.resume(throwing: err)
            }
        }
    }

    private func withRunningApp<T>(
        configure: (Application) throws -> Void,
        body: (Application, Int) async throws -> T
    ) async throws -> T {
        let app = try await Application.make(Environment(name: "testing", arguments: ["vapor"]))
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 0
        do {
            try configure(app)
            try await app.startup()
            guard let port = app.http.server.shared.localAddress?.port else {
                throw URLError(.cannotConnectToHost)
            }
            let result = try await body(app, port)
            try await app.asyncShutdown()
            return result
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    // MARK: - Subprotocol Negotiation Unit Check

    func testSubprotocolNegotiationRFC6455() {
        let ok = SyncV2Router.negotiateUpgradeHeaders(
            for: ["Sec-WebSocket-Protocol": "chat, lattice.sync.v2"],
            requireSubprotocol: true
        )
        XCTAssertEqual(ok?.first(name: "Sec-WebSocket-Protocol"), WireV2Codec.subprotocol)

        let bad = SyncV2Router.negotiateUpgradeHeaders(
            for: ["Sec-WebSocket-Protocol": "lattice.sync.v1"],
            requireSubprotocol: false
        )
        XCTAssertNil(bad)

        let opt = SyncV2Router.negotiateUpgradeHeaders(for: [:], requireSubprotocol: false)
        XCTAssertNotNil(opt)
        XCTAssertNil(opt?.first(name: "Sec-WebSocket-Protocol"))

        let req = SyncV2Router.negotiateUpgradeHeaders(for: [:], requireSubprotocol: true)
        XCTAssertNil(req)
    }

    // MARK: - Full Vapor WebSocket E2E: Auth, 3-Branch Catch-Up, WritePolicyV2, CAS, Live Push & Ephemeral

    func testFullWebSocketE2EMultiplexedSyncWritePolicyAndEphemeral() async throws {
        let tenant = UUID()
        let userA = UUID()
        let userB = UUID()
        let manifest = makeManifest()
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("syncv2-e2e-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        let backend = try SQLiteSyncV2Backend(fileURL: dbURL, manifest: manifest)

        let authenticator = ClosureSyncV2Authenticator { hello, upgrade in
            switch hello.authMode {
            case .bearer:
                if hello.token == "tok-A" {
                    return SyncV2Principal(tenantId: tenant, userId: userA, sessionId: hello.clientId)
                }
                if hello.token == "tok-B" {
                    return SyncV2Principal(tenantId: tenant, userId: userB, sessionId: hello.clientId)
                }
                throw Abort(.unauthorized)
            case .transportManaged:
                if let cookieUser = upgrade.transportIdentity as? UUID {
                    return SyncV2Principal(tenantId: tenant, userId: cookieUser, sessionId: hello.clientId)
                }
                throw Abort(.unauthorized)
            }
        }

        let authorizer = ClosureScopeAuthorizer { _, scopeKey in
            if scopeKey == "room:secret" {
                return .deny(status: .deniedAuth, message: "not a member")
            }
            if scopeKey == "room:readonly" {
                return .allow(.readOnly)
            }
            return .allow(.readWrite)
        }

        let policy = WritePolicyV2(
            allowedOperations: [
                "Room": [.insert, .update, .delete],
                "ImmutableNote": [.insert],
            ],
            unlistedTables: .deny,
            immutableTables: ["ImmutableNote"],
            maxDeletesPerTransaction: 1
        )

        var relayHandle: SyncV2RelayHandle!
        do {
            try await withRunningApp(
                configure: { app in
                    relayHandle = app.configureSyncV2Relay(
                        path: ["sync", "v2"],
                        backend: backend,
                        authenticator: authenticator,
                        authorizer: authorizer,
                        writePolicy: policy,
                        configuration: SyncV2RouterConfiguration(
                            bootstrapChunkSize: 2,
                            schemaDigestPolicy: .matchIfNonEmpty,
                            requireSubprotocol: true
                        ),
                        upgradeExtractor: { req in
                            if req.cookies["orbital_session"]?.string == "browser-ticket-B" {
                                return userB
                            }
                            return nil
                        }
                    )
                },
                body: { app, port in
                    // Seed room:quiet (seq=1) and prune changelog (>7d simulation) so Client A hits Branch 1!
                    let baseMs = HLCClock.systemUnixMs()
                    let quietRowId = UUID()
                    let hSeed = HLC(physicalMs: baseMs)
                    _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
                        tenantId: tenant, txId: 1, scopeKey: "room:quiet", txHLC: hSeed, originActor: 1,
                        instructions: [
                            .insertObject(tableId: 1, globalId: quietRowId, hlc: hSeed, actorHash: 1, columns: [
                                WireV2ColumnUpdate(colId: 1, value: .string("Quiet"), colHLC: hSeed, actorHash: 1)
                            ])
                        ]
                    ))
                    _ = try await backend.pruneChangelog(olderThan: Date().addingTimeInterval(60))

                    // Seed room:cold with 2 rows (head_seq = 2)
                    let coldRow1 = UUID()
                    let coldRow2 = UUID()
                    for (i, gid) in [(1, coldRow1), (2, coldRow2)] {
                        let h = HLC(physicalMs: baseMs + UInt64(i))
                        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
                            tenantId: tenant, txId: UInt64(i), scopeKey: "room:cold", txHLC: h, originActor: 1,
                            instructions: [
                                .insertObject(tableId: 1, globalId: gid, hlc: h, actorHash: 1, columns: [
                                    WireV2ColumnUpdate(colId: 1, value: .string("Cold \(i)"), colHLC: h, actorHash: 1),
                                    WireV2ColumnUpdate(colId: 2, value: .int64(Int64(i)), colHLC: h, actorHash: 1),
                                ])
                            ]
                        ))
                    }

                    // 1. Connect Client A using `.bearer` auth
                    let clientA = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    let clientB = try await connectClient(
                        port: port,
                        headers: [
                            "Sec-WebSocket-Protocol": WireV2Codec.subprotocol,
                            "Cookie": "orbital_session=browser-ticket-B",
                        ],
                        eventLoopGroup: app.eventLoopGroup
                    )

                    do {
                        try await clientA.send(WireV2Frame(
                            requestId: 1,
                            payload: .hello(
                                authMode: .bearer,
                                token: "tok-A",
                                clientId: "mac-a",
                                actorHash: 0x11,
                                schemaDigest: manifest.schemaDigest,
                                clientHLC: hSeed,
                                capabilities: [.intern, .ephemeral],
                                clientVersion: "Test/4.0"
                            )
                        ))
                        let ackA = try await clientA.nextFrame()
                        guard case .helloAck(_, _, let negA, let maxBytes, let internTable) = ackA.payload else {
                            XCTFail("Expected HELLO_ACK, got \(ackA)")
                            await clientA.close(); await clientB.close(); return
                        }
                        XCTAssertEqual(ackA.requestId, 1)
                        XCTAssertEqual(negA, [.intern, .ephemeral])
                        XCTAssertEqual(maxBytes, UInt64(WireV2Codec.maxUncompressedFrameBytes))
                        XCTAssertEqual(internTable.tables.count, 2)

                        // 2. Client B HELLO using `.transportManaged` browser cookie auth (empty token!)
                        try await clientB.send(WireV2Frame(
                            requestId: 1,
                            payload: .hello(
                                authMode: .transportManaged,
                                token: "",
                                clientId: "web-b",
                                actorHash: 0x22,
                                schemaDigest: Data(),
                                clientHLC: hSeed,
                                capabilities: [.intern, .ephemeral],
                                clientVersion: "LatticeJS/2.0"
                            )
                        ))
                        let ackB = try await clientB.nextFrame()
                        guard case .helloAck = ackB.payload else {
                            XCTFail("Expected HELLO_ACK for transport_managed browser client, got \(ackB)")
                            await clientA.close(); await clientB.close(); return
                        }

                        // 3. PING -> PONG round-trip
                        try await clientA.send(WireV2Frame(requestId: 7, payload: .ping(clientTimeMs: 4242)))
                        let pong = try await clientA.nextFrame()
                        guard case .pong(4242, let serverMs, let serverHLC) = pong.payload else {
                            XCTFail("Expected PONG, got \(pong)")
                            await clientA.close(); await clientB.close(); return
                        }
                        XCTAssertEqual(pong.requestId, 7)
                        XCTAssertGreaterThan(serverMs, 0)
                        XCTAssertGreaterThan(serverHLC.rawValue, 0)

                        // 4. Multiplexed SUBSCRIBE covering Branch 1 (pruned quiet), Branch 3 (cold), and DENIED!
                        try await clientA.send(WireV2Frame(
                            requestId: 2,
                            payload: .subscribe(scopes: [
                                WireV2ScopeCursor(scopeKey: "room:quiet", clientSeq: 1),  // Branch 1 -> 0 bytes!
                                WireV2ScopeCursor(scopeKey: "room:cold", clientSeq: 0),   // Branch 3 -> BOOTSTRAP!
                                WireV2ScopeCursor(scopeKey: "room:secret", clientSeq: 0), // DENIED_AUTH!
                            ])
                        ))
                        let subAckA = try await clientA.nextFrame()
                        guard case .subAck(let subEntriesA) = subAckA.payload else {
                            XCTFail("Expected SUB_ACK, got \(subAckA)")
                            await clientA.close(); await clientB.close(); return
                        }
                        XCTAssertEqual(subEntriesA.count, 3)
                        XCTAssertEqual(subEntriesA[0].status, .stream)
                        XCTAssertEqual(subEntriesA[0].watermarkSeq, 1)
                        XCTAssertEqual(subEntriesA[1].status, .bootstrap)
                        XCTAssertEqual(subEntriesA[1].watermarkSeq, 2)
                        XCTAssertEqual(subEntriesA[2].status, .deniedAuth)

                        let bBegin = try await clientA.nextFrame()
                        guard case .bootstrapBegin("room:cold", 2, _, 2) = bBegin.payload else {
                            XCTFail("Expected BOOTSTRAP_BEGIN for room:cold, got \(bBegin)")
                            await clientA.close(); await clientB.close(); return
                        }
                        let bChunk = try await clientA.nextFrame()
                        guard case .bootstrapChunk("room:cold", 0, let bInstrs) = bChunk.payload else {
                            XCTFail("Expected BOOTSTRAP_CHUNK(0), got \(bChunk)")
                            await clientA.close(); await clientB.close(); return
                        }
                        XCTAssertEqual(bInstrs.count, 2)
                        let bEnd = try await clientA.nextFrame()
                        guard case .bootstrapEnd("room:cold", 2) = bEnd.payload else {
                            XCTFail("Expected BOOTSTRAP_END(2), got \(bEnd)")
                            await clientA.close(); await clientB.close(); return
                        }

                        // Client B subscribes to room:cold at seq=1 (Branch 2 incremental catch-up!)
                        try await clientB.send(WireV2Frame(
                            requestId: 2,
                            payload: .subscribe(scopes: [WireV2ScopeCursor(scopeKey: "room:cold", clientSeq: 1)])
                        ))
                        let subAckB = try await clientB.nextFrame()
                        guard case .subAck(let entriesB) = subAckB.payload,
                              entriesB.first?.status == .stream else {
                            XCTFail("Expected SUB_ACK(STREAM) for Branch 2, got \(subAckB)")
                            await clientA.close(); await clientB.close(); return
                        }
                        let catchUpTxB = try await clientB.nextFrame()
                        guard case .streamTx("room:cold", 2, _, _, _) = catchUpTxB.payload else {
                            XCTFail("Expected Branch 2 STREAM_TX(seq=2), got \(catchUpTxB)")
                            await clientA.close(); await clientB.close(); return
                        }

                        // 5. Client A uploads a valid mutation -> ACK to A + live STREAM_TX(seq=3) to B!
                        let hLive = HLC(physicalMs: baseMs + 50)
                        try await clientA.send(WireV2Frame(
                            requestId: 3,
                            payload: .uploadTx(
                                txId: 101,
                                scopeKey: "room:cold",
                                txHLC: hLive,
                                originActor: 0x11,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: coldRow1, columns: [
                                        WireV2ColumnUpdate(colId: 1, value: .string("Updated Live!"), colHLC: hLive, actorHash: 0x11)
                                    ])
                                ]
                            )
                        ))
                        let uploadRespA = try await clientA.nextFrame()
                        let uploadRespA2 = try await clientA.nextFrame()
                        let framesA = [uploadRespA.payload, uploadRespA2.payload]
                        XCTAssertTrue(framesA.contains { if case .ack(101, "room:cold", 3, _) = $0 { return true }; return false })
                        XCTAssertTrue(framesA.contains { if case .streamTx("room:cold", 3, _, _, _) = $0 { return true }; return false })

                        let livePushB = try await clientB.nextFrame()
                        guard case .streamTx("room:cold", 3, _, 0x11, let liveInstrs) = livePushB.payload else {
                            XCTFail("Expected live STREAM_TX(seq=3) on Client B, got \(livePushB)")
                            await clientA.close(); await clientB.close(); return
                        }
                        XCTAssertEqual(liveInstrs.count, 1)

                        // 6. WritePolicyV2 rejection (updating ImmutableNote -> NACK(.policy))
                        try await clientA.send(WireV2Frame(
                            requestId: 4,
                            payload: .uploadTx(
                                txId: 102,
                                scopeKey: "room:cold",
                                txHLC: hLive,
                                originActor: 0x11,
                                instructions: [
                                    .updateColumns(tableId: 2, globalId: UUID(), columns: [
                                        WireV2ColumnUpdate(colId: 1, value: .string("illegal"), colHLC: hLive, actorHash: 0x11)
                                    ])
                                ]
                            )
                        ))
                        let nackPolicy = try await clientA.nextFrame()
                        guard case .nack(102, "room:cold", .policy, _, 0) = nackPolicy.payload else {
                            XCTFail("Expected NACK(.policy), got \(nackPolicy)")
                            await clientA.close(); await clientB.close(); return
                        }

                        // 7. Read-only scope write -> NACK(.policy)
                        try await clientA.send(WireV2Frame(
                            requestId: 5,
                            payload: .uploadTx(
                                txId: 103,
                                scopeKey: "room:readonly",
                                txHLC: hLive,
                                originActor: 0x11,
                                instructions: [
                                    .insertObject(tableId: 1, globalId: UUID(), hlc: hLive, actorHash: 0x11, columns: [])
                                ]
                            )
                        ))
                        let nackRO = try await clientA.nextFrame()
                        guard case .nack(103, "room:readonly", .policy, _, 0) = nackRO.payload else {
                            XCTFail("Expected NACK(.policy) on read-only scope, got \(nackRO)")
                            await clientA.close(); await clientB.close(); return
                        }

                        // 8. CAS conflict -> NACK(.casConflict)
                        try await clientA.send(WireV2Frame(
                            requestId: 6,
                            payload: .uploadTx(
                                txId: 104,
                                scopeKey: "room:cold",
                                txHLC: hLive,
                                originActor: 0x11,
                                instructions: [
                                    .assertCondition(tableId: 1, globalId: coldRow1, colId: 2, expectedValue: .int64(999))
                                ]
                            )
                        ))
                        let nackCAS = try await clientA.nextFrame()
                        guard case .nack(104, "room:cold", .casConflict, _, 0) = nackCAS.payload else {
                            XCTFail("Expected NACK(.casConflict), got \(nackCAS)")
                            await clientA.close(); await clientB.close(); return
                        }

                        // 9. Unlogged EPHEMERAL_DELTA sideband fan-out (A -> B) writes 0 rows to lattice_changelog!
                        let changelogBeforeEph = try await backend.retainedChangelogCount(tenantId: tenant, scopeKey: "room:cold")
                        let tokenStreamId = UUID()
                        for seq in UInt64(1)...5 {
                            try await clientA.send(WireV2Frame(
                                requestId: 0,
                                payload: .ephemeralDelta(
                                    scopeKey: "room:cold",
                                    streamId: tokenStreamId,
                                    seq: seq,
                                    payload: Data("tok-\(seq)".utf8)
                                )
                            ))
                        }
                        var receivedEphB: [UInt64] = []
                        for _ in 1...5 {
                            let f = try await clientB.nextFrame()
                            guard case .ephemeralDelta("room:cold", tokenStreamId, let s, let payload) = f.payload else {
                                XCTFail("Expected EPHEMERAL_DELTA on Client B, got \(f)")
                                await clientA.close(); await clientB.close(); return
                            }
                            XCTAssertEqual(String(data: payload, encoding: .utf8), "tok-\(s)")
                            receivedEphB.append(s)
                        }
                        XCTAssertEqual(receivedEphB, [1, 2, 3, 4, 5])
                        let changelogAfterEph = try await backend.retainedChangelogCount(tenantId: tenant, scopeKey: "room:cold")
                        XCTAssertEqual(changelogAfterEph, changelogBeforeEph, "EPHEMERAL_DELTA must never touch lattice_changelog")

                        let count = await relayHandle.activeConnectionCount(tenantId: tenant)
                        XCTAssertEqual(count, 2)

                        await clientA.close()
                        await clientB.close()
                    } catch {
                        await clientA.close()
                        await clientB.close()
                        throw error
                    }
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }

    // MARK: - In-Place AUTH_REFRESH & Live SCOPE_REVOKED (Zero Reconnect)

    func testInPlaceAuthRefreshAndLiveScopeRevokedWithoutDisconnect() async throws {
        let tenant = UUID()
        let userA = UUID()
        let manifest = makeManifest()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: manifest)

        let allowedScopesBox = NIOLockedValueBox<Set<String>>(["room:a", "room:b"])
        let authenticator = ClosureSyncV2Authenticator(
            authenticate: { hello, _ in
                switch hello.token {
                case "short-lived":
                    return SyncV2Principal(
                        tenantId: tenant,
                        userId: userA,
                        sessionId: hello.clientId,
                        roles: ["member"],
                        expiresAt: Date().addingTimeInterval(0.25)
                    )
                default:
                    throw Abort(.unauthorized)
                }
            },
            refresh: { current, _, token, _ in
                guard token == "refreshed-tok" else { throw Abort(.unauthorized) }
                return SyncV2Principal(
                    tenantId: current.tenantId,
                    userId: current.userId,
                    sessionId: current.sessionId,
                    roles: ["member"],
                    expiresAt: Date().addingTimeInterval(3600)
                )
            }
        )

        let authorizer = ClosureScopeAuthorizer { _, scopeKey in
            let allowed = allowedScopesBox.withLockedValue { $0.contains(scopeKey) }
            return allowed ? .allow(.readWrite) : .deny(status: .deniedAuth, message: "removed from \(scopeKey)")
        }

        var relayHandle: SyncV2RelayHandle!
        do {
            try await withRunningApp(
                configure: { app in
                    relayHandle = app.configureSyncV2Relay(
                        path: ["sync", "v2"],
                        backend: backend,
                        authenticator: authenticator,
                        authorizer: authorizer
                    )
                },
                body: { app, port in
                    let client = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    do {
                        let nowHLC = HLC(physicalMs: HLCClock.systemUnixMs())
                        try await client.send(WireV2Frame(
                            requestId: 1,
                            payload: .hello(
                                authMode: .bearer, token: "short-lived", clientId: "dev-refresh", actorHash: 1,
                                schemaDigest: Data(), clientHLC: nowHLC, capabilities: [.intern, .ephemeral], clientVersion: "4.0"
                            )
                        ))
                        _ = try await client.nextFrame() // HELLO_ACK

                        try await client.send(WireV2Frame(
                            requestId: 2,
                            payload: .subscribe(scopes: [
                                WireV2ScopeCursor(scopeKey: "room:a", clientSeq: 0),
                                WireV2ScopeCursor(scopeKey: "room:b", clientSeq: 0),
                            ])
                        ))
                        _ = try await client.nextFrame() // SUB_ACK
                        _ = try await client.nextFrame() // BOOTSTRAP_BEGIN room:a
                        _ = try await client.nextFrame() // BOOTSTRAP_END room:a
                        _ = try await client.nextFrame() // BOOTSTRAP_BEGIN room:b
                        _ = try await client.nextFrame() // BOOTSTRAP_END room:b

                        try await Task.sleep(for: .milliseconds(320))

                        let rowId = UUID()
                        let h2 = HLC(physicalMs: HLCClock.systemUnixMs())
                        try await client.send(WireV2Frame(
                            requestId: 3,
                            payload: .uploadTx(
                                txId: 1, scopeKey: "room:b", txHLC: h2, originActor: 1,
                                instructions: [
                                    .insertObject(tableId: 1, globalId: rowId, hlc: h2, actorHash: 1, columns: [
                                        WireV2ColumnUpdate(colId: 1, value: .string("after-refresh"), colHLC: h2, actorHash: 1)
                                    ])
                                ]
                            )
                        ))
                        let nackExpired = try await client.nextFrame()
                        guard case .nack(1, "room:b", .auth, _, 0) = nackExpired.payload else {
                            XCTFail("Expected NACK(.auth) on expired token, got \(nackExpired)")
                            await client.close(); return
                        }

                        allowedScopesBox.withLockedValue { _ = $0.remove("room:a") }
                        try await client.send(WireV2Frame(
                            requestId: 4,
                            payload: .authRefresh(authMode: .bearer, token: "refreshed-tok")
                        ))
                        try await client.send(WireV2Frame(
                            requestId: 5,
                            payload: .uploadTx(
                                txId: 1, scopeKey: "room:b", txHLC: h2, originActor: 1,
                                instructions: [
                                    .insertObject(tableId: 1, globalId: rowId, hlc: h2, actorHash: 1, columns: [
                                        WireV2ColumnUpdate(colId: 1, value: .string("after-refresh"), colHLC: h2, actorHash: 1)
                                    ])
                                ]
                            )
                        ))

                        var sawRevokedA = false
                        var sawAckB = false
                        var sawStreamB = false
                        for _ in 0..<3 {
                            let f = try await client.nextFrame()
                            switch f.payload {
                            case .scopeRevoked("room:a", .accessRevoked, _):
                                sawRevokedA = true
                            case .ack(1, "room:b", 1, _):
                                sawAckB = true
                            case .streamTx("room:b", 1, _, _, _):
                                sawStreamB = true
                            default:
                                XCTFail("Unexpected frame after AUTH_REFRESH: \(f)")
                            }
                        }
                        XCTAssertTrue(sawRevokedA)
                        XCTAssertTrue(sawAckB)
                        XCTAssertTrue(sawStreamB)

                        await relayHandle.revokeScope(
                            tenantId: tenant,
                            userId: userA,
                            scopeKey: "room:b",
                            reason: .scopeDeleted,
                            message: "room deleted"
                        )
                        let revokedB = try await client.nextFrame()
                        guard case .scopeRevoked("room:b", .scopeDeleted, "room deleted") = revokedB.payload else {
                            XCTFail("Expected imperative SCOPE_REVOKED for room:b, got \(revokedB)")
                            await client.close(); return
                        }
                        await client.close()
                    } catch {
                        await client.close()
                        throw error
                    }
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }

    func testInvalidHelloBearerClosesWithPolicyViolation() async throws {
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: makeManifest())
        let authenticator = ClosureSyncV2Authenticator { _, _ in
            throw Abort(.unauthorized)
        }
        do {
            try await withRunningApp(
                configure: { app in
                    app.configureSyncV2Relay(path: ["sync", "v2"], backend: backend, authenticator: authenticator)
                },
                body: { app, port in
                    let client = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    try await client.send(WireV2Frame(
                        requestId: 1,
                        payload: .hello(
                            authMode: .bearer, token: "wrong", clientId: "bad", actorHash: 1,
                            schemaDigest: Data(), clientHLC: .zero, capabilities: [.intern], clientVersion: "4.0"
                        )
                    ))
                    let closeCode = try await client.waitForClose()
                    XCTAssertEqual(closeCode, .policyViolation)
                    await client.close()
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }

    func testUnsubscribeCrossScopeMoveGuardAndReauthorizeAll() async throws {
        let tenant = UUID()
        let user = UUID()
        let manifest = makeManifest()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: manifest)

        let allowedBox = NIOLockedValueBox<Set<String>>(["room:open", "room:temp"])
        let authenticator = ClosureSyncV2Authenticator { hello, _ in
            SyncV2Principal(tenantId: tenant, userId: user, sessionId: hello.clientId)
        }
        let authorizer = ClosureScopeAuthorizer { _, scopeKey in
            let ok = allowedBox.withLockedValue { $0.contains(scopeKey) }
            return ok ? .allow(.readWrite) : .deny(status: .deniedAuth, message: "forbidden scope \(scopeKey)")
        }

        var relayHandle: SyncV2RelayHandle!
        do {
            try await withRunningApp(
                configure: { app in
                    relayHandle = Lattice.configureSyncV2Relay(
                        on: app,
                        path: ["sync", "v2"],
                        backend: backend,
                        authenticator: authenticator,
                        authorizer: authorizer
                    )
                },
                body: { app, port in
                    let client = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    do {
                        let nowHLC = HLC(physicalMs: HLCClock.systemUnixMs())
                        try await client.send(WireV2Frame(
                            requestId: 1,
                            payload: .hello(
                                authMode: .bearer, token: "ok", clientId: "u1", actorHash: 1,
                                schemaDigest: Data(), clientHLC: nowHLC, capabilities: [.intern, .ephemeral], clientVersion: "4.0"
                            )
                        ))
                        _ = try await client.nextFrame() // HELLO_ACK

                        try await client.send(WireV2Frame(
                            requestId: 2,
                            payload: .subscribe(scopes: [
                                WireV2ScopeCursor(scopeKey: "room:open", clientSeq: 0),
                                WireV2ScopeCursor(scopeKey: "room:temp", clientSeq: 0),
                            ])
                        ))
                        _ = try await client.nextFrame() // SUB_ACK
                        _ = try await client.nextFrame() // BEGIN open
                        _ = try await client.nextFrame() // END open
                        _ = try await client.nextFrame() // BEGIN temp
                        _ = try await client.nextFrame() // END temp

                        let countsBefore = await relayHandle.activeScopeSubscriberCounts(tenantId: tenant)
                        XCTAssertEqual(countsBefore["room:open"], 1)
                        XCTAssertEqual(countsBefore["room:temp"], 1)

                        let rowId = UUID()
                        try await client.send(WireV2Frame(
                            requestId: 3,
                            payload: .uploadTx(
                                txId: 1,
                                scopeKey: "room:open",
                                txHLC: nowHLC,
                                originActor: 1,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: rowId, columns: [
                                        WireV2ColumnUpdate(colId: 0, value: .string("room:forbidden"), colHLC: nowHLC, actorHash: 1)
                                    ])
                                ]
                            )
                        ))
                        let nackMove = try await client.nextFrame()
                        guard case .nack(1, "room:open", .auth, _, 0) = nackMove.payload else {
                            XCTFail("Expected NACK(.auth) blocking cross-scope move into unauthorized scope, got \(nackMove)")
                            await client.close(); return
                        }

                        try await client.send(WireV2Frame(requestId: 4, payload: .unsubscribe(scopeKeys: ["room:open"])))
                        try await client.send(WireV2Frame(requestId: 5, payload: .ping(clientTimeMs: 99)))
                        let pong = try await client.nextFrame()
                        guard case .pong(99, _, _) = pong.payload else {
                            XCTFail("Expected PONG barrier")
                            await client.close(); return
                        }

                        let countsAfterUnsub = await relayHandle.activeScopeSubscriberCounts(tenantId: tenant)
                        XCTAssertNil(countsAfterUnsub["room:open"])
                        XCTAssertEqual(countsAfterUnsub["room:temp"], 1)

                        allowedBox.withLockedValue { _ = $0.remove("room:temp") }
                        await relayHandle.reauthorizeAll()
                        let revoked = try await client.nextFrame()
                        guard case .scopeRevoked("room:temp", .accessRevoked, _) = revoked.payload else {
                            XCTFail("Expected SCOPE_REVOKED from reauthorizeAll(), got \(revoked)")
                            await client.close(); return
                        }
                        await client.close()
                    } catch {
                        await client.close()
                        throw error
                    }
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }

    func testAuditE2E_PreHelloPingClosedAndCrossScopeStealCASOracleBlockedOverWS() async throws {
        let tenant = UUID()
        let attacker = UUID()
        let manifest = makeManifest()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: manifest)

        // Seed a confidential row in room:secret directly in backend
        let victimRowId = UUID()
        let hSeed = HLC(physicalMs: HLCClock.systemUnixMs())
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 1, scopeKey: "room:secret", txHLC: hSeed, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: victimRowId, hlc: hSeed, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("CONFIDENTIAL"), colHLC: hSeed, actorHash: 1),
                    WireV2ColumnUpdate(colId: 2, value: .int64(42), colHLC: hSeed, actorHash: 1),
                ])
            ]
        ))

        let authenticator = ClosureSyncV2Authenticator { hello, _ in
            SyncV2Principal(tenantId: tenant, userId: attacker, sessionId: hello.clientId)
        }
        let authorizer = ClosureScopeAuthorizer { _, scopeKey in
            scopeKey == "room:attacker"
                ? .allow(.readWrite)
                : .deny(status: .deniedAuth, message: "access denied")
        }

        do {
            try await withRunningApp(
                configure: { app in
                    app.configureSyncV2Relay(
                        path: ["sync", "v2"],
                        backend: backend,
                        authenticator: authenticator,
                        authorizer: authorizer
                    )
                },
                body: { app, port in
                    // 1. Pre-HELLO PING MUST close with .policyViolation (never reply PONG or tick server clock)
                    let unauthClient = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    try await unauthClient.send(WireV2Frame(requestId: 1, payload: .ping(clientTimeMs: 123)))
                    let closeCode = try await unauthClient.waitForClose()
                    XCTAssertEqual(closeCode, .policyViolation)
                    await unauthClient.close()

                    // 2. Authenticated attacker with .readWrite ONLY on room:attacker tries cross-scope steal,
                    //    update, erase, and CAS read oracle against victimRowId in room:secret!
                    let client = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    do {
                        let hNow = HLC(physicalMs: HLCClock.systemUnixMs())
                        try await client.send(WireV2Frame(
                            requestId: 1,
                            payload: .hello(
                                authMode: .bearer, token: "att", clientId: "att-1", actorHash: 9,
                                schemaDigest: Data(), clientHLC: hNow, capabilities: [.intern], clientVersion: "4.0"
                            )
                        ))
                        _ = try await client.nextFrame() // HELLO_ACK

                        // Cross-scope steal (colId 0 -> room:attacker)
                        try await client.send(WireV2Frame(
                            requestId: 2,
                            payload: .uploadTx(
                                txId: 10, scopeKey: "room:attacker", txHLC: hNow, originActor: 9,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: victimRowId, columns: [
                                        WireV2ColumnUpdate(colId: 0, value: .string("room:attacker"), colHLC: hNow, actorHash: 9)
                                    ])
                                ]
                            )
                        ))
                        let nackSteal = try await client.nextFrame()
                        guard case .nack(10, "room:attacker", .policy, _, 0) = nackSteal.payload else {
                            XCTFail("Expected NACK(.policy) blocking cross-scope steal over WS, got \(nackSteal)")
                            await client.close(); return
                        }

                        // Cross-scope erase
                        try await client.send(WireV2Frame(
                            requestId: 3,
                            payload: .uploadTx(
                                txId: 11, scopeKey: "room:attacker", txHLC: hNow, originActor: 9,
                                instructions: [.eraseObject(tableId: 1, globalId: victimRowId, deletedHLC: hNow, actorHash: 9)]
                            )
                        ))
                        let nackErase = try await client.nextFrame()
                        guard case .nack(11, "room:attacker", .policy, _, 0) = nackErase.payload else {
                            XCTFail("Expected NACK(.policy) blocking cross-scope erase over WS, got \(nackErase)")
                            await client.close(); return
                        }

                        // Cross-scope CAS read oracle probe (matching exact value 42 MUST still return casConflict!)
                        try await client.send(WireV2Frame(
                            requestId: 4,
                            payload: .uploadTx(
                                txId: 12, scopeKey: "room:attacker", txHLC: hNow, originActor: 9,
                                instructions: [.assertCondition(tableId: 1, globalId: victimRowId, colId: 2, expectedValue: .int64(42))]
                            )
                        ))
                        let nackOracle = try await client.nextFrame()
                        guard case .nack(12, "room:attacker", .casConflict, _, 0) = nackOracle.payload else {
                            XCTFail("Expected NACK(.casConflict) blocking CAS oracle over WS, got \(nackOracle)")
                            await client.close(); return
                        }

                        // Seed attacker's own legitimate row in room:attacker, then test #51 regressions:
                        // duplicate colId==0 smuggling, empty colId==0, non-string colId==0, and empty scopeKey!
                        let attackerRowId = UUID()
                        let hNext = HLC(physicalMs: hNow.physicalMs, logical: hNow.logical + 1)
                        try await client.send(WireV2Frame(
                            requestId: 5,
                            payload: .uploadTx(
                                txId: 13, scopeKey: "room:attacker", txHLC: hNow, originActor: 9,
                                instructions: [
                                    .insertObject(tableId: 1, globalId: attackerRowId, hlc: hNow, actorHash: 9, columns: [
                                        WireV2ColumnUpdate(colId: 1, value: .string("AttackerRow"), colHLC: hNow, actorHash: 9)
                                    ])
                                ]
                            )
                        ))
                        let ackSeed = try await client.nextFrame()
                        guard case .ack(13, "room:attacker", _, _) = ackSeed.payload else {
                            XCTFail("Expected ACK seeding attacker's own row, got \(ackSeed)")
                            await client.close(); return
                        }

                        // #51 Repro 1: Duplicate colId==0 smuggling via UpdateColumns
                        // ([colId 0 = "room:attacker" @ hNow, colId 0 = "room:secret" @ hNext]) MUST be denied with .auth!
                        try await client.send(WireV2Frame(
                            requestId: 6,
                            payload: .uploadTx(
                                txId: 14, scopeKey: "room:attacker", txHLC: hNext, originActor: 9,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: attackerRowId, columns: [
                                        WireV2ColumnUpdate(colId: 0, value: .string("room:attacker"), colHLC: hNow, actorHash: 9),
                                        WireV2ColumnUpdate(colId: 0, value: .string("room:secret"), colHLC: hNext, actorHash: 9),
                                    ])
                                ]
                            )
                        ))
                        let nackDupUpdate = try await client.nextFrame()
                        guard case .nack(14, "room:attacker", .auth, _, 0) = nackDupUpdate.payload else {
                            XCTFail("Expected NACK(.auth) blocking duplicate colId==0 UpdateColumns smuggling, got \(nackDupUpdate)")
                            await client.close(); return
                        }

                        // #51 Repro 2: Duplicate colId==0 smuggling via InsertObject MUST be denied with .auth!
                        try await client.send(WireV2Frame(
                            requestId: 7,
                            payload: .uploadTx(
                                txId: 15, scopeKey: "room:attacker", txHLC: hNext, originActor: 9,
                                instructions: [
                                    .insertObject(tableId: 1, globalId: attackerRowId, hlc: hNext, actorHash: 9, columns: [
                                        WireV2ColumnUpdate(colId: 0, value: .string("room:attacker"), colHLC: hNow, actorHash: 9),
                                        WireV2ColumnUpdate(colId: 0, value: .string("room:secret"), colHLC: hNext, actorHash: 9),
                                    ])
                                ]
                            )
                        ))
                        let nackDupInsert = try await client.nextFrame()
                        guard case .nack(15, "room:attacker", .auth, _, 0) = nackDupInsert.payload else {
                            XCTFail("Expected NACK(.auth) blocking duplicate colId==0 InsertObject smuggling, got \(nackDupInsert)")
                            await client.close(); return
                        }

                        // #51 Repro 3: Empty-string colId==0 MUST be rejected with NACK(.policy)!
                        try await client.send(WireV2Frame(
                            requestId: 8,
                            payload: .uploadTx(
                                txId: 16, scopeKey: "room:attacker", txHLC: hNext, originActor: 9,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: attackerRowId, columns: [
                                        WireV2ColumnUpdate(colId: 0, value: .string(""), colHLC: hNext, actorHash: 9)
                                    ])
                                ]
                            )
                        ))
                        let nackEmptyCol0 = try await client.nextFrame()
                        guard case .nack(16, "room:attacker", .policy, _, 0) = nackEmptyCol0.payload else {
                            XCTFail("Expected NACK(.policy) rejecting empty colId==0, got \(nackEmptyCol0)")
                            await client.close(); return
                        }

                        // #51 Repro 4: Non-string colId==0 MUST be rejected with NACK(.policy)!
                        try await client.send(WireV2Frame(
                            requestId: 9,
                            payload: .uploadTx(
                                txId: 17, scopeKey: "room:attacker", txHLC: hNext, originActor: 9,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: attackerRowId, columns: [
                                        WireV2ColumnUpdate(colId: 0, value: .int64(999), colHLC: hNext, actorHash: 9)
                                    ])
                                ]
                            )
                        ))
                        let nackNonStringCol0 = try await client.nextFrame()
                        guard case .nack(17, "room:attacker", .policy, _, 0) = nackNonStringCol0.payload else {
                            XCTFail("Expected NACK(.policy) rejecting non-string colId==0, got \(nackNonStringCol0)")
                            await client.close(); return
                        }

                        // #51 Repro 5: Empty upload scopeKey MUST be rejected with NACK(.policy)!
                        try await client.send(WireV2Frame(
                            requestId: 10,
                            payload: .uploadTx(
                                txId: 18, scopeKey: "", txHLC: hNext, originActor: 9,
                                instructions: [
                                    .updateColumns(tableId: 1, globalId: attackerRowId, columns: [
                                        WireV2ColumnUpdate(colId: 1, value: .string("x"), colHLC: hNext, actorHash: 9)
                                    ])
                                ]
                            )
                        ))
                        let nackEmptyScope = try await client.nextFrame()
                        guard case .nack(18, "", .policy, _, 0) = nackEmptyScope.payload else {
                            XCTFail("Expected NACK(.policy) rejecting empty upload scopeKey, got \(nackEmptyScope)")
                            await client.close(); return
                        }

                        // Confirm victim row in room:secret is 100% untouched (still only 1 row, no smuggled ScopeEnter)
                        // and attackerRowId remains in room:attacker!
                        let secretSnap = try await backend.subscribeOrCatchUp(
                            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: "room:secret", clientSeq: 0)
                        )
                        guard case .snapshotBootstrap(let snap) = secretSnap,
                              snap.chunks.flatMap({ $0 }).count == 1 else {
                            XCTFail("Victim row in room:secret must remain intact with no smuggled rows")
                            await client.close(); return
                        }
                        let attackerSnap = try await backend.subscribeOrCatchUp(
                            SyncV2SubscribeRequest(tenantId: tenant, scopeKey: "room:attacker", clientSeq: 0)
                        )
                        guard case .snapshotBootstrap(let aSnap) = attackerSnap,
                              aSnap.chunks.flatMap({ $0 }).count == 1 else {
                            XCTFail("Attacker row must remain in room:attacker")
                            await client.close(); return
                        }

                        await client.close()
                    } catch {
                        await client.close()
                        throw error
                    }
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }

    func testAuditE2E_MultiScopeSubscribeMidBatchRevocationPreventsBootstrapLeak() async throws {
        let tenant = UUID()
        let user = UUID()
        let manifest = makeManifest()
        let backend = try SQLiteSyncV2Backend(path: ":memory:", manifest: manifest)

        let hSeed = HLC(physicalMs: HLCClock.systemUnixMs())
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 1, scopeKey: "room:first", txHLC: hSeed, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: hSeed, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("First"), colHLC: hSeed, actorHash: 1)
                ])
            ]
        ))
        _ = try await backend.applyUploadTransaction(SyncV2UploadRequest(
            tenantId: tenant, txId: 2, scopeKey: "room:second", txHLC: hSeed, originActor: 1,
            instructions: [
                .insertObject(tableId: 1, globalId: UUID(), hlc: hSeed, actorHash: 1, columns: [
                    WireV2ColumnUpdate(colId: 1, value: .string("Second-Should-Not-Leak"), colHLC: hSeed, actorHash: 1)
                ])
            ]
        ))

        let authenticator = ClosureSyncV2Authenticator { hello, _ in
            SyncV2Principal(tenantId: tenant, userId: user, sessionId: hello.clientId)
        }
        var relayHandle: SyncV2RelayHandle!
        do {
            try await withRunningApp(
                configure: { app in
                    relayHandle = app.configureSyncV2Relay(
                        path: ["sync", "v2"],
                        backend: backend,
                        authenticator: authenticator
                    )
                },
                body: { app, port in
                    let handle = relayHandle!
                    _syncV2BeforeSubscribeDeliveryForTesting.withLockedValue { slot in
                        slot = { scopeKey in
                            // Revoke room:second right as room:first begins streaming!
                            if scopeKey == "room:first" {
                                await handle.revokeScope(
                                    tenantId: tenant,
                                    userId: user,
                                    scopeKey: "room:second",
                                    reason: .accessRevoked,
                                    message: "revoked mid-batch"
                                )
                            }
                        }
                    }
                    defer { _syncV2BeforeSubscribeDeliveryForTesting.withLockedValue { $0 = nil } }

                    let client = try await connectClient(port: port, eventLoopGroup: app.eventLoopGroup)
                    do {
                        try await client.send(WireV2Frame(
                            requestId: 1,
                            payload: .hello(
                                authMode: .bearer, token: "ok", clientId: "c", actorHash: 1,
                                schemaDigest: Data(), clientHLC: hSeed, capabilities: [.intern], clientVersion: "4.0"
                            )
                        ))
                        _ = try await client.nextFrame() // HELLO_ACK

                        try await client.send(WireV2Frame(
                            requestId: 2,
                            payload: .subscribe(scopes: [
                                WireV2ScopeCursor(scopeKey: "room:first", clientSeq: 0),
                                WireV2ScopeCursor(scopeKey: "room:second", clientSeq: 0),
                            ])
                        ))

                        // Barrier PING guarantees all frames from SUBSCRIBE have been emitted before PONG!
                        try await client.send(WireV2Frame(requestId: 3, payload: .ping(clientTimeMs: 777)))

                        var frames: [WireV2Payload] = []
                        while true {
                            let f = try await client.nextFrame()
                            if case .pong(777, _, _) = f.payload { break }
                            frames.append(f.payload)
                        }

                        // SUB_ACK must be first, SCOPE_REVOKED("room:second") must be emitted,
                        // room:first must bootstrap, and ZERO bootstrap frames may leak for room:second!
                        guard case .subAck(let entries) = frames.first else {
                            XCTFail("Expected SUB_ACK first, got \(frames)")
                            await client.close(); return
                        }
                        XCTAssertEqual(entries.count, 2)
                        XCTAssertTrue(frames.contains {
                            if case .scopeRevoked("room:second", .accessRevoked, "revoked mid-batch") = $0 { return true }
                            return false
                        })
                        XCTAssertTrue(frames.contains {
                            if case .bootstrapEnd("room:first", 1) = $0 { return true }
                            return false
                        })
                        for f in frames {
                            switch f {
                            case .bootstrapBegin("room:second", _, _, _),
                                 .bootstrapChunk("room:second", _, _),
                                 .bootstrapEnd("room:second", _):
                                XCTFail("Leaked bootstrap frame for revoked scope room:second: \(f)")
                            default:
                                break
                            }
                        }

                        await client.close()
                    } catch {
                        await client.close()
                        throw error
                    }
                }
            )
            await backend.close()
        } catch {
            await backend.close()
            throw error
        }
    }
}
