import Foundation
import Lattice
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOWebSocket
import Vapor

// MARK: - Router Configuration

public enum SyncV2SchemaDigestPolicy: Sendable, Equatable {
    /// Do not enforce `HELLO.schemaDigest` equality (useful when subsets or legacy dev clients connect).
    case ignore
    /// When the client supplies a non-empty `schemaDigest`, require it to match `backend.manifest.schemaDigest`.
    case matchIfNonEmpty
    /// Always require `HELLO.schemaDigest == backend.manifest.schemaDigest`.
    case requireExact
}

public struct SyncV2RouterConfiguration: Sendable {
    /// Maximum WebSocket wire frame size accepted by Vapor/WebSocketKit.
    /// Defaults to 16 MiB for `WorkspaceRelayBroker` compatibility.
    public var maxWireFrameBytes: Int
    /// Maximum uncompressed `lattice.sync.v2` frame payload+header size.
    /// Frozen wire cap is 4 MiB (`4_194_304`).
    public var maxUncompressedFrameBytes: Int
    /// Maximum queued inbound bytes buffered per connection before closing `.policyViolation`.
    public var maxQueuedIngressBytes: Int
    /// Maximum raw payload size allowed on a single `EPHEMERAL_DELTA` frame.
    public var maxEphemeralPayloadBytes: Int
    /// Default instruction count per `BOOTSTRAP_CHUNK`.
    public var bootstrapChunkSize: Int
    /// Optional zstd (or compatible) frame compressor advertised in `HELLO_ACK`.
    public var compressor: (any WireV2Compressor)?
    /// Minimum uncompressed payload size before applying `compressor`.
    public var compressionThreshold: Int
    /// Policy for validating `HELLO.schemaDigest` against `backend.manifest.schemaDigest`.
    public var schemaDigestPolicy: SyncV2SchemaDigestPolicy
    /// When `true`, reject HTTP WebSocket upgrades that omit `Sec-WebSocket-Protocol: lattice.sync.v2`.
    /// Even when `false`, any client that sends `Sec-WebSocket-Protocol` MUST include `lattice.sync.v2`.
    public var requireSubprotocol: Bool
    /// Retry delay hint returned on `NACK(.transient)`.
    public var transientNackRetryAfterMs: UInt32
    /// WebSocket ping keepalive interval on authenticated sockets.
    public var websocketPingInterval: TimeAmount?
    public var logger: Logging.Logger

    public init(
        maxWireFrameBytes: Int = 16 * 1024 * 1024,
        maxUncompressedFrameBytes: Int = WireV2Codec.maxUncompressedFrameBytes,
        maxQueuedIngressBytes: Int = 16 * 1024 * 1024,
        maxEphemeralPayloadBytes: Int = 256 * 1024,
        bootstrapChunkSize: Int = 256,
        compressor: (any WireV2Compressor)? = nil,
        compressionThreshold: Int = WireV2Codec.defaultCompressionThreshold,
        schemaDigestPolicy: SyncV2SchemaDigestPolicy = .ignore,
        requireSubprotocol: Bool = false,
        transientNackRetryAfterMs: UInt32 = 250,
        websocketPingInterval: TimeAmount? = .seconds(30),
        logger: Logging.Logger = Logging.Logger(label: "lattice.sync.v2.router")
    ) {
        self.maxWireFrameBytes = max(WireV2Codec.headerSize, maxWireFrameBytes)
        self.maxUncompressedFrameBytes = min(
            max(WireV2Codec.headerSize, maxUncompressedFrameBytes),
            WireV2Codec.maxUncompressedFrameBytes
        )
        self.maxQueuedIngressBytes = max(self.maxUncompressedFrameBytes, maxQueuedIngressBytes)
        self.maxEphemeralPayloadBytes = max(1, maxEphemeralPayloadBytes)
        self.bootstrapChunkSize = max(1, bootstrapChunkSize)
        self.compressor = compressor
        self.compressionThreshold = max(0, compressionThreshold)
        self.schemaDigestPolicy = schemaDigestPolicy
        self.requireSubprotocol = requireSubprotocol
        self.transientNackRetryAfterMs = transientNackRetryAfterMs
        self.websocketPingInterval = websocketPingInterval
        self.logger = logger
    }
}

// MARK: - Operational Relay Handle

/// Operational handle returned by `configureSyncV2Relay`, supporting live per-scope
/// `SCOPE_REVOKED` kicks (without dropping unaffected scopes on a multiplexed socket),
/// full user disconnects, periodic re-authorization sweeps, and connection observability.
public struct SyncV2RelayHandle: Sendable {
    private let registry: SyncV2ConnectionRegistry
    private let backend: any SyncV2Backend

    internal init(registry: SyncV2ConnectionRegistry, backend: any SyncV2Backend) {
        self.registry = registry
        self.backend = backend
    }

    /// Immediately revokes `scopeKey` on live connections for `tenantId` (optionally narrowed to `userId`),
    /// cancelling their scope observers and sending `SCOPE_REVOKED` without closing the WebSocket.
    public func revokeScope(
        tenantId: UUID,
        userId: UUID? = nil,
        scopeKey: String,
        reason: WireV2ScopeRevokedReason = .accessRevoked,
        message: String = ""
    ) async {
        await registry.revokeScope(
            tenantId: tenantId,
            userId: userId,
            scopeKey: scopeKey,
            reason: reason,
            message: message
        )
    }

    /// Disconnects all active WebSockets for one user inside a tenant (e.g. session sign-out / token revoke).
    public func disconnectUser(
        tenantId: UUID,
        userId: UUID,
        code: WebSocketErrorCode = .goingAway
    ) async {
        await registry.disconnectUser(tenantId: tenantId, userId: userId, code: code)
    }

    /// Disconnects all active connections (optionally scoped to one tenant).
    public func disconnectAll(
        tenantId: UUID? = nil,
        code: WebSocketErrorCode = .goingAway
    ) async {
        await registry.disconnectAll(tenantId: tenantId, code: code)
    }

    /// Re-runs `ScopeAuthorizer` across all active connections' subscribed scopes, sending
    /// `SCOPE_REVOKED` for any scope whose access was revoked since initial `SUBSCRIBE`.
    public func reauthorizeAll() async {
        await registry.reauthorizeAll()
    }

    /// Number of currently registered authenticated connections (optionally filtered by tenant).
    public func activeConnectionCount(tenantId: UUID? = nil) async -> Int {
        await registry.activeConnectionCount(tenantId: tenantId)
    }

    /// Map of `scopeKey -> live subscriber count` for a tenant.
    public func activeScopeSubscriberCounts(tenantId: UUID) async -> [String: Int] {
        await registry.activeScopeSubscriberCounts(tenantId: tenantId)
    }

    /// Publishes an unlogged ephemeral delta directly into the backing `SyncV2Backend`.
    public func publishEphemeralDelta(
        tenantId: UUID,
        scopeKey: String,
        streamId: UUID,
        seq: UInt64,
        payload: Data
    ) async throws {
        try await backend.relayEphemeralDelta(
            tenantId: tenantId,
            scopeKey: scopeKey,
            streamId: streamId,
            seq: seq,
            payload: payload
        )
    }
}

// MARK: - RoutesBuilder & Lattice Mounting APIs

public extension RoutesBuilder {
    /// Mounts the multiplexed Lattice Sync v2 binary WebSocket endpoint (`lattice.sync.v2`).
    @discardableResult
    func configureSyncV2Relay(
        path: [PathComponent] = ["sync", "v2"],
        backend: any SyncV2Backend,
        authenticator: any SyncV2Authenticator,
        authorizer: any ScopeAuthorizer = ClosureScopeAuthorizer.allowAllReadWrite,
        writePolicy: WritePolicyV2? = nil,
        configuration: SyncV2RouterConfiguration = SyncV2RouterConfiguration(),
        upgradeExtractor: (@Sendable (Request) async throws -> (any Sendable)?)? = nil
    ) -> SyncV2RelayHandle {
        SyncV2Router.mount(
            on: self,
            path: path,
            backend: backend,
            authenticator: authenticator,
            authorizer: authorizer,
            writePolicy: writePolicy,
            configuration: configuration,
            upgradeExtractor: upgradeExtractor
        )
    }
}

public extension Lattice {
    /// Mounts the multiplexed Lattice Sync v2 binary WebSocket endpoint (`lattice.sync.v2`)
    /// alongside (and without disturbing) legacy Sync v1 `configureSyncRelay` mounts.
    @discardableResult
    static func configureSyncV2Relay(
        on routes: any RoutesBuilder,
        path: [PathComponent] = ["sync", "v2"],
        backend: any SyncV2Backend,
        authenticator: any SyncV2Authenticator,
        authorizer: any ScopeAuthorizer = ClosureScopeAuthorizer.allowAllReadWrite,
        writePolicy: WritePolicyV2? = nil,
        configuration: SyncV2RouterConfiguration = SyncV2RouterConfiguration(),
        upgradeExtractor: (@Sendable (Request) async throws -> (any Sendable)?)? = nil
    ) -> SyncV2RelayHandle {
        routes.configureSyncV2Relay(
            path: path,
            backend: backend,
            authenticator: authenticator,
            authorizer: authorizer,
            writePolicy: writePolicy,
            configuration: configuration,
            upgradeExtractor: upgradeExtractor
        )
    }
}

// MARK: - Router Core & Subprotocol Negotiation

internal let _syncV2BeforeSubscribeDeliveryForTesting = NIOLockedValueBox<(@Sendable (String) async -> Void)?>(nil)

internal enum SyncV2Router {
    /// Evaluates incoming `Sec-WebSocket-Protocol` headers per RFC 6455 §4.2.2.
    /// - If the client offered subprotocols, selects `lattice.sync.v2` or refuses (`nil`).
    /// - If the client omitted the header, refuses when `requireSubprotocol` is true, else
    ///   returns empty headers (never echoing an unsolicited `Sec-WebSocket-Protocol`).
    internal static func negotiateUpgradeHeaders(
        for headers: HTTPHeaders,
        requireSubprotocol: Bool
    ) -> HTTPHeaders? {
        let offeredValues = headers["Sec-WebSocket-Protocol"]
        let tokens = offeredValues
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if !tokens.isEmpty {
            guard tokens.contains(WireV2Codec.subprotocol) else {
                return nil
            }
            return HTTPHeaders([("Sec-WebSocket-Protocol", WireV2Codec.subprotocol)])
        }
        return requireSubprotocol ? nil : HTTPHeaders()
    }

    internal static func mount(
        on routes: any RoutesBuilder,
        path: [PathComponent],
        backend: any SyncV2Backend,
        authenticator: any SyncV2Authenticator,
        authorizer: any ScopeAuthorizer,
        writePolicy: WritePolicyV2?,
        configuration: SyncV2RouterConfiguration,
        upgradeExtractor: (@Sendable (Request) async throws -> (any Sendable)?)?
    ) -> SyncV2RelayHandle {
        let registry = SyncV2ConnectionRegistry()
        let baseCodec = WireV2Codec(
            compressor: configuration.compressor,
            compressionThreshold: configuration.compressionThreshold,
            maxFrameBytes: configuration.maxUncompressedFrameBytes
        )

        let onUpgrade: @Sendable (Request, WebSocket) -> Void = { req, ws in
            let initialUpgrade = SyncV2UpgradeContext(
                path: req.url.path,
                headers: req.headers,
                cookies: req.cookies,
                queryString: req.url.query,
                peerAddress: req.remoteAddress?.description,
                transportIdentity: nil
            )

            // Attach binary/text/close handlers SYNCHRONOUSLY before any await so zero opening
            // frames (`HELLO` / pipelined `SUBSCRIBE`) can ever be dropped by WebSocketKit.
            let ingressBox = NIOLockedValueBox<(queuedBytes: Int, closed: Bool)>((0, false))
            let (inboundStream, inboundCont) = AsyncStream<ByteBuffer>.makeStream(bufferingPolicy: .unbounded)

            let connection = SyncV2Connection(
                ws: ws,
                backend: backend,
                authenticator: authenticator,
                authorizer: authorizer,
                writePolicy: writePolicy,
                baseCodec: baseCodec,
                configuration: configuration,
                registry: registry
            )

            ws.onBinary { ws, bb in
                let size = bb.readableBytes
                let decision = ingressBox.withLockedValue { state -> Int in
                    guard !state.closed else { return -1 }
                    if size > configuration.maxWireFrameBytes {
                        state.closed = true
                        return -2
                    }
                    if state.queuedBytes + size > configuration.maxQueuedIngressBytes {
                        state.closed = true
                        return -3
                    }
                    state.queuedBytes += size
                    return 0
                }
                switch decision {
                case 0:
                    inboundCont.yield(bb)
                case -2:
                    inboundCont.finish()
                    _ = ws.close(code: .messageTooLarge)
                case -3:
                    inboundCont.finish()
                    _ = ws.close(code: .policyViolation)
                default:
                    break
                }
            }

            ws.onText { ws, _ in
                ingressBox.withLockedValue { $0.closed = true }
                inboundCont.finish()
                _ = ws.close(code: .unacceptableData)
            }

            ws.onClose.whenComplete { _ in
                ingressBox.withLockedValue { $0.closed = true }
                inboundCont.finish()
                Task {
                    await connection.handleClosed()
                }
            }

            // If an async `upgradeExtractor` was supplied, run it before starting the FIFO consumer
            // (passing `req` only inside this short-lived upgrade extraction step).
            if let upgradeExtractor {
                Task {
                    let upgradeCtx: SyncV2UpgradeContext
                    do {
                        let identity = try await upgradeExtractor(req)
                        upgradeCtx = SyncV2UpgradeContext(
                            path: initialUpgrade.path,
                            headers: initialUpgrade.headers,
                            cookies: initialUpgrade.cookies,
                            queryString: initialUpgrade.queryString,
                            peerAddress: initialUpgrade.peerAddress,
                            transportIdentity: identity
                        )
                    } catch {
                        configuration.logger.warning("Sync v2 upgradeExtractor failed", metadata: ["error": "\(error)"])
                        ingressBox.withLockedValue { $0.closed = true }
                        inboundCont.finish()
                        await connection.closeAndTearDown(code: .policyViolation)
                        return
                    }
                    await connection.runIngressLoop(
                        upgradeContext: upgradeCtx,
                        inbound: inboundStream,
                        onDequeueBytes: { n in
                            ingressBox.withLockedValue { $0.queuedBytes = max(0, $0.queuedBytes - n) }
                        }
                    )
                }
            } else {
                Task {
                    await connection.runIngressLoop(
                        upgradeContext: initialUpgrade,
                        inbound: inboundStream,
                        onDequeueBytes: { n in
                            ingressBox.withLockedValue { $0.queuedBytes = max(0, $0.queuedBytes - n) }
                        }
                    )
                }
            }
        }

        routes.webSocket(
            path,
            maxFrameSize: WebSocketMaxFrameSize(integerLiteral: configuration.maxWireFrameBytes),
            shouldUpgrade: { req in
                let negotiated = Self.negotiateUpgradeHeaders(
                    for: req.headers,
                    requireSubprotocol: configuration.requireSubprotocol
                )
                return req.eventLoop.makeSucceededFuture(negotiated)
            },
            onUpgrade: onUpgrade
        )

        return SyncV2RelayHandle(registry: registry, backend: backend)
    }
}

// MARK: - Live Connection Registry

internal actor SyncV2ConnectionRegistry {
    private struct Entry {
        let id: UUID
        var tenantId: UUID
        var userId: UUID
        let connection: SyncV2Connection
    }

    private var entries: [UUID: Entry] = [:]

    func register(id: UUID, tenantId: UUID, userId: UUID, connection: SyncV2Connection) {
        entries[id] = Entry(id: id, tenantId: tenantId, userId: userId, connection: connection)
    }

    func updatePrincipal(id: UUID, tenantId: UUID, userId: UUID) {
        guard var entry = entries[id] else { return }
        entry.tenantId = tenantId
        entry.userId = userId
        entries[id] = entry
    }

    func remove(id: UUID) {
        entries.removeValue(forKey: id)
    }

    func revokeScope(
        tenantId: UUID,
        userId: UUID?,
        scopeKey: String,
        reason: WireV2ScopeRevokedReason,
        message: String
    ) async {
        let targets = entries.values.filter { entry in
            entry.tenantId == tenantId && (userId == nil || entry.userId == userId)
        }
        for target in targets {
            await target.connection.revokeScopeIfSubscribed(scopeKey: scopeKey, reason: reason, message: message)
        }
    }

    func disconnectUser(tenantId: UUID, userId: UUID, code: WebSocketErrorCode) async {
        let targets = entries.values.filter { $0.tenantId == tenantId && $0.userId == userId }
        for target in targets {
            await target.connection.closeAndTearDown(code: code)
        }
    }

    func disconnectAll(tenantId: UUID?, code: WebSocketErrorCode) async {
        let targets = entries.values.filter { tenantId == nil || $0.tenantId == tenantId }
        for target in targets {
            await target.connection.closeAndTearDown(code: code)
        }
    }

    func reauthorizeAll() async {
        let snapshot = Array(entries.values)
        for entry in snapshot {
            await entry.connection.reauthorizeActiveScopes()
        }
    }

    func activeConnectionCount(tenantId: UUID?) -> Int {
        if let tenantId {
            return entries.values.filter { $0.tenantId == tenantId }.count
        }
        return entries.count
    }

    func activeScopeSubscriberCounts(tenantId: UUID) async -> [String: Int] {
        let targets = entries.values.filter { $0.tenantId == tenantId }
        var counts: [String: Int] = [:]
        for target in targets {
            let scopes = await target.connection.activeScopeKeys()
            for scope in scopes {
                counts[scope, default: 0] += 1
            }
        }
        return counts
    }
}

// MARK: - Per-Connection State Machine Actor

internal actor SyncV2Connection {
    private struct ActiveScope {
        let generation: UInt64
        var permissions: ScopePermissions
        var observerTask: Task<Void, Never>?
    }

    let id = UUID()
    private let ws: WebSocket
    private let backend: any SyncV2Backend
    private let authenticator: any SyncV2Authenticator
    private let authorizer: any ScopeAuthorizer
    private let writePolicy: WritePolicyV2?
    private let baseCodec: WireV2Codec
    private let configuration: SyncV2RouterConfiguration
    private let registry: SyncV2ConnectionRegistry

    private var upgradeContext = SyncV2UpgradeContext(path: "")
    private var principal: SyncV2Principal?
    private var negotiatedCapabilities: WireV2Capabilities = []
    private var outboundCodec: WireV2Codec
    private var activeScopes: [String: ActiveScope] = [:]
    private var nextGeneration: UInt64 = 1
    private var isClosedOrRevoked = false

    init(
        ws: WebSocket,
        backend: any SyncV2Backend,
        authenticator: any SyncV2Authenticator,
        authorizer: any ScopeAuthorizer,
        writePolicy: WritePolicyV2?,
        baseCodec: WireV2Codec,
        configuration: SyncV2RouterConfiguration,
        registry: SyncV2ConnectionRegistry
    ) {
        self.ws = ws
        self.backend = backend
        self.authenticator = authenticator
        self.authorizer = authorizer
        self.writePolicy = writePolicy
        self.baseCodec = baseCodec
        self.outboundCodec = WireV2Codec(compressor: nil, maxFrameBytes: baseCodec.maxFrameBytes)
        self.configuration = configuration
        self.registry = registry
    }

    func runIngressLoop(
        upgradeContext: SyncV2UpgradeContext,
        inbound: AsyncStream<ByteBuffer>,
        onDequeueBytes: @Sendable (Int) -> Void
    ) async {
        self.upgradeContext = upgradeContext

        for await buffer in inbound {
            let byteCount = buffer.readableBytes
            onDequeueBytes(byteCount)
            if isClosedOrRevoked || ws.isClosed {
                break
            }
            let data = Data(buffer: buffer)
            let frame: WireV2Frame
            do {
                frame = try baseCodec.decodeFrame(data)
            } catch let wireErr as WireV2Error {
                configuration.logger.warning("Invalid Sync v2 binary frame", metadata: ["error": "\(wireErr)"])
                if case .frameTooLarge = wireErr {
                    await closeAndTearDown(code: .messageTooLarge)
                } else {
                    await closeAndTearDown(code: .protocolError)
                }
                break
            } catch {
                configuration.logger.warning("Sync v2 decode error", metadata: ["error": "\(error)"])
                await closeAndTearDown(code: .protocolError)
                break
            }

            await handleFrame(frame)
            if isClosedOrRevoked || ws.isClosed {
                break
            }
        }
    }

    func handleClosed() async {
        isClosedOrRevoked = true
        cancelAllObservers()
        await registry.remove(id: id)
    }

    func closeAndTearDown(code: WebSocketErrorCode) async {
        guard !isClosedOrRevoked else { return }
        isClosedOrRevoked = true
        cancelAllObservers()
        await registry.remove(id: id)
        if !ws.isClosed {
            ws.pingInterval = .seconds(5)
            try? await ws.close(code: code)
        }
    }

    func activeScopeKeys() -> [String] {
        Array(activeScopes.keys)
    }

    func revokeScopeIfSubscribed(
        scopeKey: String,
        reason: WireV2ScopeRevokedReason,
        message: String
    ) async {
        guard !isClosedOrRevoked, let removed = activeScopes.removeValue(forKey: scopeKey) else {
            return
        }
        removed.observerTask?.cancel()
        await sendFrame(
            WireV2Frame(
                flags: defaultOutboundFlags,
                requestId: 0,
                payload: .scopeRevoked(scopeKey: scopeKey, reason: reason, message: message)
            )
        )
    }

    func reauthorizeActiveScopes() async {
        guard !isClosedOrRevoked, let currentPrincipal = principal else { return }
        let keys = Array(activeScopes.keys)
        for scopeKey in keys {
            guard activeScopes[scopeKey] != nil else { continue }
            if currentPrincipal.isExpired() {
                await revokeScopeIfSubscribed(
                    scopeKey: scopeKey,
                    reason: .accessRevoked,
                    message: "authentication expired"
                )
                continue
            }
            let decision = await authorizer.authorize(principal: currentPrincipal, scopeKey: scopeKey)
            switch decision {
            case .allow(let perms) where perms.contains(.read):
                activeScopes[scopeKey]?.permissions = perms
            case .allow:
                await revokeScopeIfSubscribed(
                    scopeKey: scopeKey,
                    reason: .accessRevoked,
                    message: "read permission revoked for scope '\(scopeKey)'"
                )
            case .deny(_, let message):
                await revokeScopeIfSubscribed(
                    scopeKey: scopeKey,
                    reason: .accessRevoked,
                    message: message.isEmpty ? "scope access revoked" : message
                )
            }
        }
    }

    // MARK: - Frame Dispatch

    private var defaultOutboundFlags: WireV2FrameFlags {
        negotiatedCapabilities.contains(.intern) ? [.schemaInterned] : []
    }

    private func handleFrame(_ frame: WireV2Frame) async {
        switch frame.payload {
        case .hello(let authMode, let token, let clientId, let actorHash, let schemaDigest, let clientHLC, let capabilities, let clientVersion):
            await handleHello(
                requestId: frame.requestId,
                hello: SyncV2HelloContext(
                    authMode: authMode,
                    token: token,
                    clientId: clientId,
                    actorHash: actorHash,
                    schemaDigest: schemaDigest,
                    clientHLC: clientHLC,
                    capabilities: capabilities,
                    clientVersion: clientVersion
                )
            )

        case .authRefresh(let authMode, let token):
            await handleAuthRefresh(authMode: authMode, token: token)

        case .subscribe(let scopes):
            await handleSubscribe(requestId: frame.requestId, scopes: scopes)

        case .unsubscribe(let scopeKeys):
            handleUnsubscribe(scopeKeys: scopeKeys)

        case .uploadTx(let txId, let scopeKey, let txHLC, let originActor, let instructions):
            await handleUploadTx(
                requestId: frame.requestId,
                txId: txId,
                scopeKey: scopeKey,
                txHLC: txHLC,
                originActor: originActor,
                instructions: instructions
            )

        case .ping(let clientTimeMs):
            guard principal != nil else {
                await closeAndTearDown(code: .policyViolation)
                return
            }
            await sendFrame(
                WireV2Frame(
                    flags: defaultOutboundFlags,
                    requestId: frame.requestId,
                    payload: .pong(
                        clientTimeMs: clientTimeMs,
                        serverTimeMs: HLCClock.systemUnixMs(),
                        serverHLC: backend.currentServerHLC()
                    )
                )
            )

        case .ephemeralDelta(let scopeKey, let streamId, let seq, let payload):
            await handleEphemeralDelta(scopeKey: scopeKey, streamId: streamId, seq: seq, payload: payload)

        default:
            // Server-to-client opcodes sent by a client are protocol violations.
            await closeAndTearDown(code: .protocolError)
        }
    }

    private func handleHello(requestId: UInt8, hello: SyncV2HelloContext) async {
        guard principal == nil else {
            await closeAndTearDown(code: .policyViolation)
            return
        }

        // Validate schema digest policy if enabled.
        let expectedDigest = backend.manifest.schemaDigest
        switch configuration.schemaDigestPolicy {
        case .ignore:
            break
        case .matchIfNonEmpty:
            if !hello.schemaDigest.isEmpty && hello.schemaDigest != expectedDigest {
                configuration.logger.warning("Sync v2 HELLO schema digest mismatch")
                await closeAndTearDown(code: .policyViolation)
                return
            }
        case .requireExact:
            if hello.schemaDigest != expectedDigest {
                configuration.logger.warning("Sync v2 HELLO required schema digest mismatch")
                await closeAndTearDown(code: .policyViolation)
                return
            }
        }

        let authedPrincipal: SyncV2Principal
        do {
            authedPrincipal = try await authenticator.authenticate(hello: hello, upgrade: upgradeContext)
        } catch {
            configuration.logger.warning("Sync v2 HELLO authentication failed", metadata: ["error": "\(error)"])
            await closeAndTearDown(code: .policyViolation)
            return
        }

        guard !authedPrincipal.isExpired() else {
            await closeAndTearDown(code: .policyViolation)
            return
        }

        var serverCaps: WireV2Capabilities = [.intern, .ephemeral]
        if baseCodec.compressor != nil {
            serverCaps.insert(.zstd)
        }
        let negotiated = hello.capabilities.intersection(serverCaps)

        self.principal = authedPrincipal
        self.negotiatedCapabilities = negotiated
        self.outboundCodec = WireV2Codec(
            compressor: negotiated.contains(.zstd) ? baseCodec.compressor : nil,
            compressionThreshold: baseCodec.compressionThreshold,
            maxFrameBytes: baseCodec.maxFrameBytes
        )

        if let pingInterval = configuration.websocketPingInterval {
            ws.pingInterval = pingInterval
        }

        await registry.register(
            id: id,
            tenantId: authedPrincipal.tenantId,
            userId: authedPrincipal.userId,
            connection: self
        )

        let serverHLC = backend.observeClientClock(hello.clientHLC)
        await sendFrame(
            WireV2Frame(
                flags: defaultOutboundFlags,
                requestId: requestId,
                payload: .helloAck(
                    serverHLC: serverHLC,
                    serverActorHash: backend.serverActorHash,
                    negotiatedFlags: negotiated,
                    maxFrameBytes: UInt64(baseCodec.maxFrameBytes),
                    internTable: backend.manifest.buildInternTable()
                )
            )
        )
    }

    private func handleAuthRefresh(authMode: WireV2AuthMode, token: String) async {
        guard let currentPrincipal = principal else {
            await closeAndTearDown(code: .policyViolation)
            return
        }

        let refreshed: SyncV2Principal
        do {
            refreshed = try await authenticator.refresh(
                currentPrincipal: currentPrincipal,
                authMode: authMode,
                token: token,
                upgrade: upgradeContext
            )
        } catch {
            configuration.logger.warning("Sync v2 AUTH_REFRESH rejected", metadata: ["error": "\(error)"])
            await closeAndTearDown(code: .policyViolation)
            return
        }

        // Cross-tenant switching on an existing socket is strictly forbidden.
        guard refreshed.tenantId == currentPrincipal.tenantId, !refreshed.isExpired() else {
            await closeAndTearDown(code: .policyViolation)
            return
        }

        self.principal = refreshed
        await registry.updatePrincipal(id: id, tenantId: refreshed.tenantId, userId: refreshed.userId)
        // Re-evaluate all active scopes immediately (sending SCOPE_REVOKED for any newly denied scope).
        await reauthorizeActiveScopes()
    }

    private func handleSubscribe(requestId: UInt8, scopes: [WireV2ScopeCursor]) async {
        guard let currentPrincipal = principal else {
            let denied = scopes.map {
                WireV2SubAckEntry(scopeKey: $0.scopeKey, status: .deniedAuth, watermarkSeq: 0, errorMessage: "HELLO required")
            }
            await sendFrame(WireV2Frame(flags: defaultOutboundFlags, requestId: requestId, payload: .subAck(entries: denied)))
            return
        }

        if currentPrincipal.isExpired() {
            let denied = scopes.map {
                WireV2SubAckEntry(scopeKey: $0.scopeKey, status: .deniedAuth, watermarkSeq: 0, errorMessage: "authentication expired")
            }
            await sendFrame(WireV2Frame(flags: defaultOutboundFlags, requestId: requestId, payload: .subAck(entries: denied)))
            return
        }

        enum PreparedScope {
            case denied(WireV2SubAckEntry)
            case authorized(cursor: WireV2ScopeCursor, permissions: ScopePermissions, decision: CatchUpDecision)
        }

        var prepared: [PreparedScope] = []
        prepared.reserveCapacity(scopes.count)

        for cursor in scopes {
            let authResult = await authorizer.authorize(principal: currentPrincipal, scopeKey: cursor.scopeKey)
            switch authResult {
            case .deny(let status, let msg):
                prepared.append(.denied(
                    WireV2SubAckEntry(scopeKey: cursor.scopeKey, status: status, watermarkSeq: 0, errorMessage: msg)
                ))
            case .allow(let perms):
                guard perms.contains(.read) else {
                    prepared.append(.denied(
                        WireV2SubAckEntry(
                            scopeKey: cursor.scopeKey,
                            status: .deniedPolicy,
                            watermarkSeq: 0,
                            errorMessage: "read permission denied"
                        )
                    ))
                    continue
                }
                let clientSeq = Int64(clamping: cursor.clientSeq)
                do {
                    let decision = try await backend.subscribeOrCatchUp(
                        SyncV2SubscribeRequest(
                            tenantId: currentPrincipal.tenantId,
                            scopeKey: cursor.scopeKey,
                            clientSeq: clientSeq
                        ),
                        chunkSize: configuration.bootstrapChunkSize
                    )
                    prepared.append(.authorized(cursor: cursor, permissions: perms, decision: decision))
                } catch {
                    configuration.logger.error(
                        "Sync v2 subscribeOrCatchUp failed",
                        metadata: ["scope": "\(cursor.scopeKey)", "error": "\(error)"]
                    )
                    prepared.append(.denied(
                        WireV2SubAckEntry(
                            scopeKey: cursor.scopeKey,
                            status: .deniedPolicy,
                            watermarkSeq: 0,
                            errorMessage: "backend subscribe error: \(error.localizedDescription)"
                        )
                    ))
                }
            }
        }

        guard !isClosedOrRevoked, !ws.isClosed else { return }

        enum PendingDelivery {
            case current(scopeKey: String, generation: UInt64, watermarkSeq: Int64)
            case incremental(scopeKey: String, generation: UInt64, watermarkSeq: Int64, entries: [ScopeChangelogEntry])
            case bootstrap(scopeKey: String, generation: UInt64, snapshot: SyncV2BootstrapSnapshot)
        }

        // Register ALL authorized scopes synchronously (no await points) right before sending SUB_ACK,
        // so SUB_ACK always precedes any SCOPE_REVOKED and any mid-batch revocation cancels later scopes.
        var subAckEntries: [WireV2SubAckEntry] = []
        subAckEntries.reserveCapacity(prepared.count)
        var pendingDeliveries: [PendingDelivery] = []

        for item in prepared {
            switch item {
            case .denied(let entry):
                subAckEntries.append(entry)
            case .authorized(let cursor, let perms, let decision):
                let gen = registerScopeGeneration(scopeKey: cursor.scopeKey, permissions: perms)
                switch decision {
                case .streamCurrent(let wm):
                    subAckEntries.append(
                        WireV2SubAckEntry(
                            scopeKey: cursor.scopeKey,
                            status: .stream,
                            watermarkSeq: UInt64(max(0, wm)),
                            errorMessage: ""
                        )
                    )
                    pendingDeliveries.append(.current(scopeKey: cursor.scopeKey, generation: gen, watermarkSeq: wm))

                case .incrementalCatchUp(let wm, let entries):
                    subAckEntries.append(
                        WireV2SubAckEntry(
                            scopeKey: cursor.scopeKey,
                            status: .stream,
                            watermarkSeq: cursor.clientSeq,
                            errorMessage: ""
                        )
                    )
                    pendingDeliveries.append(
                        .incremental(scopeKey: cursor.scopeKey, generation: gen, watermarkSeq: wm, entries: entries)
                    )

                case .snapshotBootstrap(let snapshot):
                    subAckEntries.append(
                        WireV2SubAckEntry(
                            scopeKey: cursor.scopeKey,
                            status: .bootstrap,
                            watermarkSeq: UInt64(max(0, snapshot.watermarkSeq)),
                            errorMessage: ""
                        )
                    )
                    pendingDeliveries.append(.bootstrap(scopeKey: cursor.scopeKey, generation: gen, snapshot: snapshot))
                }
            }
        }

        // 1. Emit the batched SUB_ACK first.
        await sendFrame(WireV2Frame(flags: defaultOutboundFlags, requestId: requestId, payload: .subAck(entries: subAckEntries)))

        // 2. Stream catch-up/bootstrap payloads and attach live observers per scope,
        //    re-checking `isCurrentGeneration` before every delivery so mid-batch revocations stop leaks.
        for delivery in pendingDeliveries {
            guard !isClosedOrRevoked, !ws.isClosed else { break }
            let deliveryScope: String
            switch delivery {
            case .current(let s, _, _), .incremental(let s, _, _, _), .bootstrap(let s, _, _):
                deliveryScope = s
            }
            if let hook = _syncV2BeforeSubscribeDeliveryForTesting.withLockedValue({ $0 }) {
                await hook(deliveryScope)
            }
            guard !isClosedOrRevoked, !ws.isClosed else { break }
            switch delivery {
            case .current(let scopeKey, let gen, let watermarkSeq):
                guard isCurrentGeneration(scopeKey: scopeKey, generation: gen) else { continue }
                await attachLiveObserver(tenantId: currentPrincipal.tenantId, scopeKey: scopeKey, afterSeq: watermarkSeq, generation: gen)

            case .incremental(let scopeKey, let gen, let watermarkSeq, let entries):
                guard isCurrentGeneration(scopeKey: scopeKey, generation: gen) else { continue }
                for entry in entries {
                    guard isCurrentGeneration(scopeKey: scopeKey, generation: gen), !isClosedOrRevoked else { break }
                    await sendChangelogEntry(entry)
                }
                if isCurrentGeneration(scopeKey: scopeKey, generation: gen), !isClosedOrRevoked {
                    await attachLiveObserver(tenantId: currentPrincipal.tenantId, scopeKey: scopeKey, afterSeq: watermarkSeq, generation: gen)
                }

            case .bootstrap(let scopeKey, let gen, let snapshot):
                guard isCurrentGeneration(scopeKey: scopeKey, generation: gen) else { continue }
                for frame in snapshot.toFrames(requestId: 0) {
                    guard isCurrentGeneration(scopeKey: scopeKey, generation: gen), !isClosedOrRevoked else { break }
                    await sendFrame(WireV2Frame(flags: defaultOutboundFlags, requestId: frame.requestId, payload: frame.payload))
                }
                if isCurrentGeneration(scopeKey: scopeKey, generation: gen), !isClosedOrRevoked {
                    await attachLiveObserver(
                        tenantId: currentPrincipal.tenantId,
                        scopeKey: scopeKey,
                        afterSeq: snapshot.watermarkSeq,
                        generation: gen
                    )
                }
            }
        }
    }

    private func handleUnsubscribe(scopeKeys: [String]) {
        for key in scopeKeys {
            if let existing = activeScopes.removeValue(forKey: key) {
                existing.observerTask?.cancel()
            }
        }
    }

    private func handleUploadTx(
        requestId: UInt8,
        txId: UInt64,
        scopeKey: String,
        txHLC: HLC,
        originActor: UInt32,
        instructions: [WireV2Instruction]
    ) async {
        guard let currentPrincipal = principal else {
            await sendNack(requestId: requestId, txId: txId, scopeKey: scopeKey, code: .auth, message: "HELLO required")
            return
        }
        if currentPrincipal.isExpired() {
            await sendNack(requestId: requestId, txId: txId, scopeKey: scopeKey, code: .auth, message: "authentication expired")
            return
        }
        guard !scopeKey.isEmpty else {
            await sendNack(requestId: requestId, txId: txId, scopeKey: scopeKey, code: .policy, message: "scopeKey must not be empty")
            return
        }

        // Collect EVERY scope touched by this upload (primary scope + every colId 0 entry + scope move fields)
        // so duplicate or empty colId 0 entries can never smuggle rows into unauthorized scopes.
        var requiredWriteScopes: [String] = [scopeKey]
        var seenScopes: Set<String> = [scopeKey]
        for instr in instructions {
            switch instr {
            case .insertObject(_, _, _, _, let cols), .updateColumns(_, _, let cols):
                for col in cols where col.colId == 0 {
                    guard case .string(let targetScope) = col.value, !targetScope.isEmpty else {
                        await sendNack(
                            requestId: requestId,
                            txId: txId,
                            scopeKey: scopeKey,
                            code: .policy,
                            message: "scope_key (colId 0) must be a non-empty string"
                        )
                        return
                    }
                    if seenScopes.insert(targetScope).inserted {
                        requiredWriteScopes.append(targetScope)
                    }
                }
            case .scopeEnter, .scopeExit:
                await sendNack(
                    requestId: requestId,
                    txId: txId,
                    scopeKey: scopeKey,
                    code: .policy,
                    message: "ScopeEnter and ScopeExit are server-synthesized"
                )
                return
            default:
                break
            }
        }

        for targetScope in requiredWriteScopes {
            let authDecision = await authorizer.authorize(principal: currentPrincipal, scopeKey: targetScope)
            switch authDecision {
            case .deny(let status, let msg):
                let code: WireV2NackCode = (status == .deniedAuth) ? .auth : .policy
                await sendNack(
                    requestId: requestId,
                    txId: txId,
                    scopeKey: scopeKey,
                    code: code,
                    message: msg.isEmpty ? "unauthorized write to scope '\(targetScope)'" : msg
                )
                return
            case .allow(let perms):
                guard perms.contains(.write) else {
                    await sendNack(
                        requestId: requestId,
                        txId: txId,
                        scopeKey: scopeKey,
                        code: .policy,
                        message: "write permission denied for scope '\(targetScope)'"
                    )
                    return
                }
            }
        }

        // Binary WritePolicyV2 enforcement (zero JSON re-parsing).
        if let writePolicy {
            let ctx = SyncV2WriteContext(
                principal: currentPrincipal,
                scopeKey: scopeKey,
                txId: txId,
                txHLC: txHLC,
                originActor: originActor
            )
            if let violation = writePolicy.violation(context: ctx, instructions: instructions, manifest: backend.manifest) {
                await sendNack(requestId: requestId, txId: txId, scopeKey: scopeKey, code: .policy, message: violation)
                return
            }
        }

        let uploadReq = SyncV2UploadRequest(
            tenantId: currentPrincipal.tenantId,
            txId: txId,
            scopeKey: scopeKey,
            txHLC: txHLC,
            originActor: originActor,
            instructions: instructions
        )

        do {
            let result = try await backend.applyUploadTransaction(uploadReq)
            switch result {
            case .ack(let ackTxId, let scopeSeq, let serverHLC, _):
                await sendFrame(
                    WireV2Frame(
                        flags: defaultOutboundFlags,
                        requestId: requestId,
                        payload: .ack(
                            ackedTxId: ackTxId,
                            scopeKey: scopeKey,
                            scopeSeq: UInt64(max(0, scopeSeq)),
                            serverHLC: serverHLC
                        )
                    )
                )
            case .nack(let nackTxId, let code, let reason):
                await sendNack(requestId: requestId, txId: nackTxId, scopeKey: scopeKey, code: code, message: reason)
            }
        } catch {
            configuration.logger.error(
                "Sync v2 applyUploadTransaction threw",
                metadata: ["scope": "\(scopeKey)", "tx_id": "\(txId)", "error": "\(error)"]
            )
            await sendNack(
                requestId: requestId,
                txId: txId,
                scopeKey: scopeKey,
                code: .transient,
                message: "backend error: \(error.localizedDescription)"
            )
        }
    }

    private func handleEphemeralDelta(
        scopeKey: String,
        streamId: UUID,
        seq: UInt64,
        payload: Data
    ) async {
        guard let currentPrincipal = principal, !currentPrincipal.isExpired() else { return }
        guard payload.count <= configuration.maxEphemeralPayloadBytes else { return }

        let authDecision = await authorizer.authorize(principal: currentPrincipal, scopeKey: scopeKey)
        guard case .allow(let perms) = authDecision, perms.contains(.ephemeral) else {
            return
        }

        do {
            try await backend.relayEphemeralDelta(
                tenantId: currentPrincipal.tenantId,
                scopeKey: scopeKey,
                streamId: streamId,
                seq: seq,
                payload: payload
            )
        } catch {
            configuration.logger.debug(
                "Sync v2 relayEphemeralDelta failed",
                metadata: ["scope": "\(scopeKey)", "error": "\(error)"]
            )
        }
    }

    // MARK: - Live Observer Lifecycle

    private func registerScopeGeneration(scopeKey: String, permissions: ScopePermissions) -> UInt64 {
        if let existing = activeScopes.removeValue(forKey: scopeKey) {
            existing.observerTask?.cancel()
        }
        let gen = nextGeneration
        nextGeneration &+= 1
        activeScopes[scopeKey] = ActiveScope(generation: gen, permissions: permissions, observerTask: nil)
        return gen
    }

    private func isCurrentGeneration(scopeKey: String, generation: UInt64) -> Bool {
        activeScopes[scopeKey]?.generation == generation
    }

    private func attachLiveObserver(
        tenantId: UUID,
        scopeKey: String,
        afterSeq: Int64,
        generation: UInt64
    ) async {
        guard isCurrentGeneration(scopeKey: scopeKey, generation: generation), !isClosedOrRevoked else {
            return
        }
        let stream = await backend.observeScopeEvents(tenantId: tenantId, scopeKey: scopeKey, afterSeq: afterSeq)
        guard isCurrentGeneration(scopeKey: scopeKey, generation: generation), !isClosedOrRevoked else {
            return
        }
        let task = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                let keepGoing = await self.forwardLiveEvent(event, scopeKey: scopeKey, generation: generation)
                if !keepGoing { break }
            }
        }
        activeScopes[scopeKey]?.observerTask = task
    }

    private func forwardLiveEvent(_ event: ScopeStreamEvent, scopeKey: String, generation: UInt64) async -> Bool {
        guard !isClosedOrRevoked, !ws.isClosed, isCurrentGeneration(scopeKey: scopeKey, generation: generation) else {
            return false
        }
        switch event {
        case .transaction(let entry):
            await sendChangelogEntry(entry)
            return true
        case .ephemeralDelta(let sKey, let streamId, let seq, let payload):
            guard negotiatedCapabilities.contains(.ephemeral) else { return true }
            await sendFrame(
                WireV2Frame(
                    flags: defaultOutboundFlags,
                    requestId: 0,
                    payload: .ephemeralDelta(scopeKey: sKey, streamId: streamId, seq: seq, payload: payload)
                )
            )
            return true
        case .scopeRevoked(let sKey, let reason):
            await revokeScopeIfSubscribed(scopeKey: sKey, reason: .accessRevoked, message: reason)
            return false
        }
    }

    private func cancelAllObservers() {
        for (_, scope) in activeScopes {
            scope.observerTask?.cancel()
        }
        activeScopes.removeAll()
    }

    // MARK: - Serialized Outbound Encoding & Send

    private func sendChangelogEntry(_ entry: ScopeChangelogEntry) async {
        do {
            let instructions = try baseCodec.decodeInstructions(entry.instructionBytes)
            await sendFrame(
                WireV2Frame(
                    flags: defaultOutboundFlags,
                    requestId: 0,
                    payload: .streamTx(
                        scopeKey: entry.scopeKey,
                        scopeSeq: UInt64(max(0, entry.scopeSeq)),
                        txHLC: entry.txHLC,
                        originActor: entry.originActor,
                        instructions: instructions
                    )
                )
            )
        } catch {
            configuration.logger.error(
                "Sync v2 failed to decode changelog instructions for delivery",
                metadata: ["scope": "\(entry.scopeKey)", "seq": "\(entry.scopeSeq)", "error": "\(error)"]
            )
        }
    }

    private func sendNack(
        requestId: UInt8,
        txId: UInt64,
        scopeKey: String,
        code: WireV2NackCode,
        message: String
    ) async {
        let retryMs: UInt32 = (code == .transient) ? configuration.transientNackRetryAfterMs : 0
        await sendFrame(
            WireV2Frame(
                flags: defaultOutboundFlags,
                requestId: requestId,
                payload: .nack(txId: txId, scopeKey: scopeKey, code: code, message: message, retryAfterMs: retryMs)
            )
        )
    }

    private func sendFrame(_ frame: WireV2Frame) async {
        guard !isClosedOrRevoked, !ws.isClosed else { return }
        let encoded: Data
        do {
            encoded = try outboundCodec.encodeFrame(frame)
        } catch {
            configuration.logger.error("Sync v2 outbound frame encode failed", metadata: ["error": "\(error)"])
            return
        }
        do {
            let promise = ws.eventLoop.makePromise(of: Void.self)
            ws.send(raw: encoded, opcode: .binary, promise: promise)
            try await promise.futureResult.get()
        } catch {
            configuration.logger.debug("Sync v2 outbound frame send failed", metadata: ["error": "\(error)"])
        }
    }
}
