import Foundation
import Testing
import Vapor
@testable import Lattice

@Model final class V2SyncItem {
    var title: String = ""
    init(title: String = "") { self.title = title }
}

// MARK: - Minimal Wire v2 Helper for Mock Server

private enum MockWireV2 {
    static func writeUVarint(_ value: UInt64, into buf: inout [UInt8]) {
        var v = value
        while v >= 0x80 {
            buf.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        buf.append(UInt8(v))
    }

    static func writeU32LE(_ value: UInt32, into buf: inout [UInt8]) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
    }

    static func writeU64LE(_ value: UInt64, into buf: inout [UInt8]) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
    }

    static func writeString(_ str: String, into buf: inout [UInt8]) {
        let utf8 = Array(str.utf8)
        writeUVarint(UInt64(utf8.count), into: &buf)
        buf.append(contentsOf: utf8)
    }

    static func readUVarint(_ data: [UInt8], offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < data.count && shift < 64 {
            let b = data[offset]
            offset += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { return result }
            shift += 7
        }
        return nil
    }

    static func readString(_ data: [UInt8], offset: inout Int) -> String? {
        guard let len = readUVarint(data, offset: &offset) else { return nil }
        let count = Int(len)
        guard offset + count <= data.count else { return nil }
        let s = String(decoding: data[offset..<(offset + count)], as: UTF8.self)
        offset += count
        return s
    }

    static func readU64LE(_ data: [UInt8], offset: inout Int) -> UInt64? {
        guard offset + 8 <= data.count else { return nil }
        var val: UInt64 = 0
        for i in 0..<8 {
            val |= UInt64(data[offset + i]) << (UInt64(i) * 8)
        }
        offset += 8
        return val
    }

    static func encodeHelloAck(reqId: UInt8) -> [UInt8] {
        var buf: [UInt8] = [0x4C, 0x20, 0x81, reqId]
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        writeU64LE(nowMs << 16, into: &buf)          // server_hlc
        writeU32LE(0x11223344, into: &buf)           // server_actor_hash
        writeUVarint(0x06, into: &buf)               // negotiated_flags: intern | ephemeral
        writeUVarint(4 * 1024 * 1024, into: &buf)    // max_frame_bytes
        writeUVarint(0, into: &buf)                  // tables count = 0
        return buf
    }

    static func encodeSubAck(reqId: UInt8, scopes: [(key: String, status: UInt8, watermark: UInt64)]) -> [UInt8] {
        var buf: [UInt8] = [0x4C, 0x20, 0x82, reqId]
        writeUVarint(UInt64(scopes.count), into: &buf)
        for s in scopes {
            writeString(s.key, into: &buf)
            buf.append(s.status)
            writeU64LE(s.watermark, into: &buf)
            writeString("", into: &buf)              // error_message
        }
        return buf
    }

    static func decodeSubscribeScopes(_ payload: [UInt8]) -> [String] {
        var offset = 0
        guard let count = readUVarint(payload, offset: &offset) else { return [] }
        var keys: [String] = []
        for _ in 0..<Int(count) {
            guard let key = readString(payload, offset: &offset),
                  readU64LE(payload, offset: &offset) != nil else { break }
            keys.append(key)
        }
        return keys
    }

    static func decodeUnsubscribeScopes(_ payload: [UInt8]) -> [String] {
        var offset = 0
        guard let count = readUVarint(payload, offset: &offset) else { return [] }
        var keys: [String] = []
        for _ in 0..<Int(count) {
            guard let key = readString(payload, offset: &offset) else { break }
            keys.append(key)
        }
        return keys
    }

    static func decodeAuthRefresh(_ payload: [UInt8]) -> (mode: UInt8, token: String)? {
        guard !payload.isEmpty else { return nil }
        let mode = payload[0]
        var offset = 1
        guard let token = readString(payload, offset: &offset) else { return nil }
        return (mode, token)
    }
}

private final class MockSyncV2ServerState: @unchecked Sendable {
    private let lock = NSLock()
    var negotiatedSubprotocol: String?
    var authorizationHeader: String?
    var receivedOpcodes: [UInt8] = []
    var subscribedScopes: [String] = []
    var unsubscribedScopes: [String] = []
    var refreshedTokens: [String] = []
    var ephemeralCount: Int = 0

    func recordHandshake(subprotocol: String?, auth: String?) {
        lock.lock(); defer { lock.unlock() }
        negotiatedSubprotocol = subprotocol
        authorizationHeader = auth
    }

    func recordOpcode(_ op: UInt8) {
        lock.lock(); defer { lock.unlock() }
        receivedOpcodes.append(op)
    }

    func recordSubscribe(_ keys: [String]) {
        lock.lock(); defer { lock.unlock() }
        subscribedScopes.append(contentsOf: keys)
    }

    func recordUnsubscribe(_ keys: [String]) {
        lock.lock(); defer { lock.unlock() }
        unsubscribedScopes.append(contentsOf: keys)
    }

    func recordAuthRefresh(_ token: String) {
        lock.lock(); defer { lock.unlock() }
        refreshedTokens.append(token)
    }

    func recordEphemeral() {
        lock.lock(); defer { lock.unlock() }
        ephemeralCount += 1
    }

    func snapshot() -> (subprotocol: String?, auth: String?, opcodes: [UInt8], subscribed: [String], unsubscribed: [String], refreshed: [String], ephemeralCount: Int) {
        lock.lock(); defer { lock.unlock() }
        return (negotiatedSubprotocol, authorizationHeader, receivedOpcodes, subscribedScopes, unsubscribedScopes, refreshedTokens, ephemeralCount)
    }
}

private final class ClientEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [SyncV2State] = []
    private var scopeEvents: [SyncV2ScopeEvent] = []
    private var ephemerals: [EphemeralDelta] = []

    func recordState(_ s: SyncV2State) {
        lock.lock(); defer { lock.unlock() }
        states.append(s)
    }

    func recordScopeEvent(_ e: SyncV2ScopeEvent) {
        lock.lock(); defer { lock.unlock() }
        scopeEvents.append(e)
    }

    func recordEphemeral(_ d: EphemeralDelta) {
        lock.lock(); defer { lock.unlock() }
        ephemerals.append(d)
    }

    func hasSubAck(scopeKey: String, status: SyncV2SubStatus) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return scopeEvents.contains { $0.scopeKey == scopeKey && $0.status == status }
    }

    func subAckEvent(scopeKey: String, status: SyncV2SubStatus) -> SyncV2ScopeEvent? {
        lock.lock(); defer { lock.unlock() }
        return scopeEvents.first { $0.scopeKey == scopeKey && $0.status == status }
    }

    func snapshotEphemerals() -> [EphemeralDelta] {
        lock.lock(); defer { lock.unlock() }
        return ephemerals
    }

    func snapshotStates() -> [SyncV2State] {
        lock.lock(); defer { lock.unlock() }
        return states
    }
}

// MARK: - SyncV2ClientTests

@Suite("Sync v2 Swift Client SDK Tests")
final class SyncV2ClientTests: BaseTest {

    @Test func scopeMetadataTouchPinListAndOfflineStatus() throws {
        let lattice = try testLattice(V2SyncItem.self)
        #expect(lattice.syncV2State == .disconnected)
        #expect(lattice.isSyncV2Connected == false)

        lattice.touchScope("room:one")
        lattice.touchScope("room:two")
        try lattice.setScopePinned("room:one", pinned: true)

        let one = try #require(try lattice.scopeStatus(for: "room:one"))
        #expect(one.scopeKey == "room:one")
        #expect(one.state == .subscribing)
        #expect(one.watermarkSeq == 0)
        #expect(one.isPinned == true)
        #expect(one.lastAccessedAt > 0)

        try lattice.unsubscribe(scope: "room:one")
        let oneAfterUnsub = try #require(try lattice.scopeStatus(for: "room:one"))
        #expect(oneAfterUnsub.state == .unsubscribed)

        let all = try lattice.listScopes()
        #expect(all.map(\.scopeKey).contains("room:one"))
        #expect(all.map(\.scopeKey).contains("room:two"))

        // ScopedLattice convenience forwards cleanly
        try lattice.scoped("room:two").setPinned(true)
        #expect(try lattice.scoped("room:two").status()?.isPinned == true)
    }

    @Test func liveWebSocketHandshakeSubscribeEphemeralAuthRefreshAndUnsubscribe() async throws {
        let env = Environment(name: "testing", arguments: ["vapor"])
        let app = try await Application.make(env)
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 0
        app.http.server.configuration.shutdownTimeout = .seconds(2)

        let serverState = MockSyncV2ServerState()

        app.webSocket(
            "sync", "v2",
            maxFrameSize: .init(integerLiteral: 4 * 1024 * 1024),
            shouldUpgrade: { req in
                let offered = req.headers.first(name: "Sec-WebSocket-Protocol")
                let auth = req.headers.first(name: "Authorization")
                serverState.recordHandshake(subprotocol: offered, auth: auth)
                var responseHeaders = HTTPHeaders()
                if let offered, offered.contains("lattice.sync.v2") {
                    responseHeaders.add(name: "Sec-WebSocket-Protocol", value: "lattice.sync.v2")
                }
                return req.eventLoop.makeSucceededFuture(responseHeaders)
            },
            onUpgrade: { _, ws in
                ws.onBinary { ws, byteBuffer in
                    var bb = byteBuffer
                    guard let raw = bb.readBytes(length: bb.readableBytes), raw.count >= 4, raw[0] == 0x4C else {
                        return
                    }
                    let opcode = raw[2]
                    let reqId = raw[3]
                    let payload = Array(raw[4...])
                    serverState.recordOpcode(opcode)

                    switch opcode {
                    case 0x01: // HELLO -> HELLO_ACK
                        ws.send(MockWireV2.encodeHelloAck(reqId: reqId))
                    case 0x03: // SUBSCRIBE -> SUB_ACK(.stream)
                        let keys = MockWireV2.decodeSubscribeScopes(payload)
                        serverState.recordSubscribe(keys)
                        let ack = MockWireV2.encodeSubAck(
                            reqId: reqId,
                            scopes: keys.map { ($0, 0x00, 7) }
                        )
                        ws.send(ack)
                    case 0x04: // UNSUBSCRIBE
                        serverState.recordUnsubscribe(MockWireV2.decodeUnsubscribeScopes(payload))
                    case 0x02: // AUTH_REFRESH
                        if let refreshed = MockWireV2.decodeAuthRefresh(payload) {
                            serverState.recordAuthRefresh(refreshed.token)
                        }
                    case 0x07: // EPHEMERAL_DELTA -> echo straight back to sender for loopback verification
                        serverState.recordEphemeral()
                        ws.send(raw)
                    default:
                        break
                    }
                }
            }
        )

        do {
            try await app.startup()
            let port = try #require(app.http.server.shared.localAddress?.port)
            let url = testTemporaryDirectory.appending(path: "v2_ws_e2e_\(UUID().uuidString).sqlite")
            defer { try? Lattice.delete(for: .init(fileURL: url)) }

            let lattice = try Lattice(V2SyncItem.self, configuration: .init(fileURL: url))
            defer {
                try? lattice.disableSyncV2()
                lattice.close()
            }

            let collector = ClientEventCollector()

            lattice.onSyncV2StateChange { state in
                collector.recordState(state)
            }
            lattice.onSyncV2ScopeState { event in
                collector.recordScopeEvent(event)
            }
            let ephemeralToken = lattice.observeEphemeral(scopeKey: "room:live") { delta in
                collector.recordEphemeral(delta)
            }
            defer { ephemeralToken.cancel() }

            let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/sync/v2"))
            try lattice.enableSyncV2(SyncV2Configuration(
                endpoint: endpoint,
                auth: .bearer("initial-v2-token"),
                clientId: "swift-sdk-test-client",
                initialScopes: ["room:live"]
            ))

            // Wait for HELLO_ACK -> .ready and auto-subscribed room:live SUB_ACK
            let readyDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < readyDeadline {
                if lattice.isSyncV2Connected && collector.hasSubAck(scopeKey: "room:live", status: .stream) {
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }

            #expect(lattice.isSyncV2Connected == true)
            #expect(lattice.syncV2State == .ready)

            let handshake = serverState.snapshot()
            #expect(handshake.subprotocol?.contains("lattice.sync.v2") == true)
            #expect(handshake.auth == "Bearer initial-v2-token")
            #expect(handshake.subscribed.contains("room:live"))

            // Verify SUB_ACK callback delivered server watermark 7 and persisted state transitioned to .active
            // (Core intentionally keeps local durable watermarkSeq at 0 until STREAM_TX/BOOTSTRAP_END commits).
            let subAck = try #require(collector.subAckEvent(scopeKey: "room:live", status: .stream))
            #expect(subAck.watermarkSeq == 7)
            let roomStatus = try #require(try lattice.scopeStatus(for: "room:live"))
            #expect(roomStatus.state == .active)
            #expect(roomStatus.watermarkSeq == 0)

            // Ephemeral sideband round-trip (zero SQLite rows written)
            let streamUUID = UUID()
            let payload = Data("token-chunk-1".utf8)
            try lattice.scoped("room:live").sendEphemeral(streamId: streamUUID, payload: payload)

            let ephDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < ephDeadline {
                if !collector.snapshotEphemerals().isEmpty { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let deltas = collector.snapshotEphemerals()
            #expect(deltas.count == 1)
            #expect(deltas.first?.scopeKey == "room:live")
            #expect(deltas.first?.streamId == streamUUID)
            #expect(deltas.first?.seq == 1)
            #expect(deltas.first?.payload == payload)

            // In-place AUTH_REFRESH without disconnecting
            try lattice.refreshSyncAuth(.bearer("rotated-v2-token"))

            // Explicit subscribe + unsubscribe burst (regression for WebsocketClient stateLock /
            // synchronizer_v2::mutex_ AB-BA deadlock under concurrent SUB_ACK + send)
            for i in 0..<8 {
                let key = i == 0 ? "room:second" : "room:burst-\(i)"
                try lattice.subscribe(scopes: [key])
                try lattice.unsubscribe(scopes: [key])
            }

            let ctrlDeadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < ctrlDeadline {
                let snap = serverState.snapshot()
                if snap.refreshed.contains("rotated-v2-token")
                    && snap.subscribed.contains("room:second")
                    && snap.unsubscribed.contains("room:second") {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }

            let finalSnap = serverState.snapshot()
            #expect(finalSnap.refreshed.contains("rotated-v2-token"))
            #expect(finalSnap.subscribed.contains("room:second"))
            #expect(finalSnap.unsubscribed.contains("room:second"))
            #expect(lattice.isSyncV2Connected == true)

            try lattice.disableSyncV2()
            #expect(lattice.isSyncV2Connected == false)

            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    @Test func serverInitiatedPolicyViolationCloseTransitionsToDisconnected() async throws {
        let env = Environment(name: "testing", arguments: ["vapor"])
        let app = try await Application.make(env)
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 0
        app.http.server.configuration.shutdownTimeout = .seconds(2)

        final class SocketBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ws: WebSocket?
            func set(_ socket: WebSocket) { lock.lock(); defer { lock.unlock() }; ws = socket }
            func closePolicyViolation() {
                lock.lock(); let socket = ws; lock.unlock()
                _ = socket?.close(code: .policyViolation)
            }
        }
        let socketBox = SocketBox()

        app.webSocket(
            "sync", "v2",
            maxFrameSize: .init(integerLiteral: 4 * 1024 * 1024),
            shouldUpgrade: { req in
                var responseHeaders = HTTPHeaders()
                if let offered = req.headers.first(name: "Sec-WebSocket-Protocol"),
                   offered.contains("lattice.sync.v2") {
                    responseHeaders.add(name: "Sec-WebSocket-Protocol", value: "lattice.sync.v2")
                }
                return req.eventLoop.makeSucceededFuture(responseHeaders)
            },
            onUpgrade: { _, ws in
                socketBox.set(ws)
                ws.onBinary { ws, byteBuffer in
                    var bb = byteBuffer
                    guard let raw = bb.readBytes(length: bb.readableBytes), raw.count >= 4, raw[0] == 0x4C else {
                        return
                    }
                    if raw[2] == 0x01 { // HELLO -> HELLO_ACK
                        ws.send(MockWireV2.encodeHelloAck(reqId: raw[3]))
                    }
                }
            }
        )

        do {
            try await app.startup()
            let port = try #require(app.http.server.shared.localAddress?.port)
            let url = testTemporaryDirectory.appending(path: "v2_ws_close_\(UUID().uuidString).sqlite")
            defer { try? Lattice.delete(for: .init(fileURL: url)) }

            let lattice = try Lattice(V2SyncItem.self, configuration: .init(fileURL: url))
            defer {
                try? lattice.disableSyncV2()
                lattice.close()
            }

            let collector = ClientEventCollector()
            lattice.onSyncV2StateChange { collector.recordState($0) }

            let endpoint = try #require(URL(string: "ws://127.0.0.1:\(port)/sync/v2"))
            try lattice.enableSyncV2(SyncV2Configuration(
                endpoint: endpoint,
                auth: .bearer("close-test-token"),
                clientId: "swift-close-client"
            ))

            let readyDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < readyDeadline {
                if lattice.isSyncV2Connected && lattice.syncV2State == .ready { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(lattice.isSyncV2Connected == true)
            #expect(lattice.syncV2State == .ready)

            // Server closes socket with 1008 Policy Violation (exercises Darwin ENOTCONN-before-didCloseWith)
            socketBox.closePolicyViolation()

            let closeDeadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < closeDeadline {
                if !lattice.isSyncV2Connected && lattice.syncV2State == .disconnected { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(lattice.isSyncV2Connected == false)
            #expect(lattice.syncV2State == .disconnected)
            #expect(collector.snapshotStates().contains(.disconnected))

            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }
}
