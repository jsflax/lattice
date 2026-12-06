#if canImport(os)
import os
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@_exported import LatticeSwiftCppBridge
@_exported import LatticeSwiftModule

extension OpaquePointer: @unchecked @retroactive Sendable {}

extension Actor {
    
    package func invoke<Ret>(_ operation: @Sendable (isolated Self) throws -> Ret) rethrows -> Ret {
        try operation(self)
    }
    
    package func invoke<Ret>(_ operation: @Sendable (isolated Self) async throws -> Ret) async rethrows -> Ret {
        try await operation(self)
    }
    
    func invoke<V, Ret>(_ value: V, _ operation: @Sendable (isolated Self, V) async throws -> Ret) async rethrows -> Ret {
        try await operation(self, value)
    }
}

#if canImport(Combine)
@preconcurrency import Combine
#endif

@_spi(LatticeInternals) public struct _UncheckedSendable<T>: @unchecked Sendable {
    public let value: T
    
    public init(_ value: T) {
        self.value = value
    }
}
extension Logger {
    static let db = Logger(subsystem: "lattice.io", category: "db")
    static let sync = Logger(subsystem: "lattice.io", category: "sync")
}


public enum LatticeError: LocalizedError {
    case missingLatticeContext
    case transactionError(String)
    case syncReceiveFailed(String)
    /// attach() failed — repeat attach of the same database is NOT an error
    /// (idempotent); this carries schema mismatches, alias collisions with a
    /// different path, and closed-handle attaches. Catchable: the C++
    /// exception no longer crosses the interop boundary.
    case attachFailed(String)
    case detachFailed(String)
    /// `add` was called with an object that is already managed by a Lattice.
    /// Re-adding is a state error, not a programmer invariant — callers can
    /// race a sync insert or double-fire a save path — so it throws instead
    /// of trapping. Catch and treat as "already persisted".
    case alreadyManaged
    /// The backend rejected an insert (constraint violation, closed handle,
    /// I/O failure). Carries the underlying database message.
    case addFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingLatticeContext:
            return "The operation requires a Lattice database context."
        case .transactionError(let detail):
            return detail.isEmpty ? "The database transaction failed." : "The database transaction failed: \(detail)"
        case .syncReceiveFailed(let detail):
            return detail.isEmpty ? "The database could not receive the update." : "The database could not receive the update: \(detail)"
        case .attachFailed(let detail):
            return detail.isEmpty ? "The database could not be attached." : "The database could not be attached: \(detail)"
        case .detachFailed(let detail):
            return detail.isEmpty ? "The database could not be detached." : "The database could not be detached: \(detail)"
        case .alreadyManaged:
            return "The object already belongs to a Lattice database."
        case .addFailed(let detail):
            return detail.isEmpty ? "The object could not be added to the database." : "The object could not be added to the database: \(detail)"
        }
    }
}

public struct IsolationWeakRef: @unchecked Sendable {
    var isolation: (any Actor)?
    weak var value: (any Model)?
}

extension Model {
    func weakCapture(isolation: (any Actor)? = #isolation) -> IsolationWeakRef {
        IsolationWeakRef(isolation: isolation, value: self)
    }
}

// NOTE: a `LatticeExecutor: SerialExecutor` used to live here. It was unused
// (zero references) and `SerialExecutor`/`ExecutorJob` are iOS 17+, so it was
// removed to support the iOS 15 deployment floor.

extension UnsafeMutablePointer: @unchecked @retroactive Sendable {
}
extension UnsafeMutableRawPointer: @unchecked @retroactive Sendable {
}
// The db is reached exclusively through swift_lattice_ref (a foreign reference
// on iOS 16.4+, a copyable value type below the floor) — Swift never names the
// underlying swift_lattice FRT.
extension lattice.swift_lattice_ref: Hashable, Equatable, @unchecked @retroactive Sendable {
    public var hashValue: Int {
        Int(self.hash_value())
    }

    public static func ==(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.hashValue == rhs.hashValue
    }
}

public struct Lattice {
    // UnfairLock back-deploys (os_unfair_lock, iOS 10+); OSAllocatedUnfairLock
    // would force an iOS-16 floor. Same primitive underneath.
    private static let synchronizersLock = UnfairLock(initialState: ())
    
    public struct SyncConfiguration {
        
    }
    
    /// URLSession-backed sync transport that bridges to C++ generic_sync_transport
    internal final class WebsocketClient: @unchecked Sendable {
        private var webSocketTask: URLSessionWebSocketTask?
        private var currentState: lattice.transport_state = .closed
        private let stateLock = NSRecursiveLock()
        private var acceptsCallbacks = false
        private var certificatePin: String?
        private func withState<T>(_ body: () -> T) -> T {
            stateLock.lock(); defer { stateLock.unlock() }; return body()
        }
        // Recreated per connect attempt — see performConnect.
        private var session: URLSession
        private let delegateHandler: WebSocketDelegateHandler

        // Pointers to trigger C++ callbacks - set after generic_websocket_client is created.
        // Guarded by callbackCond so C++ triggers NEVER execute while holding stateLock
        // (eliminating AB-BA deadlocks with synchronizer_v2::mutex_ -> transport->send -> stateLock),
        // while destroy_callback drains any in-flight triggers on other threads before returning.
        private let callbackCond = NSCondition()
        private var cxxClientPtr: UnsafeMutableRawPointer?
        private var destroying = false
        private var activeTriggersByThread: [ObjectIdentifier: Int] = [:]

        private func withCxxClient(_ body: (UnsafeMutablePointer<lattice.generic_sync_transport>) -> Void) {
            let threadKey = ObjectIdentifier(Thread.current)
            callbackCond.lock()
            guard !destroying, let ptr = cxxClientPtr else {
                callbackCond.unlock()
                return
            }
            activeTriggersByThread[threadKey, default: 0] += 1
            callbackCond.unlock()

            defer {
                callbackCond.lock()
                if let count = activeTriggersByThread[threadKey] {
                    if count <= 1 {
                        activeTriggersByThread.removeValue(forKey: threadKey)
                    } else {
                        activeTriggersByThread[threadKey] = count - 1
                    }
                }
                if destroying {
                    callbackCond.broadcast()
                }
                callbackCond.unlock()
            }

            body(ptr.assumingMemoryBound(to: lattice.generic_sync_transport.self))
        }

        final class WebSocketDelegateHandler: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
            weak var client: WebsocketClient?

            // The handler is shared across the per-attempt sessions (see
            // performConnect). Events from an invalidated PREVIOUS session —
            // its task's cancellation fires didComplete(NSURLErrorCancelled)
            // — must not tear down the CURRENT attempt: without this guard the
            // cancel of attempt N-1 error-looped attempt N forever.
            func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
                guard let client else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                let admission = client.withState {
                    (client.acceptsCallbacks && client.session === session, client.certificatePin)
                }
                guard admission.0 else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                var disposition: URLSession.AuthChallengeDisposition = .performDefaultHandling
                var credential: URLCredential?
                if let pin = admission.1 {
                    disposition = .cancelAuthenticationChallenge
                    #if canImport(Security)
                    credential = LatticeTLSTrust.credential(for: challenge, certificateSHA256: pin)
                    if credential != nil { disposition = .useCredential }
                    #endif
                }
                // Trust evaluation may outlive a disconnect/reconnect. Re-admit the
                // exact session and pin before returning a credential to URLSession.
                client.withState {
                    guard client.acceptsCallbacks, client.session === session,
                          client.certificatePin == admission.1 else {
                        completionHandler(.cancelAuthenticationChallenge, nil)
                        return
                    }
                    completionHandler(disposition, credential)
                }
            }

            func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                            didOpenWithProtocol protocol: String?) {
                client?.handleOpen(for: session)
            }

            func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
                let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                client?.handleClose(for: session, code: Int(closeCode.rawValue), reason: text)
            }

            func urlSession(_ session: URLSession, task: URLSessionTask,
                            didCompleteWithError error: (any Swift.Error)?) {
                if let error {
                    client?.handleError(for: session, error.localizedDescription)
                }
            }
        }

        init() {
            delegateHandler = WebSocketDelegateHandler()
            session = URLSession(configuration: .default, delegate: delegateHandler, delegateQueue: nil)
            delegateHandler.client = self
        }

        /// Creates the C++ generic_sync_transport that wraps this Swift client.
        /// Returns a raw pointer that C++ will take ownership of via unique_ptr.
        func createCxxClient() -> UnsafeMutableRawPointer {
            let clientPtr = Unmanaged.passRetained(self).toOpaque()

            let cxxClient = lattice.generic_sync_transport(
                clientPtr,
                // connect_fn
                { ptr, urlPtr, headersPtr in
                    guard let ptr = ptr, let urlPtr = urlPtr, let headersPtr = headersPtr else { return }
                    let client = Unmanaged<WebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                    let url = String(urlPtr.assumingMemoryBound(to: std.string.self).pointee)
                    let headers = headersPtr.assumingMemoryBound(to: lattice.HeadersMap.self).pointee
                    client.performConnect(url: url, headers: headers)
                },
                // disconnect_fn
                { ptr in
                    guard let ptr = ptr else { return }
                    let client = Unmanaged<WebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                    client.performDisconnect()
                },
                // state_fn
                { ptr in
                    guard let ptr = ptr else { return .closed }
                    let client = Unmanaged<WebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                    return client.withState { client.currentState }
                },
                // send_fn
                { ptr, messagePtr in
                    guard let ptr = ptr, let messagePtr = messagePtr else { return }
                    let client = Unmanaged<WebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                    let message = messagePtr.assumingMemoryBound(to: lattice.transport_message.self).pointee
                    client.performSend(message)
                }
            )

            // Allocate and store the C++ client so we can call trigger methods
            let cxxPtr = UnsafeMutablePointer<lattice.generic_sync_transport>.allocate(capacity: 1)
            cxxPtr.initialize(to: cxxClient)
            self.cxxClientPtr = UnsafeMutableRawPointer(cxxPtr)
            cxxPtr.pointee.set_certificate_pin_callback { ptr, fingerprintPtr in
                guard let ptr, let fingerprintPtr else { return false }
                let client = Unmanaged<WebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                let pin = String(fingerprintPtr.assumingMemoryBound(to: std.string.self).pointee)
                guard pin.isEmpty || LatticeTLSPin.isValid(pin) else { return false }
                #if !canImport(Security)
                guard pin.isEmpty else { return false }
                #endif
                return client.withState {
                    client.certificatePin = pin.isEmpty ? nil : pin
                    return true
                }
            }
            cxxPtr.pointee.set_destroy_callback { ptr in
                guard let ptr else { return }
                let client = Unmanaged<WebsocketClient>.fromOpaque(ptr).takeRetainedValue()
                client.performDisconnect()
                let selfThread = ObjectIdentifier(Thread.current)
                client.callbackCond.lock()
                client.destroying = true
                while client.activeTriggersByThread.contains(where: { $0.key != selfThread && $0.value > 0 }) {
                    client.callbackCond.wait()
                }
                client.cxxClientPtr = nil
                client.callbackCond.unlock()
            }

            // Return as websocket_client* for unique_ptr
            return UnsafeMutableRawPointer(cxxPtr)
        }

        private func performConnect(url urlString: String, headers: lattice.HeadersMap) {
            guard let url = URL(string: urlString) else {
                triggerError("Invalid URL: \(urlString)")
                return
            }
            stateLock.lock(); defer { stateLock.unlock() }

            // Fresh ephemeral session per attempt. URLSession caches auth
            // state per protection space: after ONE 401 response (e.g. the
            // server's boot window while litestream restores the auth DB),
            // CFNetwork stopped sending our manually-set Authorization header
            // on every subsequent task in the same session — so a daemon that
            // ever saw a 401 reconnected anonymously FOREVER (production:
            // hours of 60s-cadence 401s while the same token passed via curl).
            // An ephemeral config also drops cookies/credential caches.
            acceptsCallbacks = false
            webSocketTask?.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
            session = URLSession(configuration: .ephemeral, delegate: delegateHandler, delegateQueue: nil)

            var request = URLRequest(url: url)
            headers.forEach { (keyValuePair) in
                let key = keyValuePair.first
                let value = keyValuePair.second
                request.setValue(String(value), forHTTPHeaderField: String(key))
            }

            acceptsCallbacks = true
            currentState = .connecting
            webSocketTask = session.webSocketTask(with: request)
            webSocketTask?.maximumMessageSize = 128 * 1024 * 1024  // 128 MB (default is 1 MB)
            webSocketTask?.resume()
        }

        private func performDisconnect() {
            stateLock.lock(); defer { stateLock.unlock() }
            acceptsCallbacks = false
            currentState = .closed
            webSocketTask?.cancel(with: .normalClosure, reason: nil)
            webSocketTask = nil
            session.invalidateAndCancel()
            // The C++ callback pointer belongs to the transport lifetime, not
            // this connection attempt. Destruction retires it under this lock.
        }

        private func performSend(_ message: lattice.transport_message) {
            let wsMessage = Self.webSocketMessage(message)
            let snapshot: (task: URLSessionWebSocketTask, session: URLSession)? = withState {
                guard acceptsCallbacks, let task = webSocketTask else { return nil }
                return (task, session)
            }
            guard let snapshot else { return }
            snapshot.task.send(wsMessage) { [weak self] error in
                if let error {
                    self?.handleError(for: snapshot.session, error.localizedDescription)
                }
            }
        }

        /// Copy before the C++ transport callback returns. Do not ask an imported std::vector for
        /// Swift Sequence/Collection witnesses: Data(vector) crashes in the witness accessor on
        /// iOS 26 with a newer compiler, as it already did on aarch64 Linux (see NIOWebsocketClient).
        internal static func webSocketMessage(_ message: lattice.transport_message) -> URLSessionWebSocketTask.Message {
            if message.msg_type == .text {
                return .string(String(message.as_string()))
            }
            let bytes = message.data
            let count = Int(bytes.size())
            var data = Data(capacity: count)
            for index in 0..<count {
                data.append(bytes[index])
            }
            return .data(data)
        }

        private func startReceiving() {
            let receivingSession = session
            webSocketTask?.receive { [weak self] result in
                guard let self else { return }
                let isCurrent = self.withState { self.acceptsCallbacks && self.session === receivingSession }
                guard isCurrent else { return }
                switch result {
                case .success(let message):
                    var cxxMessage = lattice.transport_message()
                    switch message {
                    case .string(let text):
                        cxxMessage = lattice.transport_message.from_string(std.string(text))
                    case .data(let data):
                        var vec = lattice.ByteVector()
                        for byte in data {
                            vec.push_back(byte)
                        }
                        cxxMessage = lattice.transport_message.from_binary(vec)
                    @unknown default:
                        break
                    }
                    // Deliver OUTSIDE stateLock so C++ callbacks can re-acquire synchronizer mutexes
                    // without colliding with concurrent send/disconnect -> stateLock.
                    self.triggerMessage(cxxMessage)
                    self.withState {
                        if self.acceptsCallbacks && self.session === receivingSession {
                            self.startReceiving()
                        }
                    }

                case .failure(let error):
                    self.handleError(for: receivingSession, error.localizedDescription)
                }
            }
        }

        private func handleOpen(for candidate: URLSession) {
            let opened = withState { () -> Bool in
                guard acceptsCallbacks && session === candidate else { return false }
                currentState = .open
                startReceiving()
                return true
            }
            if opened {
                triggerOpen()
            }
        }

        private func handleClose(for candidate: URLSession, code: Int, reason: String) {
            let closed = withState { () -> Bool in
                guard acceptsCallbacks && session === candidate else { return false }
                acceptsCallbacks = false
                currentState = .closed
                webSocketTask = nil
                return true
            }
            if closed {
                triggerClose(code: code, reason: reason)
            }
        }

        private func handleError(for candidate: URLSession, _ error: String) {
            let outcome: (closeCode: Int, closeReason: String)? = withState { () -> (Int, String)? in
                guard acceptsCallbacks && session === candidate else { return nil }
                let task = webSocketTask
                acceptsCallbacks = false
                currentState = .closed
                webSocketTask = nil
                let rawCode = task?.closeCode ?? .invalid
                let code = rawCode == .invalid ? 1006 : rawCode.rawValue
                let reason = task?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? error
                return (code, reason)
            }
            if let outcome {
                triggerError(error)
                // Darwin URLSessionWebSocketTask often fails an in-flight receive() with
                // ENOTCONN before didCloseWith fires. Since acceptsCallbacks is now false,
                // didCloseWith will be suppressed, so emit the terminal close here too.
                triggerClose(code: outcome.closeCode, reason: outcome.closeReason)
            }
        }

        // MARK: - C++ trigger methods

        private func triggerOpen() {
            withCxxClient { $0.pointee.trigger_on_open() }
        }

        private func triggerMessage(_ message: lattice.transport_message) {
            withCxxClient { $0.pointee.trigger_on_message(message) }
        }

        private func triggerError(_ error: String) {
            withCxxClient { $0.pointee.trigger_on_error(std.string(error)) }
        }

        private func triggerClose(code: Int, reason: String) {
            withCxxClient { $0.pointee.trigger_on_close(Int32(code), std.string(reason)) }
        }

        deinit { session.invalidateAndCancel() }
    }

    /// Registers the Swift network factory with C++ layer. Called once on first Lattice init.
    /// On Apple platforms, uses URLSession WebSocket. On Linux, uses NIO-based WebSocketKit.
    private nonisolated(unsafe) static var networkFactoryRegistered = false
    private static func registerNetworkFactoryIfNeeded() {
        guard !networkFactoryRegistered else { return }
        networkFactoryRegistered = true

        lattice.register_generic_network_factory(
            nil,  // no user_data needed
            nil,  // http_fn - not implemented yet
            // websocket_fn
            { _ in
                #if os(Linux)
                let client = NIOWebsocketClient()
                #else
                let client = WebsocketClient()
                #endif
                return client.createCxxClient().assumingMemoryBound(to: lattice.sync_transport.self)
            },
            nil   // destroy_fn
        )
    }
    
    private struct Scheduler: Equatable, Hashable {
        let scheduler: lattice.SharedScheduler
        private var isolation: (any Actor)?
        
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.isolation === rhs.isolation
        }
        
        func hash(into hasher: inout Hasher) {
            isolation.map {
                hasher.combine(ObjectIdentifier($0))
            }
        }
        private let isolationPtr: UnsafeMutablePointer<(any Actor)?>
        
        init(isolation: isolated (any Actor)? = #isolation) {
            self.isolation = isolation
            isolationPtr = UnsafeMutablePointer.allocate(capacity: 1)
            isolationPtr.initialize(to: self.isolation)
            self.scheduler = lattice.generic_scheduler(isolationPtr, { work, ptr in
                guard let isolation = ptr?.assumingMemoryBound(to: (any Actor)?.self) else {
                    lattice.generic_scheduler.execute_work(work)
                    return
                }
                if let isolation = isolation.pointee {
                    Task {
                        await isolation.invoke { actor in
                            lattice.generic_scheduler.execute_work(work)
                        }
                    }
                } else {
                    lattice.generic_scheduler.execute_work(work)
                }
            }, { ptr in
                true
            }, { otherScheduler, ptr in
                guard let isolation = ptr?.assumingMemoryBound(to: (any Actor)?.self) else {
                    return false
                }
                return otherScheduler?.withMemoryRebound(to: lattice.generic_scheduler.self, capacity: 1) { pointer in
                    // Compare the actual actor instances, not the pointer addresses.
                    // Each Scheduler allocates its own isolationPtr, so we need to dereference
                    // and compare the actors using identity (===).
                    let otherIsolation = pointer.pointee.context_.assumingMemoryBound(to: (any Actor)?.self)
                    let ourActor = isolation.pointee
                    let otherActor = otherIsolation.pointee
                    // Both nil means same (no isolation)
                    if ourActor == nil && otherActor == nil { return true }
                    // One nil, one non-nil means different
                    guard let our = ourActor, let other = otherActor else { return false }
                    // Compare actor identity
                    return our === other
                } ?? false
            }, { ptr in
                return true
            }, { ptr in
                guard let ptr else { return }
                let isolation = ptr.assumingMemoryBound(to: (any Actor)?.self)
                isolation.deinitialize(count: 1)
                isolation.deallocate()
            }).make_shared()
        }
    }
    
    // MARK: - SyncFilter

    /// Controls which tables and rows are uploaded during sync.
    ///
    /// Semantics:
    /// - `nil` (default on Configuration) → sync everything (backwards compatible)
    /// - `SyncFilter()` (empty) → for UPLOADS this behaves like `nil` (LatticeCore
    ///   builds no WHERE clause for an empty entry list — it is NOT a "sync
    ///   nothing" switch; it only empties the filtered sync SET). To upload
    ///   nothing independently of filtering or local write access, set
    ///   `Configuration.uploadsEnabled = false`.
    /// - `SyncFilter` with entries → whitelist: only listed tables, with optional per-row SQL predicates
    ///
    /// The filter is **upload-only** — it controls what leaves the device.
    /// Downloads from the server are always accepted unfiltered.
    public struct SyncFilter: Sendable, Equatable, Hashable {
        /// tableName → SQL WHERE clause (nil = all rows in that table)
        internal var entries: [String: String?] = [:]

        public init() {}

        /// Include all rows of this model type in the sync set.
        public mutating func include<T: Model>(_ type: T.Type) {
            entries.updateValue(nil, forKey: T.entityName)
        }

        /// Include only rows matching the predicate.
        public mutating func include<T: Model>(_ type: T.Type, where predicate: @Sendable (Query<T>) -> Query<Bool>) {
            entries[T.entityName] = predicate(Query<T>()).predicate
        }

        /// Remove this model type from the sync set.
        public mutating func exclude<T: Model>(_ type: T.Type) {
            entries.removeValue(forKey: T.entityName)
        }
    }

    /// IPC sync target. Each target creates a Unix domain socket channel for
    /// cross-process sync. The first process to open a channel becomes the
    /// server; subsequent processes connect as clients.
    public struct IPCSyncTarget: Sendable, Equatable, Hashable {
        /// Shared channel name. Both sides use the same name → same socket path.
        public var channel: String

        /// Optional upload filter for this IPC channel.
        public var syncFilter: SyncFilter?

        /// Optional explicit socket path. When set, bypasses the default
        /// platform-specific path resolution. Required when the two processes
        /// have different HOME directories (e.g. macOS app ↔ iOS simulator).
        public var socketPath: String?

        /// Whether NARROWING this channel's filter emits removal DELETEs to
        /// the peer (Stage A4). Default true: the peer's mirror is trimmed
        /// to match the new filter.
        ///
        /// Set false when the peer is a shared/multi-writer database whose
        /// contents are not this side's to trim — narrowing then updates
        /// only local sync bookkeeping and the peer keeps every row it
        /// already has. That is the correct semantic for a channel feeding
        /// a group database: un-sharing a project must stop FUTURE sharing,
        /// not delete what teammates already received (and it removes the
        /// divergence class where field-delta updates land on rows the
        /// mirror-clear deleted).
        public var narrowingEmitsRemovals: Bool

        public init(channel: String, syncFilter: SyncFilter? = nil, socketPath: String? = nil,
                    narrowingEmitsRemovals: Bool = true) {
            self.channel = channel
            self.syncFilter = syncFilter
            self.socketPath = socketPath
            self.narrowingEmitsRemovals = narrowingEmitsRemovals
        }
    }

    public struct Configuration: Sendable, Equatable, Hashable {
        /// Where the database lives (1.0 item E2, replaces `isStoredInMemoryOnly`).
        public enum Storage: Sendable, Equatable, Hashable {
            /// On-disk database at the given file URL.
            case file(URL)
            /// Same-process in-memory database. Handles opened with the SAME
            /// name share one database (and cross-notify); distinct names are
            /// fully isolated. Backed by a shared-cache SQLite URI
            /// (`file:<name>?mode=memory&cache=shared`).
            case memory(named: String)
            /// A fresh, private in-memory database (unique name per call —
            /// two configurations built with `.memory()` never share).
            public static func memory() -> Storage { .memory(named: UUID().uuidString) }
        }

        public var storage: Storage

        /// The exact path/URI handed to the C++ core — also the key the
        /// attach/detach bookkeeping shares with the core's own path-keyed
        /// attachment table. Memory names are percent-encoded so characters
        /// that would terminate the SQLite URI path ('?', '#', '%', ' ')
        /// cannot silently turn a memory database into an on-disk file or
        /// collide two distinct names.
        internal var canonicalPath: String {
            switch storage {
            case .file(let url):
                return url.path
            case .memory(let name):
                var allowed = CharacterSet.alphanumerics
                allowed.insert(charactersIn: "-._~")
                let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
                return "file:\(encoded)?mode=memory&cache=shared"
            }
        }

        /// The on-disk location for `.file` storage. For in-memory storage the
        /// getter returns the legacy `:memory:` placeholder URL; setting this
        /// switches the configuration to `.file` storage.
        public var fileURL: URL {
            get {
                switch storage {
                case .file(let url): return url
                case .memory: return URL(fileURLWithPath: ":memory:")
                }
            }
            set { storage = .file(newValue) }
        }
        public var authorizationToken: String?
        public var wssEndpoint: URL?
        /// Optional durable WSS channel identity, separate from the address dialed above.
        /// Nil keeps the endpoint-derived identity. Retain the original endpoint here when
        /// changing transport-only URL parameters for an existing channel; changing this
        /// value selects different durable receipts, cursors and replication slots.
        /// Never reuse an identity for a different peer or authorization scope.
        public var wssSyncIdentity: URL?
        /// Optional SHA-256 of TLS leaf certificate DER. Apple transport only;
        /// other transports reject nonempty pins instead of silently ignoring them.
        public var pinnedServerCertificateSHA256: String? = nil
        /// WSS startup only; IPC targets retain their existing startup behavior.
        /// On initial handle creation, deferred mode opens/migrates local storage
        /// without WSS ownership, sync-only repair or a transport. Call connectSync()
        /// after reading it. Same-configuration cached opens share the existing lifecycle.
        public enum SyncStartup: Sendable, Hashable { case automatic, deferred }
        public var syncStartup: SyncStartup = .automatic
        /// Optional app background-refresh policy. `nil` leaves background
        /// scheduling disabled. This value does not itself register a task.
        public var backgroundSync: BackgroundSync?
        // Derived handles share a lifecycle lineage while remaining local-only.
        // The runtime token is intentionally excluded from configuration value
        // equality/hash; native identity conflicts are checked at attachment.
        internal var backgroundSyncManaged = false
        internal var backgroundSyncLineage: BackgroundSyncLineage?
        /// Disable outbound sync data while retaining downloads and their acknowledgements.
        /// This is independent of local write access and upload filters.
        public var uploadsEnabled: Bool = true
        private var scheduler: Scheduler

        /// Schema migration definitions keyed by version number.
        /// Stored here so that `SendableReference.resolve(on:)` can reconstruct
        /// a `Lattice` with the correct target schema version.
        public var migration: [Int: Migration]?

        /// Open an already activated file at exactly this positive Int32 version, with no create,
        /// migration, schema repair or automatic maintenance. The complete typed schema must have
        /// a current persisted fingerprint. These local handles use the admitted connection for
        /// reads, cannot attach databases or own WSS/IPC, and require full close/open to reconnect.
        /// nil preserves normal open behavior. Invalid or conflicting values throw at open.
        public var requiredExistingSchemaVersion: Int?

        /// Whether opening file-backed storage may create a missing file.
        /// Disabling creation still allows normal schema initialization and
        /// migration of an existing file. This is independent of strict
        /// `requiredExistingSchemaVersion` admission and does not affect memory storage.
        public var allowsFileCreation: Bool = true

        /// Read-only mode. When true:
        /// - Database is opened with SQLITE_OPEN_READONLY
        /// - No WAL mode (uses existing journal mode)
        /// - No table creation or schema changes
        /// - No sync, no change hooks
        /// Use this for bundled template databases in app resources.
        public var isReadOnly: Bool = false

        /// Filter controlling which tables/rows are uploaded during sync.
        /// `nil` (default) syncs everything. Empty filter syncs nothing.
        public var syncFilter: SyncFilter?

        /// IPC sync targets for cross-process database synchronization.
        public var ipcTargets: [IPCSyncTarget]?

        /// The library default busy timeout (30s). Named so callers that layer
        /// their own policy on top of a caller-supplied configuration can tell
        /// "the default nobody thought about" from an explicit choice — the
        /// relay does exactly that when it applies its own bounded apply budget
        /// (`SyncRelayApplyPolicy.busyTimeoutMs`).
        public static let defaultBusyTimeoutMs = 30_000

        /// Statement-level SQLite busy timeout in milliseconds, applied to all
        /// connections of this database. It is ALSO the wall-clock budget
        /// LatticeCore gives `BEGIN IMMEDIATE` to acquire the write lock, so a
        /// large value is a long park under contention, not just a long
        /// statement timeout. Headless/server processes can keep the default
        /// (30s); interactive apps that write on the main thread should set a
        /// small value (e.g. 5000) so a stuck writer can't hang the UI, and
        /// anything serving a live socket should be smaller still.
        public var busyTimeoutMs: Int = Configuration.defaultBusyTimeoutMs {
            didSet { busyTimeoutMsWasCustomized = true }
        }
        /// Whether `busyTimeoutMs` was chosen by the caller — assigned after
        /// init, or passed non-default AT init. How the relay distinguishes
        /// "didn't think about it" (gets the relay budget) from an explicit
        /// choice (respected verbatim, even 30s). One residual blind spot:
        /// `init(busyTimeoutMs: 30_000)` — explicitly passing the default
        /// VALUE at init — is indistinguishable from omission; assign the
        /// property post-init to state that intent.
        public private(set) var busyTimeoutMsWasCustomized = false

        /// Sync tuning knobs (1.0 item I2), forwarded into every synchronizer
        /// this database creates (WSS and IPC). Every field is optional: nil
        /// keeps the core default — this surface never re-states a default, so
        /// core-side default changes apply everywhere at once. Values that
        /// would break the synchronizer are IGNORED (the knob keeps its core
        /// default): `chunkSize <= 0` (would permanently stall uploads),
        /// `baseDelaySeconds`/`maxDelaySeconds <= 0` (reconnect hot loop), and
        /// negative windows/intervals. `0` remains meaningful where it means
        /// "disabled": `maxReconnectAttempts` (unlimited), `uploadCoalesceMs`
        /// (legacy immediate dispatch), checkpoint intervals (off).
        public struct SyncTuning: Sendable, Equatable, Hashable {
            /// Max events per sync message (core default 1000).
            public var chunkSize: Int?
            /// 0 = unlimited (core default).
            public var maxReconnectAttempts: Int?
            public var baseDelaySeconds: Double?
            public var maxDelaySeconds: Double?
            /// A connection must stay open at least this long before a drop
            /// resets the reconnect backoff (flapping-endpoint guard).
            public var stableConnectionMs: Int?
            /// Upload-tick coalescing window; 0 = legacy immediate dispatch.
            public var uploadCoalesceMs: Int?
            /// Periodic WAL maintenance cadences; require uploadCoalesceMs > 0.
            public var checkpointPassiveIntervalMs: Int?
            public var checkpointTruncateIntervalMs: Int?
            /// Incremental upload cursor (core default true).
            public var useUploadFloor: Bool?
            /// This database's OWN sync connections register their replication
            /// slot as an OBSERVER: a read-only dial whose upload floor never
            /// advances. Observer slots are excluded from every compaction
            /// floor, so a read-only replica can still prune its history.
            /// `isReadOnly` implies it; set it explicitly for an observer-token
            /// dial on a writable handle. Never inferred from the sync filter
            /// (an empty filter means "upload everything").
            public var registersAsObserver: Bool?

            public init(chunkSize: Int? = nil,
                        maxReconnectAttempts: Int? = nil,
                        baseDelaySeconds: Double? = nil,
                        maxDelaySeconds: Double? = nil,
                        stableConnectionMs: Int? = nil,
                        uploadCoalesceMs: Int? = nil,
                        checkpointPassiveIntervalMs: Int? = nil,
                        checkpointTruncateIntervalMs: Int? = nil,
                        useUploadFloor: Bool? = nil,
                        registersAsObserver: Bool? = nil) {
                self.chunkSize = chunkSize
                self.maxReconnectAttempts = maxReconnectAttempts
                self.baseDelaySeconds = baseDelaySeconds
                self.maxDelaySeconds = maxDelaySeconds
                self.stableConnectionMs = stableConnectionMs
                self.uploadCoalesceMs = uploadCoalesceMs
                self.checkpointPassiveIntervalMs = checkpointPassiveIntervalMs
                self.checkpointTruncateIntervalMs = checkpointTruncateIntervalMs
                self.useUploadFloor = useUploadFloor
                self.registersAsObserver = registersAsObserver
            }
        }

        /// nil = all core defaults.
        public var syncTuning: SyncTuning?

        /// Audit-history retention. `nil` (default) keeps every audit entry
        /// forever — the pre-1.8 behavior. A value arms one small maintenance
        /// thread in LatticeCore that prunes entries every attached process has
        /// already delivered (an entry is dead milliseconds after its commit:
        /// every live change feed seeds its cursor from `MAX(id)` and reads
        /// forward, and a fresh open never replays history). The prune is
        /// insertion-time based (recorded watermarks, not the row's own
        /// `timestamp`), capped by non-observer replication-slot floors, and
        /// never renumbers ids — so it is safe with any number of processes on
        /// the file. N handles on one file coordinate through the store and do
        /// ONE prune per half-window. Ten minutes is plenty for a store whose
        /// only audit readers are live feeds; a store that syncs keeps what its
        /// synchronizers still need regardless of this value.
        public var auditRetention: TimeInterval?

        /// Controls local `AuditLog` persistence and trigger generation (Lattice 4.0).
        ///
        /// Defaults to ``LocalHistoryMode/boundedHeaderRing(maxRows:)`` (8,192 rows)
        /// on native stores, eliminating unbounded `changedFields` JSON bloat while
        /// preserving cross-process observer notifications and `changeHeaders`.
        ///
        /// Legacy Sync v1 configurations (`wssEndpoint != nil` or non-empty `ipcTargets`)
        /// automatically promote an uncustomized default to ``LocalHistoryMode/fullAuditLog``
        /// so Sync v1 uploads retain full `changedFields` payloads unless you explicitly
        /// set `localHistory`.
        public var localHistory: LocalHistoryMode = .boundedHeaderRing() {
            didSet { localHistoryWasCustomized = true }
        }

        /// Whether `localHistory` was explicitly chosen by the caller (at init or post-init).
        public private(set) var localHistoryWasCustomized = false

        /// Effective local history mode forwarded to LatticeCore after legacy Sync v1 auto-promotion.
        internal var effectiveLocalHistory: LocalHistoryMode {
            if !localHistoryWasCustomized && (wssEndpoint != nil || !(ipcTargets?.isEmpty ?? true)) {
                return .fullAuditLog
            }
            return localHistory
        }

        /// Live-results tuning knobs (item A §1.7): shape/page cache bounds
        /// active from Commit 1; belt/TTL/keeper knobs consumed by later
        /// commits (see `ResultsTuning`).
        public var resultsTuning: ResultsTuning = .init()

        // MARK: Equatable / Hashable (migration excluded — closures aren't comparable)
        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.storage == rhs.storage &&
            lhs.authorizationToken == rhs.authorizationToken &&
            lhs.wssEndpoint == rhs.wssEndpoint &&
            lhs.wssSyncIdentity == rhs.wssSyncIdentity &&
            lhs.pinnedServerCertificateSHA256 == rhs.pinnedServerCertificateSHA256 &&
            lhs.syncStartup == rhs.syncStartup &&
            lhs.backgroundSync == rhs.backgroundSync &&
            lhs.backgroundSyncManaged == rhs.backgroundSyncManaged &&
            lhs.uploadsEnabled == rhs.uploadsEnabled &&
            lhs.scheduler == rhs.scheduler &&
            lhs.isReadOnly == rhs.isReadOnly &&
            lhs.allowsFileCreation == rhs.allowsFileCreation &&
            lhs.requiredExistingSchemaVersion == rhs.requiredExistingSchemaVersion &&
            lhs.syncFilter == rhs.syncFilter &&
            lhs.ipcTargets == rhs.ipcTargets &&
            lhs.busyTimeoutMs == rhs.busyTimeoutMs &&
            lhs.syncTuning == rhs.syncTuning &&
            lhs.localHistory == rhs.localHistory &&
            lhs.localHistoryWasCustomized == rhs.localHistoryWasCustomized &&
            lhs.resultsTuning == rhs.resultsTuning
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(storage)
            hasher.combine(authorizationToken)
            hasher.combine(wssEndpoint)
            hasher.combine(wssSyncIdentity)
            hasher.combine(pinnedServerCertificateSHA256)
            hasher.combine(syncStartup)
            hasher.combine(backgroundSync)
            hasher.combine(backgroundSyncManaged)
            hasher.combine(uploadsEnabled)
            hasher.combine(scheduler)
            hasher.combine(isReadOnly)
            hasher.combine(allowsFileCreation)
            hasher.combine(requiredExistingSchemaVersion)
            hasher.combine(syncFilter)
            hasher.combine(ipcTargets)
            hasher.combine(busyTimeoutMs)
            hasher.combine(syncTuning)
            hasher.combine(localHistory)
            hasher.combine(localHistoryWasCustomized)
            hasher.combine(resultsTuning)
        }

        /// Directory for the default (unnamed) database file: the user
        /// documents directory, falling back to the current working directory
        /// where none exists (headless Linux daemons, some sandboxed utility
        /// processes). A missing documents directory is an environment
        /// condition, not a programmer error — it must not trap.
        private static func defaultDatabaseDirectory() -> URL {
            do {
                return try FileManager.default.url(for: .documentDirectory,
                                                   in: .userDomainMask,
                                                   appropriateFor: nil,
                                                   create: false)
            } catch {
                Logger.db.warning("Configuration: no documents directory (\(String(describing: error))) — falling back to the current working directory")
                return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            }
        }

        public init(storage: Storage? = nil, fileURL: URL? = nil,
                    authorizationToken: String? = nil, wssEndpoint: URL? = nil,
                    wssSyncIdentity: URL? = nil,
                    isReadOnly: Bool = false, migration: [Int: Migration]? = nil,
                    syncFilter: SyncFilter? = nil,
                    busyTimeoutMs: Int = Configuration.defaultBusyTimeoutMs,
                    syncTuning: SyncTuning? = nil,
                    syncStartup: SyncStartup = .automatic,
                    backgroundSync: BackgroundSync? = nil,
                    requiredExistingSchemaVersion: Int? = nil,
                    allowsFileCreation: Bool = true) {
            // storage wins; fileURL is the long-standing convenience spelling;
            // neither → the default documents-directory database.
            self.storage = storage ?? .file(fileURL ?? Self.defaultDatabaseDirectory()
                .appendingPathComponent("lattice\(wssEndpoint != nil ? "_ws" : "").sqlite"))
            self.authorizationToken = authorizationToken
            self.wssEndpoint = wssEndpoint
            self.wssSyncIdentity = wssSyncIdentity
            self.syncStartup = syncStartup
            self.backgroundSync = backgroundSync
            self.scheduler = Scheduler()
            self.isReadOnly = isReadOnly
            self.allowsFileCreation = allowsFileCreation
            self.migration = migration
            self.requiredExistingSchemaVersion = requiredExistingSchemaVersion
            self.syncFilter = syncFilter
            self.busyTimeoutMs = busyTimeoutMs
            self.busyTimeoutMsWasCustomized = (busyTimeoutMs != Configuration.defaultBusyTimeoutMs)
            self.syncTuning = syncTuning
            self.localHistory = .boundedHeaderRing()
            self.localHistoryWasCustomized = false
        }

        /// Creates a store configuration with an explicit ``LocalHistoryMode``.
        ///
        /// Using a non-optional `localHistory` parameter guarantees `.none`
        /// always resolves to ``LocalHistoryMode/none`` rather than `Optional.none`.
        public init(storage: Storage? = nil, fileURL: URL? = nil,
                    authorizationToken: String? = nil, wssEndpoint: URL? = nil,
                    wssSyncIdentity: URL? = nil,
                    isReadOnly: Bool = false, migration: [Int: Migration]? = nil,
                    syncFilter: SyncFilter? = nil,
                    busyTimeoutMs: Int = Configuration.defaultBusyTimeoutMs,
                    syncTuning: SyncTuning? = nil,
                    syncStartup: SyncStartup = .automatic,
                    backgroundSync: BackgroundSync? = nil,
                    requiredExistingSchemaVersion: Int? = nil,
                    allowsFileCreation: Bool = true,
                    localHistory: LocalHistoryMode) {
            self.init(
                storage: storage,
                fileURL: fileURL,
                authorizationToken: authorizationToken,
                wssEndpoint: wssEndpoint,
                wssSyncIdentity: wssSyncIdentity,
                isReadOnly: isReadOnly,
                migration: migration,
                syncFilter: syncFilter,
                busyTimeoutMs: busyTimeoutMs,
                syncTuning: syncTuning,
                syncStartup: syncStartup,
                backgroundSync: backgroundSync,
                requiredExistingSchemaVersion: requiredExistingSchemaVersion,
                allowsFileCreation: allowsFileCreation
            )
            self.localHistory = localHistory
            self.localHistoryWasCustomized = true
        }

        internal func cxxConfiguration(isolation: isolated (any Actor)? = #isolation) -> lattice.swift_configuration {
            // Create a scheduler for the current isolation context.
            // This ensures different isolation contexts get different cache keys in C++.
            let currentScheduler = Scheduler(isolation: isolation)
            let path = canonicalPath
            var config: lattice.swift_configuration = .init(
                std.string(path),
                self.wssEndpoint.map { std.string($0.absoluteString) } ?? std.string(),
                authorizationToken.map { std.string($0) } ?? std.string(),
                currentScheduler.scheduler)
            config.set_websocket_sync_identity(std.string(wssSyncIdentity?.absoluteString ?? ""))
            config.set_certificate_pin(std.string(pinnedServerCertificateSHA256 ?? ""))
            config.set_uploads_enabled(uploadsEnabled)
            config.read_only = isReadOnly
            config.background_sync_managed = backgroundSync != nil || backgroundSyncManaged
            config.sync_autostart = syncStartup == .automatic && !config.background_sync_managed
            config.busy_timeout_ms = Int32(busyTimeoutMs)
            if let auditRetention, auditRetention > 0 {
                config.audit_retention_seconds = Int64(auditRetention.rounded(.up))
            }
            let effectiveHistory = self.effectiveLocalHistory
            config.set_local_history_mode(effectiveHistory.cxxModeCode, effectiveHistory.cxxMaxRows)
            // A read-only handle can never advance an upload floor: its slot
            // (if it dials anything) is an observer's by construction.
            config.sync_is_observer = isReadOnly || (syncTuning?.registersAsObserver ?? false)
            config.create_if_missing = allowsFileCreation
            if let t = syncTuning {
                if let v = t.chunkSize { config.set_sync_chunk_size(Int64(v)) }
                if let v = t.maxReconnectAttempts { config.set_sync_max_reconnect_attempts(Int32(v)) }
                if let v = t.baseDelaySeconds { config.set_sync_base_delay_seconds(v) }
                if let v = t.maxDelaySeconds { config.set_sync_max_delay_seconds(v) }
                if let v = t.stableConnectionMs { config.set_sync_stable_connection_ms(Int64(v)) }
                if let v = t.uploadCoalesceMs { config.set_sync_upload_coalesce_ms(Int32(v)) }
                if let v = t.checkpointPassiveIntervalMs { config.set_sync_checkpoint_passive_interval_ms(Int32(v)) }
                if let v = t.checkpointTruncateIntervalMs { config.set_sync_checkpoint_truncate_interval_ms(Int32(v)) }
                if let v = t.useUploadFloor { config.set_sync_use_upload_floor(v) }
            }
            if let syncFilter {
                config.set_sync_filter(_makeCxxSyncFilter(Array(syncFilter.entries)))
            }
            if let ipcTargets, !ipcTargets.isEmpty {
                var targets = lattice.IPCTargetVector()
                for target in ipcTargets {
                    var ipcTarget = lattice.configuration.ipc_target()
                    ipcTarget.channel = std.string(target.channel)
                    if let socketPath = target.socketPath {
                        ipcTarget.socket_path = lattice.string_to_optional(std.string(socketPath))
                    }
                    if let filter = target.syncFilter {
                        ipcTarget.sync_filter = lattice.sync_filter_to_optional(_makeCxxSyncFilter(Array(filter.entries)))
                    }
                    ipcTarget.narrowing_emits_removals = target.narrowingEmitsRemovals
                    targets.push_back(ipcTarget)
                }
                config.set_ipc_targets(targets)
            }
            // Propagate target schema version from migrations so that any new
            // connection (e.g., from attaching()) knows the DB may be at a
            // higher schema version than the default of 1.
            if let migration, let maxVersion = migration.keys.max() {
                config.target_schema_version = Int32(maxVersion)
            }
            if let requiredExistingSchemaVersion {
                // Throwing typed opens validate range before reaching this conversion. Auxiliary
                // internal callers get a rejecting sentinel instead of a trapping Int32 conversion.
                config.required_existing_schema_version = Int32(exactly: requiredExistingSchemaVersion) ?? -1
                config.target_schema_version = config.required_existing_schema_version
            }
            return config
        }
    }
    
    
    
    public nonisolated(unsafe) static var defaultConfiguration: Configuration = .init()
    public let configuration: Configuration
    public let modelTypes: [any Model.Type]
//    private var synchronizer: Synchronizer?
    
    private var isSyncDisabled = false
    internal var logger = Logger.db

    /// Wait for background IVF vector index training to complete.
    /// Training starts automatically on open. Queries work during training
    /// (brute-force fallback), so this is only needed for benchmarks/tests.
    public func waitForVectorIndexTraining() async {
        await Task.detached { [backend] in
            backend.waitForVec0Training()
        }.value
    }

    /// Train IVF vector indexes synchronously. Call after bulk inserts to
    /// activate IVF search. Opens a separate DB connection for training.
    public func trainVectorIndexes() {
        backend.trainUntrainedVec0Tables()
    }

    /// Background task that trains IVF indexes on open. Await this in tests
    /// to ensure IVF is active before measuring performance.
    public internal(set) var vectorIndexTrainingTask: Task<Void, Never>?

    /// The boxed db backend (the single stored db handle), a `CxxBackend` on
    /// every OS. Neutral ORM operations route through it; the paths that drive
    /// the C++ surface directly (observers, nearest queries, attach) use
    /// `cxxLatticeRef` below.
    let backend: any LatticeBackend
    private let transactionStoreState: TransactionFailureScope.StoreState

    /// The underlying C++ `swift_lattice_ref` — a foreign reference on
    /// iOS 16.4+, a copyable value type over the same shared db below the floor.
    var cxxLatticeRef: lattice.swift_lattice_ref {
        backend.asCxxLatticeRef!
    }
    internal var isolation: (any Actor)?
    private let observerActorDelivery: ObserverActorDelivery?
    var _isolation: (any Actor)? { isolation }
    
    /// Resolve the Lattice wrapper for a C++ ref arriving through a trampoline
    /// (observer/sync callbacks, `Model.lattice`). Returns nil when the
    /// instance has been released — late callbacks for a dead Lattice are
    /// dropped by callers, never resurrected. (The old path-based fallback
    /// could hand back a DIFFERENT instance for the same file — the
    /// zero-schema "ghost instance" bug class — and the preconditionFailure
    /// it backstopped crashed the process whenever a trampoline outlived its
    /// Lattice. Both are replaced by nil.)
    internal init?(isolation: isolated (any Actor)? = #isolation,
                   ref: lattice.swift_lattice_ref) {
        let resurrected: Lattice? = Self.cacheLock.withLockUnchecked {
            let key = CacheKey(ref)
            if let entry = Self.cache[key] {
                if let lattice = entry.resurrect() { return lattice }
                Self.cache.removeValue(forKey: key)  // expired entry
            }
            return nil
        }
        guard let resurrected else { return nil }
        self = resurrected
    }

    /// Test seam for resolving a cached `Lattice` directly from a `Sendable`
    /// `LatticeBackend` without crossing the `@testable` module boundary with
    /// an existential-extension C++ foreign-reference optional (Swift 6.3).
    internal static func _cached(backend: any LatticeBackend) -> Lattice? {
        guard let ref = backend.asCxxLatticeRef else { return nil }
        return Lattice(isolation: nil, ref: ref)
    }

    /// Direct construction from an existing backend — bypasses the cache
    /// lookup. Does NOT register in the cache (callers that need trampoline
    /// resolution register explicitly; the resurrect path must not re-enter
    /// the non-recursive cache lock).
    internal init(backend: any LatticeBackend,
                  configuration: Configuration,
                  modelTypes: [any Model.Type],
                  schema: _Schema?,
                  isolation: (any Actor)?,
                  observerActorDelivery: ObserverActorDelivery?,
                  transactionStoreState: TransactionFailureScope.StoreState? = nil) {
        self.backend = backend
        self.transactionStoreState = transactionStoreState
            ?? Self.internTransactionStoreState(for: backend, storage: configuration.storage)
        self.configuration = configuration
        self.modelTypes = modelTypes
        self.schema = schema
        self.isolation = isolation
        self.observerActorDelivery = observerActorDelivery
    }
    
    private static let cacheLock = UnfairLock(initialState: ())

    /// Cache key that uses the underlying impl_ pointer hash for stable identity
    private struct CacheKey: Hashable {
        let implHash: Int64

        init(_ ref: lattice.swift_lattice_ref) {
            self.implHash = ref.hash_value()
        }

        init(_ backend: any LatticeBackend) {
            self.implHash = backend.identityHash
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(implHash)
        }

        static func == (lhs: CacheKey, rhs: CacheKey) -> Bool {
            lhs.implHash == rhs.implHash
        }
    }

    /// Weak-value cache entry: enough to rebuild a Lattice wrapper for
    /// trampolines while the backend is alive, without pinning it. When the
    /// last user-held Lattice copy releases its backend, the C++ impl closes
    /// (sockets, scheduler threads) and the entry expires — the old strong
    /// cache kept every instance alive for the life of the process.
    private final class WeakCacheEntry {
        private final class WeakBackend {
            weak var value: (any LatticeBackend)?
            init(_ value: any LatticeBackend) { self.value = value }
        }
        private var backends: [WeakBackend]
        var backend: (any LatticeBackend)? {
            for candidate in backends.reversed() {
                if let backend = candidate.value { return backend }
            }
            return nil
        }
        var liveBackends: [any LatticeBackend] { backends.compactMap { $0.value } }
        let configuration: Configuration
        let modelTypes: [any Model.Type]
        let schema: _Schema?
        let isolation: (any Actor)?
        let observerActorDelivery: ObserverActorDelivery?
        weak var transactionStoreState: TransactionFailureScope.StoreState?

        init(_ lattice: Lattice) {
            self.backends = [WeakBackend(lattice.backend)]
            self.configuration = lattice.configuration
            self.modelTypes = lattice.modelTypes
            self.schema = lattice.schema
            self.isolation = lattice.isolation
            self.observerActorDelivery = lattice.observerActorDelivery
            self.transactionStoreState = lattice.transactionStoreState
        }

        func preserveBackends(_ previous: [any LatticeBackend]) {
            backends = previous.map(WeakBackend.init) + backends
        }

        func resurrect() -> Lattice? {
            guard let transactionStoreState else { return nil }
            let backend = self.backend ?? transactionStoreState.owner
            return Lattice(backend: backend, configuration: configuration,
                           modelTypes: modelTypes, schema: schema, isolation: isolation,
                           observerActorDelivery: observerActorDelivery,
                           transactionStoreState: transactionStoreState)
        }
    }

    private nonisolated(unsafe) static var cache: [CacheKey: WeakCacheEntry] = [:]

    private final class WeakTransactionStoreState {
        weak var value: TransactionFailureScope.StoreState?
        let identity: TransactionFailureScope.StoreIdentity
        let attachments: TransactionFailureScope.Attachments
        init(_ value: TransactionFailureScope.StoreState) {
            self.value = value
            identity = value.identity
            attachments = value.attachments
        }
    }
    private nonisolated(unsafe) static var transactionStoreStates: [CacheKey: WeakTransactionStoreState] = [:]
    private nonisolated(unsafe) static var transactionStateInsertions = 0

    private static func internTransactionStoreState(for backend: any LatticeBackend,
                                                    storage: Configuration.Storage) -> TransactionFailureScope.StoreState {
        let key = CacheKey(backend)
        // Both weak promotions leave the lock as strong values. Capture and
        // disposal can touch the filesystem/native owner, never under this lock.
        let retained = cacheLock.withLockUnchecked { transactionStoreStates[key]?.value }
        if let retained { return retained }
        let candidate = TransactionFailureScope.StoreState(storage: storage, backend: backend)
        let selection = cacheLock.withLockUnchecked {
            if let current = transactionStoreStates[key]?.value { return (current, [TransactionFailureScope.StoreState]()) }
            let selected: TransactionFailureScope.StoreState
            if let previous = transactionStoreStates[key], previous.identity.mayAlias(candidate.identity) {
                // Managed objects may preserve a cached Core handle after all
                // facades disappear. Keep its cheap attachment metadata. A
                // proven different physical store is a new incarnation; an
                // unknown identity must remain conservative instead.
                if !previous.identity.isKnown || !candidate.identity.isKnown { previous.attachments.retainUnknown() }
                selected = .init(identity: candidate.identity, backend: backend, attachments: previous.attachments)
            } else { selected = candidate }
            transactionStoreStates[key] = WeakTransactionStoreState(selected)
            transactionStateInsertions += 1
            var promoted: [TransactionFailureScope.StoreState] = []
            if transactionStateInsertions == 64 {
                transactionStateInsertions = 0
                var expired: [CacheKey] = []
                for (key, entry) in transactionStoreStates {
                    if let live = entry.value { promoted.append(live) }
                    else if !entry.attachments.mayHaveAttachments { expired.append(key) }
                }
                // Without a live facade/state there is no Swift attachment
                // mutator. Empty metadata is safe to forget, even if a managed
                // object still owns that unattached Core. Retain nonempty or
                // unknown metadata until detach, close, or proven incarnation
                // replacement; it owns no native handles.
                for key in expired { transactionStoreStates.removeValue(forKey: key) }
            }
            return (selected, promoted)
        }
        withExtendedLifetime((candidate, selection.1)) {}
        return selection.0
    }

    private static func retireTransactionStoreState(for backend: any LatticeBackend) {
        // The caller retains the just-closed backend. Entries own only weak
        // states and attachment metadata; removing one cannot release native
        // ownership under the lock.
        _ = cacheLock.withLockUnchecked { transactionStoreStates.removeValue(forKey: CacheKey(backend)) }
    }

    /// Context passed through void* for the row migration C function pointer callback.
    private final class _MigrationCtx: @unchecked Sendable {
        let migration: [Int: Migration]
        let targetVersion: Int
        init(_ m: [Int: Migration], _ v: Int) { migration = m; targetVersion = v }
    }

    private static func configureMigration(
        _ configuration: Configuration, swiftConfig: inout lattice.swift_configuration
    ) {
        if let migration = configuration.migration {
            // Find the target version from migration dict (highest key)
            let targetVersion = migration.keys.max() ?? configuration.requiredExistingSchemaVersion ?? 1

            // Create swift_configuration with row migration callback
            swiftConfig.target_schema_version = Int32(targetVersion)

            // Pre-populate migration schema pairs (no callback needed)
            for (version, migrationDef) in migration {
                for (tableName, schemas) in migrationDef.schemas {
                    swiftConfig.addMigrationSchema(version, std.string(tableName), schemas.from, schemas.to)
                }
            }

            // Set up the row migration callback using C function pointers
            // (same pattern as generic_scheduler — avoids block lifetime issues on Linux)
            let ctx = _MigrationCtx(migration, Int(targetVersion))
            let ctxRaw = Unmanaged.passRetained(ctx).toOpaque()

            swiftConfig.setRowMigrationCallback(ctxRaw, { tableName, rawCtx in
                guard let rawCtx, let tableName else { return }
                let migCtx = Unmanaged<_MigrationCtx>.fromOpaque(rawCtx).takeUnretainedValue()
                let entityName = String(cString: tableName)

                // Read old/new refs from thread-local storage (set by C++ before
                // this callback). `_optRef` normalizes the value-path import
                // (non-optional, empty when absent) to a Swift optional.
                guard let oldRef = _optRef(lattice.migrationGetOldRow()),
                      let newRef = _optRef(lattice.migrationGetNewRow()) else { return }

                // Dispatch to the Migration for the version step the bridge is
                // currently walking — NOT the final target. A v1→v3 walk fires
                // v2 tables' rows first; dispatching those into migration[3]
                // (which has no blocks for them) would preconditionFailure.
                let stepVersion = Int(lattice.migrationGetCurrentVersion())
                if let currentMigration = migCtx.migration[stepVersion] {
                    currentMigration._sendRow(entityName: entityName, oldRef, newRef)
                }
            }, { rawCtx in
                guard let rawCtx else { return }
                Unmanaged<_MigrationCtx>.fromOpaque(rawCtx).release()
            })

        }
    }

    internal init(isolation: isolated (any Actor)? = #isolation,
                  for schema: [any Model.Type],
                  configuration: Configuration = defaultConfiguration,
                  isSynchronizing: Bool,
                  independentConnection: Bool = false) throws {
        if let pin = configuration.pinnedServerCertificateSHA256 {
            guard LatticeTLSPin.isValid(pin), configuration.wssEndpoint?.scheme == "wss" else {
                throw LatticeTLSPin.ConfigurationError.invalidPin
            }
            #if !canImport(Security)
            throw LatticeTLSPin.ConfigurationError.unsupportedPlatform
            #endif
        }
        if let required = configuration.requiredExistingSchemaVersion {
            guard required > 0, Int32(exactly: required) != nil else {
                throw Lattice.Error.databaseError("Required existing schema version must be a positive Int32")
            }
            if let target = configuration.migration?.keys.max(), target != required {
                throw Lattice.Error.databaseError("Required existing schema version conflicts with migration target")
            }
            guard configuration.wssEndpoint == nil, configuration.wssSyncIdentity == nil,
                  configuration.ipcTargets?.isEmpty ?? true,
                  configuration.backgroundSync == nil, !configuration.backgroundSyncManaged,
                  configuration.backgroundSyncLineage == nil else {
                throw Lattice.Error.databaseError("Existing schema handles do not own sync transports or background lifecycle")
            }
        }
        var configuration = configuration
        let ownsBackgroundLifecycle = configuration.backgroundSync != nil ||
            (configuration.backgroundSyncManaged && configuration.backgroundSyncLineage == nil)
        if ownsBackgroundLifecycle && configuration.backgroundSyncLineage == nil {
            configuration.backgroundSyncLineage = BackgroundSyncLineage()
        }
        try configuration.validateBackgroundSyncStore()
        try Self.registerBackgroundTasks(configuration: configuration)
        // Register Swift network factory on first use
        Self.registerNetworkFactoryIfNeeded()

        self.isolation = isolation
        if isolation != nil {
            self.observerActorDelivery = ObserverActorDelivery(isolation: isolation)
        } else {
            self.observerActorDelivery = nil
        }
        self.configuration = configuration

        // Discover all linked types from the provided schema
        let allTypes = Self.discoverAllTypes(from: schema)
        self.modelTypes = allTypes

        // Record the registered model types for polymorphic/virtual queries.
        // Set here (the designated init) so BOTH the array `init(for:)` and the
        // variadic `init<each M>` paths populate it — previously only the
        // variadic path did, leaving virtual queries broken via `init(for:)`.
        self.schema = SchemaCompat(modelTypes: schema)

        // Register all model types in the global registry for VirtualList type resolution
        for type in allTypes {
            ModelTypeRegistry.shared.register(type)
        }

        // Build SchemaVector for C++
        var cxxSchemas = lattice.SchemaVector()
        for modelType in allTypes {
            // Convert Swift constraints to C++ constraints
            var cxxConstraints = lattice.ConstraintVector()
            for constraint in modelType.constraints {
                var cols = lattice.StringVector()
                for col in constraint.columns {
                    cols.push_back(std.string(col))
                }
                let cxxConstraint = lattice.swift_constraint(cols, constraint.allowsUpsert)
                cxxConstraints.push_back(cxxConstraint)
            }

            let entry = lattice.swift_schema_entry(
                std.string(modelType.entityName),
                modelType.cxxPropertyDescriptor(),
                cxxConstraints
            )
            cxxSchemas.push_back(entry)
        }

        var error = lattice.cxx_error()
        let createdRef: lattice.swift_lattice_ref
        // Both construction routes share every Swift configuration and schema
        // step. Only the native connection-cache policy differs.
        var swiftConfig = configuration.cxxConfiguration(isolation: isolation)

        Self.configureMigration(configuration, swiftConfig: &swiftConfig)
        if independentConnection {
            createdRef = lattice.swift_lattice_ref.createUncached(swiftConfig: swiftConfig,
                                                                  schemas: cxxSchemas,
                                                                  error: &error)
        } else {
            createdRef = lattice.swift_lattice_ref.create(swiftConfig: swiftConfig,
                                                          schemas: cxxSchemas,
                                                          error: &error)
        }
        guard error.msg.empty() else {
            throw error
        }
        // The single db-handle construction site: the swift_lattice_ref from
        // `create` (a foreign reference on iOS 16.4+, a copyable value type
        // below the floor) is boxed into the one stored backend.
        self.backend = CxxBackend(createdRef)
        self.transactionStoreState = Self.internTransactionStoreState(for: backend, storage: configuration.storage)
        // Item A §1.7/§3: forward the per-Lattice read-generation tunables to
        // the core pool at open (plain atomic stores). `keeperPoolSize`
        // documents the core pool capacity (no per-instance setter in 1.0);
        // the absolute age cap keeps its core default (§3.2(b)).
        let resultsTuning = configuration.resultsTuning
        self.backend.setReadGenerationTTLMs(Int64((resultsTuning.generationTTLSeconds * 1000).rounded()))
        self.backend.setWALKeeperEvictionThresholdBytes(Int64(resultsTuning.walKeeperEvictionThresholdBytes))
        // Reject lineage conflicts before publishing a trampoline cache entry.
        if let lineage = configuration.backgroundSyncLineage {
            let group = try BackgroundSyncBindings.attachManaged(backend: backend, owner: isolation,
                lineage: lineage, ownsLifecycle: ownsBackgroundLifecycle)
            if let policy = configuration.backgroundSync {
                try BackgroundTaskScheduler.shared.bind(identifier: policy.identifier, binding: group.binding)
            }
        }
        let key = CacheKey(self.backend)
        let entry = WeakCacheEntry(self)
        let retired = Self.cacheLock.withLockUnchecked {
            let previous = Self.cache[key]
            // Native cache hits have separate Swift backends (and query-error handlers). Keep weak
            // candidates for every live facade, so releasing the newest cannot hide a surviving one.
            let live = previous?.liveBackends ?? []
            entry.preserveBackends(live)
            Self.cache[key] = entry
            // Weak loads temporarily retain backends. Neither their final release nor the retired
            // metadata's actor/configuration releases may run under this process-global lock.
            return (previous, live)
        }
        withExtendedLifetime(retired) {}
    }

    // MARK: Async local open

    public enum AsyncLocalOpenError: Swift.Error, Equatable, Sendable {
        /// Transport/background owners must use the synchronous initializer.
        case unsupportedConfiguration
        /// A surviving migration callback was not registered with addSendable.
        case unsafeMigrationCallbacks
    }

    /// Per-call observation of the real ownership-clearing boundary. Tests can
    /// hold this boundary without installing a process-global callback.
    internal enum LocalOpenCleanupEvent: Sendable {
        case willRelease
        case didRelease(temporaryOwnerReleased: Bool)
    }
    @TaskLocal internal static var localOpenCleanupObserver: (@Sendable (LocalOpenCleanupEvent) -> Void)?

    /// A one-shot ownership handoff, not a concurrently accessed handle. Only
    /// run() touches the prepared C++ inputs; after its task is joined, the
    /// destination synchronously borrows the reference, then joins discard().
    /// No partially initialized facade or managed model crosses this boundary.
    private final class LocalOpenWorker: @unchecked Sendable {
        private var configuration: lattice.swift_configuration?
        private var schemas: lattice.SchemaVector?
        private var reference: lattice.swift_lattice_ref?
        private var failure: (any Swift.Error)?
        private let storage: Configuration.Storage
        private let cleanupObserver: (@Sendable (LocalOpenCleanupEvent) -> Void)?
        private(set) var transactionStoreState: TransactionFailureScope.StoreState?

        init(configuration: lattice.swift_configuration, schemas: lattice.SchemaVector, storage: Configuration.Storage,
             cleanupObserver: (@Sendable (LocalOpenCleanupEvent) -> Void)?) {
            self.configuration = configuration
            self.schemas = schemas
            self.storage = storage
            self.cleanupObserver = cleanupObserver
        }

        func run(independentConnection: Bool) {
            defer {
                configuration = nil
                schemas = nil
            }
            var error = lattice.cxx_error()
            let opened: lattice.swift_lattice_ref
            if independentConnection {
                opened = lattice.swift_lattice_ref.createUncached(
                    swiftConfig: configuration!, schemas: schemas!, error: &error)
            } else {
                opened = lattice.swift_lattice_ref.create(
                    swiftConfig: configuration!, schemas: schemas!, error: &error)
            }
            // Inspect/capture the checked error on the same worker as create.
            // Any failed constructor's returned reference is released here.
            if error.msg.empty() {
                reference = opened
                transactionStoreState = Self.captureState(opened, storage: storage)
            } else {
                failure = error
            }
        }

        private static func captureState(_ reference: lattice.swift_lattice_ref, storage: Configuration.Storage) -> TransactionFailureScope.StoreState {
            let backend = CxxBackend(reference)
            return Lattice.internTransactionStoreState(for: backend, storage: storage)
        }

        func withReference<Value>(_ body: (lattice.swift_lattice_ref) throws -> Value) throws -> Value {
            if let failure { throw failure }
            guard let reference else { preconditionFailure("Local open has no joined result") }
            return try body(reference)
        }

        func discard() {
            // Never close(): a cached open may share Core with an older facade.
            // Both native owners remain here until the synchronous adoption
            // frame has ended. Last-reference teardown runs on this joined worker.
            weak var owner = transactionStoreState?.owner
            let hadOwner = owner != nil
            cleanupObserver?(.willRelease)
            reference = nil
            transactionStoreState = nil
            failure = nil
            cleanupObserver?(.didRelease(temporaryOwnerReleased: hadOwner && owner == nil))
        }
    }

    /// Open local storage without blocking the destination actor on Core's
    /// checked open/migration. Schema preparation and the final facade retain
    /// the caller's isolation, including scheduler/cache identity and observers.
    /// The ordinary connection cache remains enabled.
    ///
    /// WSS, IPC and managed background lifecycle configurations are rejected
    /// before opening; no transport setting is silently dropped or deferred.
    /// Core's normal local retention and cross-process notification remain on.
    /// All migration callbacks must use Migration.addSendable. They run inline
    /// on the worker, not on their original actor, and may not escape row models.
    ///
    /// Cancellation joins the synchronous Core operation and worker cleanup
    /// before throwing CancellationError without publishing a facade. It cannot
    /// interrupt Core or undo a migration already committed to disk. Cancellation
    /// observed after the final handoff check follows normal cooperative semantics.
    public static func openLocal(isolation: isolated (any Actor)? = #isolation,
                                 for schema: [any Model.Type],
                                 configuration: Configuration = defaultConfiguration) async throws -> Lattice {
        try await withLocalOpen(isolation: isolation, for: schema, configuration: configuration,
                                independentConnection: false, reuseCachedBackend: false) { $0 }
    }

    /// The local async-open contract above, using a distinct native connection.
    /// Closing this returned handle does not close another same-store handle.
    public static func openLocal(isolation: isolated (any Actor)? = #isolation,
                                 independentFor schema: [any Model.Type],
                                 configuration: Configuration = defaultConfiguration) async throws -> Lattice {
        try await withLocalOpen(isolation: isolation, for: schema, configuration: configuration,
                                independentConnection: true, reuseCachedBackend: false) { $0 }
    }

    /// Open local storage and synchronously accept or reject it on the caller's
    /// actor. A body may publish ownership by retaining or returning the handle.
    /// After the body returns or throws, temporary native ownership is released
    /// on a joined worker; no temporary facade survives in the async frame.
    /// Automatic cleanup never closes another published or same-store handle.
    ///
    /// Scoped adoption reuses an existing same-actor Swift backend when Core
    /// returns its cached connection. A retained handle shares that backend and
    /// the earlier handle's query-error handler. Each same-key scoped open
    /// republishes its own configuration and results tuning, even when the body
    /// throws or otherwise rejects the handle. Calling close() on a retained
    /// handle closes the store for every same-key holder. Ordinary openLocal
    /// keeps a separate facade backend.
    /// The same local-only and Sendable-migration admission rules apply.
    /// Cancellation before adoption joins cleanup and throws; cancellation after
    /// a successful body cannot discard ownership that body has published.
    public static func withLocalOpen<Value>(isolation: isolated (any Actor)? = #isolation,
                                            for schema: [any Model.Type],
                                            configuration: Configuration = defaultConfiguration,
                                            _ body: (Lattice) throws -> Value) async throws -> Value {
        try await withLocalOpen(isolation: isolation, for: schema, configuration: configuration,
                                independentConnection: false, reuseCachedBackend: true, body)
    }

    /// Scoped local open using a distinct native connection. The body and joined
    /// cleanup have the same ownership and actor guarantees as the cached form.
    public static func withLocalOpen<Value>(isolation: isolated (any Actor)? = #isolation,
                                            independentFor schema: [any Model.Type],
                                            configuration: Configuration = defaultConfiguration,
                                            _ body: (Lattice) throws -> Value) async throws -> Value {
        try await withLocalOpen(isolation: isolation, for: schema, configuration: configuration,
                                independentConnection: true, reuseCachedBackend: false, body)
    }

    private static func withLocalOpen<Value>(isolation: isolated (any Actor)?,
                                             for schema: [any Model.Type],
                                             configuration: Configuration,
                                             independentConnection: Bool,
                                             reuseCachedBackend: Bool,
                                             _ body: (Lattice) throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let preparation = LatticePerf.beginSpan("Lattice.openLocal.prepare", scope: .caller)
        defer { preparation.end() }
        // Admission precedes registration, schema callbacks and all native work.
        guard configuration.wssEndpoint == nil, configuration.wssSyncIdentity == nil,
              configuration.pinnedServerCertificateSHA256 == nil,
              configuration.ipcTargets?.isEmpty ?? true,
              configuration.backgroundSync == nil, !configuration.backgroundSyncManaged,
              configuration.backgroundSyncLineage == nil else {
            throw AsyncLocalOpenError.unsupportedConfiguration
        }
        guard configuration.migration?.values.allSatisfy({ $0.supportsAsyncLocalOpen }) ?? true else {
            throw AsyncLocalOpenError.unsafeMigrationCallbacks
        }
        if let required = configuration.requiredExistingSchemaVersion {
            guard required > 0, Int32(exactly: required) != nil else {
                throw Lattice.Error.databaseError("Required existing schema version must be a positive Int32")
            }
            if let target = configuration.migration?.keys.max(), target != required {
                throw Lattice.Error.databaseError("Required existing schema version conflicts with migration target")
            }
        }
        // Keep global factory setup on the destination, as in synchronous init.
        // The local-only guard guarantees no background lifecycle to register.
        Self.registerNetworkFactoryIfNeeded()
        let delivery = isolation != nil ? ObserverActorDelivery(isolation: isolation) : nil
        let allTypes = Self.discoverAllTypes(from: schema)
        for type in allTypes { ModelTypeRegistry.shared.register(type) }
        var swiftConfig = configuration.cxxConfiguration(isolation: isolation)
        Self.configureMigration(configuration, swiftConfig: &swiftConfig)
        let worker = LocalOpenWorker(configuration: swiftConfig, schemas: allTypes.cxxSchema,
                                     storage: configuration.storage, cleanupObserver: localOpenCleanupObserver)
        try Task.checkCancellation()
        // A detached task does not inherit cancellation or the caller executor.
        // Awaiting its nonthrowing value always joins the checked native open.
        let spanHook = LatticePerf.spanHook
        preparation.end()
        await Task.detached(priority: Task.currentPriority) {
            LatticePerf.$spanHook.withValue(spanHook) {
                let opening = LatticePerf.beginSpan("Lattice.openLocal.worker.open", scope: .worker)
                defer { opening.end() }
                worker.run(independentConnection: independentConnection)
            }
        }.value
        let result: Result<Value, any Swift.Error>
        do {
            try Task.checkCancellation()
            let adoption = LatticePerf.beginSpan("Lattice.openLocal.adopt", scope: .caller)
            defer { adoption.end() }
            result = .success(try adoptLocalOpen(isolation: isolation, worker: worker,
                schema: schema, allTypes: allTypes, configuration: configuration,
                delivery: delivery, reuseCachedBackend: reuseCachedBackend, body))
        } catch { result = .failure(error) }
        // No temporary Lattice or copied raw reference crosses this await. The
        // worker holder keeps the final native owner until this joined release,
        // including when adoption throws or the caller has been cancelled.
        await Task.detached(priority: .utility) {
            LatticePerf.$spanHook.withValue(spanHook) {
                let disposal = LatticePerf.beginSpan("Lattice.openLocal.dispose", scope: .worker)
                defer { disposal.end() }
                worker.discard()
            }
        }.value
        // A successful body may already have published the handle. A later
        // cancellation must not destroy that accepted ownership on the caller.
        let returning = LatticePerf.beginSpan("Lattice.openLocal.return", scope: .caller)
        defer { returning.end() }
        return try result.get()
    }

    private static func adoptLocalOpen<Value>(isolation: isolated (any Actor)?, worker: LocalOpenWorker,
                                              schema: [any Model.Type], allTypes: [any Model.Type],
                                              configuration: Configuration, delivery: ObserverActorDelivery?,
                                              reuseCachedBackend: Bool,
                                              _ body: (Lattice) throws -> Value) throws -> Value {
        try worker.withReference { reference in
            let cachedBackend: (any LatticeBackend)? = reuseCachedBackend ? Self.cacheLock.withLockUnchecked {
                guard let entry = Self.cache[CacheKey(reference)], entry.isolation === isolation else { return nil }
                return entry.backend
            } : nil
            let backend = cachedBackend ?? CxxBackend(reference)
            let store = Lattice(backend: backend, configuration: configuration,
                                modelTypes: allTypes, schema: SchemaCompat(modelTypes: schema),
                                isolation: isolation, observerActorDelivery: delivery,
                                transactionStoreState: worker.transactionStoreState)
            let tuning = configuration.resultsTuning
            backend.setReadGenerationTTLMs(Int64((tuning.generationTTLSeconds * 1000).rounded()))
            backend.setWALKeeperEvictionThresholdBytes(Int64(tuning.walKeeperEvictionThresholdBytes))
            let key = CacheKey(backend)
            let entry = WeakCacheEntry(store)
            let retired = Self.cacheLock.withLockUnchecked {
                let previous = Self.cache[key]
                let live = previous?.liveBackends ?? []
                entry.preserveBackends(live.filter { $0 !== backend })
                Self.cache[key] = entry
                return (previous, live)
            }
            withExtendedLifetime(retired) {}
            return try body(store)
        }
    }

    // MARK: Public Inits
    public init(isolation: isolated (any Actor)? = #isolation,
                for schema: [any Model.Type],
                configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: schema, configuration: configuration, isSynchronizing: false)
    }

    /// Open a distinct connection without joining the path/scheduler cache.
    /// Storage identity, schema, migrations and configuration are preserved;
    /// independence applies to the connection, not to the stored data.
    /// Closing this handle does not close another handle opened with the same
    /// configuration. Native open failures are thrown through the checked route.
    ///
    /// The handle keeps the caller's isolation. Set `isReadOnly` and other
    /// configuration policies explicitly; independence does not change them.
    public init(isolation: isolated (any Actor)? = #isolation,
                independentFor schema: [any Model.Type],
                configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: schema, configuration: configuration,
                      isSynchronizing: false, independentConnection: true)
    }

    internal var schema: _Schema?
    /// The schema as it was BEFORE any attach — detach rebuilds from this,
    /// preserving the original (possibly pack-based) schema semantics.
    internal var baseSchema: _Schema?
    /// (canonical attached path, schema) per attachment. Keyed by PATH to
    /// mirror the C++ side's path-keyed attachment table: any handle over the
    /// same database — including one reopened later — can detach it, and a
    /// repeat attach cannot double-book.
    internal var attachedSchemas: [(String, any _Schema)] = []

//    /// Initialize Lattice with model types.
//    ///
//    /// - Parameters:
//    ///   - modelTypes: The model types to register
//    ///   - configuration: Database configuration
//    public init<each M: Model>(isolation: isolated (any Actor)? = #isolation,
//                               _ modelTypes: repeat (each M).Type,
//                               configuration: Configuration = defaultConfiguration,
//                               migration: [Int: Migration]? = nil) throws {
//        var types = [any Model.Type]()
//        for type in repeat each modelTypes {
//            types.append(type)
//        }
//        try self.init(for: types, configuration: configuration, migration: migration)
//    }

    /// Initialize Lattice with model types.
    ///
    /// To transform data across schema versions, pass a versioned
    /// `[Int: Migration]` dictionary via `Configuration.migration` — the wired
    /// 1.0 migration path. (A block-based open receiving a `MigrationContext`
    /// — `enumerateObjects`/`setValue` over `(rowId, [String: ColumnValue])`
    /// rows — rides the 1.1 unified-open work; see that type's docs.)
    ///
    /// - Parameters:
    ///   - isolation: The actor isolation the handle is confined to
    ///     (defaults to the caller's isolation)
    ///   - modelTypes: The model types to register
    ///   - configuration: Database configuration (including any migrations)
    // Variadic (parameter-pack) convenience init — iOS 17+ (variadic generics).
    // For unbounded arity on iOS 17+. iOS 15 uses the fixed-arity overloads below
    // or `init(for: [any Model.Type])`.
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    public init<each M: Model>(isolation: isolated (any Actor)? = #isolation,
                               _ modelTypes: repeat (each M).Type,
                               configuration: Configuration = defaultConfiguration) throws {
        var types = [any Model.Type]()
        for type in repeat each modelTypes {
            types.append(type)
        }
        try self.init(isolation: isolation, for: types, configuration: configuration)
        // schema is already set by the designated init (as a SchemaCompat).
    }

    // Fixed-arity convenience inits (no parameter packs) — available on all
    // deployment targets. They forward to `init(for:)`; for more types than
    // these cover, use `init(for: [any Model.Type])`.
    public init<A: Model>(isolation: isolated (any Actor)? = #isolation, _ a: A.Type, configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [a], configuration: configuration)
    }
    public init<A: Model, B: Model>(isolation: isolated (any Actor)? = #isolation, _ a: A.Type, _ b: B.Type, configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [a, b], configuration: configuration)
    }
    public init<A: Model, B: Model, C: Model>(isolation: isolated (any Actor)? = #isolation, _ a: A.Type, _ b: B.Type, _ c: C.Type, configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [a, b, c], configuration: configuration)
    }
    public init<A: Model, B: Model, C: Model, D: Model>(isolation: isolated (any Actor)? = #isolation, _ a: A.Type, _ b: B.Type, _ c: C.Type, _ d: D.Type, configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [a, b, c, d], configuration: configuration)
    }
    public init<A: Model, B: Model, C: Model, D: Model, E: Model>(isolation: isolated (any Actor)? = #isolation, _ a: A.Type, _ b: B.Type, _ c: C.Type, _ d: D.Type, _ e: E.Type, configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [a, b, c, d, e], configuration: configuration)
    }
    public init<A: Model, B: Model, C: Model, D: Model, E: Model, F: Model>(isolation: isolated (any Actor)? = #isolation, _ a: A.Type, _ b: B.Type, _ c: C.Type, _ d: D.Type, _ e: E.Type, _ f: F.Type, configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [a, b, c, d, e, f], configuration: configuration)
    }

    /// Open with no model types (e.g. a SwiftUI environment placeholder). This
    /// non-variadic overload is available on ALL deployment targets — without it,
    /// the zero-argument `Lattice(configuration:)` call binds to the variadic
    /// `init<each M>` (empty pack), which is iOS 17+ (parameter packs).
    public init(isolation: isolated (any Actor)? = #isolation,
                configuration: Configuration = defaultConfiguration) throws {
        try self.init(isolation: isolation, for: [], configuration: configuration)
    }

    enum Error: Swift.Error {
        case databaseError(String)
    }
    
    public static func delete(for configuration: Configuration = defaultConfiguration) throws {
        try _delete(for: configuration, closeBackend: { $0.close() })
    }

    /// Internal close seam keeps deletion ordering testable without a mock
    /// backend or relying on a native callback to hit a thread-join race.
    /// This does not serialize concurrent opening/deleting of the same path.
    internal static func _delete(for configuration: Configuration,
                                 closeBackend: (any LatticeBackend) -> Void) throws {
        let latticeSHMURL: URL
        let latticeWALURL: URL

        guard case .file(let fileURL) = configuration.storage else {
            throw Error.databaseError("Cannot delete in-memory database")
        }

        // Explicitly close all SQLite connections for this path before unlinking
        // files. The C++ close() shuts down the read/write connections, cross-
        // process notifier, and synchronizer. Without this, SQLite warns
        // "vnode unlinked while in use" because the connection still has the
        // file mmap'd.
        let filePath = fileURL.path
        // Item A §4.6: generations/coordinators ride the same close — tear
        // down every same-path coordinator before the backends close.
        GenerationCoordinatorRegistry.evictAll(path: filePath)
        let retired = cacheLock.withLockUnchecked {
            let matching = cache.filter { $0.value.configuration.fileURL.path == filePath }
            // Retain both metadata and live backends before removing entries.
            // Neither native close nor a final metadata release may run under
            // this process-global lock: callbacks can need the cache again.
            let retained = matching.values.map { (entry: $0, backend: $0.backend) }
            for key in matching.keys { cache.removeValue(forKey: key) }
            return retained
        }
        withExtendedLifetime(retired) {
            for item in retired {
                if let backend = item.backend {
                    let identityHash = backend.identityHash
                    BackgroundSyncBindings.invalidate(identity: identityHash)
                    closeBackend(backend)
                    retireTransactionStoreState(for: backend)
                    // A read can remint this identity after the path-wide
                    // eviction but before native close finishes.
                    GenerationCoordinatorRegistry.evict(identityHash: identityHash)
                }
            }
        }

        latticeSHMURL = fileURL.deletingPathExtension().appendingPathExtension("sqlite-shm")
        latticeWALURL = fileURL.deletingPathExtension().appendingPathExtension("sqlite-wal")
        try FileManager.default.removeItem(at: fileURL)
        // SQLite can unlink WAL/SHM when the last connection closes. Their
        // absence is already clean; preserve every other removal failure.
        for sidecar in [latticeSHMURL, latticeWALURL] {
            do { try FileManager.default.removeItem(at: sidecar) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
        }
    }

    /// Recursively discover all Model types linked from the given schema.
    ///
    /// Explicit registrations win: a transitively-discovered type whose
    /// entityName is already covered is skipped. Versioned snapshot models
    /// (e.g. `V1.Foo`) share entityNames with their current classes, and a
    /// snapshot's link property can resolve to the CURRENT class — without
    /// the entityName guard that pulls the current schema into a lattice
    /// that explicitly registered the snapshot, leaving two competing
    /// schemas for one table (wrong unique indexes, upsert prepare errors).
    private static func discoverAllTypes(from initialSchema: [any Model.Type]) -> [any Model.Type] {
        var discoveredTypes = Set<ObjectIdentifier>()
        var coveredEntityNames = Set<String>()
        var completeSchema: [any Model.Type] = []
        var typesToProcess: [any Model.Type] = []

        func enqueueLinkedTypes(of type: any Model.Type) {
            for (_, propertyType) in type.properties {
                if let linkPropertyType = propertyType as? any LinkProperty.Type {
                    typesToProcess.append(linkPropertyType.modelType)
                }
            }
        }

        // Explicit registrations first — they own their entityNames.
        for type in initialSchema {
            let typeId = ObjectIdentifier(type)
            guard !discoveredTypes.contains(typeId) else { continue }
            discoveredTypes.insert(typeId)
            coveredEntityNames.insert(type.entityName)
            completeSchema.append(type)
        }
        for type in completeSchema {
            enqueueLinkedTypes(of: type)
        }

        // Transitive discovery: skip any type whose table is already covered.
        // Versioned snapshot models (e.g. `V1.Foo`) share entityNames with
        // their current classes, and a snapshot's link property can resolve
        // to the CURRENT class — without this guard that pulls the current
        // schema into a lattice that explicitly registered the snapshot,
        // leaving two competing schemas for one table (wrong unique indexes,
        // upsert prepare failures).
        while !typesToProcess.isEmpty {
            let currentType = typesToProcess.removeFirst()
            let typeId = ObjectIdentifier(currentType)
            guard !discoveredTypes.contains(typeId),
                  !coveredEntityNames.contains(currentType.entityName) else { continue }
            discoveredTypes.insert(typeId)
            coveredEntityNames.insert(currentType.entityName)
            completeSchema.append(currentType)
            enqueueLinkedTypes(of: currentType)
        }

        return completeSchema
    }
    
    // MARK: Add

    /// Item A §1.3 Layer 1 (Commit 1): every Swift write path bumps the
    /// generation coordinator's epoch directly, synchronously, AFTER the
    /// backend write returns — same-handle read-your-writes with zero core
    /// dependency (§1.3 Layer 1). The bump fans out to every same-path
    /// coordinator in this process, walking attach links. Cross-handle
    /// writers that never pass through these Swift paths (sync-applied
    /// chunks, second handles) are covered by Layer 2 — the synchronous
    /// core invalidation hook (§2.3), delivered inline on the writer's
    /// thread and fanned per path across core instances (see
    /// GenerationCoordinator). The Layer-1 bump therefore double-bumps with
    /// the hook for local writes, which is harmless (minting is per access,
    /// not per bump) and keeps RYW exact even where a storage's hook
    /// delivery is conditional.
    internal func _noteWrite(tables: [String]?) {
        GenerationCoordinatorRegistry.noteWrite(path: backend.path, tables: tables)
    }

    /// Inserts an unmanaged object.
    /// - Throws: `LatticeError.alreadyManaged` if the object is already
    ///   managed by a Lattice; `LatticeError.addFailed` if the backend
    ///   rejects the insert (constraint violation, closed handle, I/O).
    public func add<T: Model>(_ object: borrowing T) throws {
        guard !object.isManaged else {
            throw LatticeError.alreadyManaged
        }
        try backend.add(object._dynamicObject._ref)
        _noteWrite(tables: [T.entityName])
        // Register for cross-instance observation now that the object has a primaryKey
        object._registerIfNeeded()
    }

    /// Inserts an unmanaged object, preserving the given globalId.
    /// - Throws: `LatticeError.alreadyManaged` if the object is already
    ///   managed by a Lattice; `LatticeError.addFailed` if the backend rejects
    ///   the insert (for example, a duplicate identity, constraint, or I/O failure).
    ///   Inside `withTransaction`, a thrown insert failure rolls back the transaction.
    public func add<T: Model>(_ object: borrowing T, preservingGlobalId globalId: UUID) throws {
        guard !object.isManaged else {
            throw LatticeError.alreadyManaged
        }
        try backend.addPreservingGlobalId(object._dynamicObject._ref, globalId: globalId)
        _noteWrite(tables: [T.entityName])
        object._registerIfNeeded()
    }

    /// Bulk-inserts unmanaged objects.
    /// - Throws: `LatticeError.alreadyManaged` if any element is already
    ///   managed by a Lattice (checked up front — nothing is inserted). The
    ///   backend bridge exposes no failure signal for the bulk path today;
    ///   the `throws` is for contract stability.
    public func add<S: Sequence>(contentsOf newElements: S) throws where S.Element: Model {
        let refs = try newElements.map { element -> any ObjectBackend in
            guard !element.isManaged else {
                throw LatticeError.alreadyManaged
            }
            return element._dynamicObject._ref
        }
        try backend.addBulk(refs)
        _noteWrite(tables: [S.Element.entityName])
    }

    // MARK: Add/Delete for VirtualModel (existential)

    /// Inserts an unmanaged virtual-model object.
    /// - Throws: `LatticeError.alreadyManaged` / `LatticeError.addFailed`
    ///   (same contract as `add(_:)`). A `VirtualModel` that does not also
    ///   conform to `Model` is a programmer error and still traps.
    public func add(_ object: any VirtualModel) throws {
        guard let model = object as? any Model else {
            fatalError("VirtualModel type must also conform to Model")
        }
        guard !model.isManaged else { throw LatticeError.alreadyManaged }
        try backend.add(model._dynamicObject._ref)
        _noteWrite(tables: [type(of: model).entityName])
        model._registerIfNeeded()
    }

    @discardableResult public func delete(_ object: any VirtualModel) -> Bool {
        guard let model = object as? any Model else {
            fatalError("VirtualModel type must also conform to Model")
        }
        let removed = backend.remove(model._dynamicObject._ref)
        if removed { _noteWrite(tables: [type(of: model).entityName]) }
        return removed
    }

    func beginObserving<T: Model>(_ object: T) {
    }
    func finishObserving<T: Model>(_ object: T) {
    }
    
    public func object<T>(isolation: isolated (any Actor)? = #isolation,
                          _ type: T.Type = T.self, primaryKey: Int64) -> T? where T: Model {
        // §4.1 in-txn carve-out: the live pk read routes through the core's
        // read connection on file stores, which cannot see this thread's
        // open transaction — serve through the writer connection instead
        // (see InTransactionReads.swift).
        if Self._threadHoldsExplicitTransaction(identityHash: backend.identityHash) {
            return _writerTransactionRows(table: type.entityName,
                                          where: "id = \(primaryKey)",
                                          orderBy: nil, limit: 1, offset: nil,
                                          groupBy: nil, distinctBy: nil)
                .first.map { T(dynamicObject: $0) }
        }
        return backend.object(primaryKey: primaryKey, table: type.entityName).map { T(dynamicObject: $0) }
    }
    
    public func object<T>(_ type: T.Type = T.self, globalId: UUID) -> T? where T: Model {
        return backend.objectByGlobalId(globalId.uuidString.lowercased(), table: type.entityName).map { T(dynamicObject: $0) }
    }
    
    public func objects<T>(_ type: T.Type = T.self) -> TableResults<T> where T: Model {
        TableResults(self)
    }
    
    // MARK: Delete
    @discardableResult public func delete<T: Model>(_ object: consuming T) -> Bool {
//        defer { object._dynamicObject = T.defaultCxxLatticeObject }
//        var dynamicObject = consume object._dynamicObject
        let removed = backend.remove(object._dynamicObject._ref)
        if removed { _noteWrite(tables: [T.entityName]) }
        return removed
    }

    @discardableResult public func delete<T: Model>(_ modelType: T.Type = T.self,
                                                    where: ((Query<T>) -> Query<Bool>)? = nil) -> Bool {
        let rendered = `where`.map { $0(Query<T>())._parameterizedPredicate() }
        let deleted = backend.deleteWhere(table: T.entityName, where: rendered?.sql,
                                          params: rendered?.params ?? [])
        if deleted { _noteWrite(tables: [T.entityName]) }
        return deleted
    }
    
    public func deleteHistory() {
        delete(AuditLog.self)
    }

    // MARK: Maintenance

    /// Slot-aware compaction: deletes only entries all NON-observer synchronizers
    /// have confirmed (their upload floor). Safe during active sync. Returns
    /// entries deleted, or -1 when the store has no writer slots — which is
    /// every store that never dialed a sync endpoint: this method then deletes
    /// NOTHING. For those, use ``pruneHistory(olderThan:)`` or set
    /// ``Configuration/auditRetention`` and let the store prune itself.
    /// - Parameter staleThresholdSeconds: If > 0, evict slots inactive for this long.
    @discardableResult
    public func compactHistory(staleThresholdSeconds: Int64 = 0) -> Int64 {
        backend.safeCompactAuditLog(staleThresholdSeconds: staleThresholdSeconds)
    }

    /// Cursor-safe, age-based history prune — the tear-out for a store WITHOUT
    /// sync partners, and an additional bound for one with them.
    ///
    /// Deletes audit entries that existed at least `retention` ago, judged by
    /// recorded insertion-time watermarks (not the row's own `timestamp`, which
    /// an applied remote row carries from its origin), capped by the floor of
    /// non-observer replication slots. Never renumbers ids, so every other
    /// process's live change feed keeps working. The first prune lands one
    /// window after sampling began (``recordAuditWatermark()`` or a previous
    /// call records a sample; the automatic thread armed by
    /// ``Configuration/auditRetention`` does this for you).
    /// - Returns: entries removed (0 when nothing is provably dead yet).
    @discardableResult
    public func pruneHistory(olderThan retention: TimeInterval) -> Int64 {
        let removed = backend.pruneAuditLog(retentionSeconds: Int64(retention.rounded(.up)))
        // The delete happened in core, below this handle's write funnel: tell
        // the live-results layer the table moved (what `delete(AuditLog.self)`
        // does on its own path), or a memory-family store keeps serving the
        // pre-prune count from its generation cache.
        if removed > 0 { _noteWrite(tables: [AuditLog.entityName]) }
        return removed
    }

    /// Record a (now, MAX(id)) watermark for ``pruneHistory(olderThan:)``.
    public func recordAuditWatermark() {
        backend.recordAuditWatermark()
    }

    /// Backdate every recorded audit watermark by `seconds`. Test-only (the
    /// ``backdateReplicationSlots(seconds:)`` counterpart): makes "a retention
    /// window elapsed" deterministic without wall-clock sleeps.
    public func backdateAuditWatermarks(seconds: Int64) {
        backend.backdateAuditWatermarks(seconds: seconds)
    }

    /// Flag one of this database's OWN replication slots as an observer (a
    /// read-only dial whose floor never advances; excluded from compaction
    /// bounds). ``Configuration/SyncTuning/registersAsObserver`` sets it at
    /// registration; this is for a connection whose scope is learned later.
    public func setReplicationSlotObserver(syncId: String, isObserver: Bool) {
        backend.setReplicationSlotObserver(syncId: syncId, isObserver: isObserver)
    }

    /// Backdate all replication slots' last_active_at by the given number of seconds.
    /// Test-only: enables deterministic stale-slot eviction without wall-clock sleeps.
    public func backdateReplicationSlots(seconds: Int64) {
        backend.backdateReplicationSlots(seconds: seconds)
    }

    /// Nuclear compaction: deletes ALL history, regenerates snapshots (model
    /// rows AND link/list rows, since 1.8), resets slots. Active synchronizers
    /// will re-sync all data. The AuditLog id sequence is KEPT: regenerated
    /// rows take ids above the old maximum, so other processes' change feeds
    /// and the relay's push cursors keep delivering (ids used to restart at 1,
    /// which left every sibling silent until it reopened).
    /// - Returns: Number of snapshot entries created.
    @discardableResult
    public func forceCompactHistory() -> Int64 {
        backend.forceCompactAuditLog()
    }

    /// Repair audit rows whose timestamp was written as TEXT into the REAL
    /// `timestamp` column by a pre-1.3.0 remote-apply path — such rows are
    /// invisible to every date-based query and to age-based maintenance.
    /// Idempotent; safe to call at startup.
    /// - Returns: rows normalized.
    @discardableResult
    public func normalizeAuditTimestamps() -> Int64 {
        backend.normalizeAuditTimestamps()
    }

    /// Flushes WAL contents to the main database file and truncates the WAL.
    /// Called automatically on deinitialization but can be invoked explicitly
    /// to ensure durability or reduce WAL file size. Returns what actually
    /// happened — a TRUNCATE checkpoint silently loses to a concurrent reader,
    /// and an ignored outcome is how multi-GB WAL files accumulate.
    ///
    /// - Warning: TRUNCATE waits out readers up to the connection's FULL busy
    ///   timeout (30s) while holding the writer gate. Teardown-only; from
    ///   maintenance paths between write batches use ``checkpointBounded(busyBudgetMs:)``.
    @discardableResult
    public func checkpoint() -> CheckpointResult {
        backend.checkpoint()
    }

    /// Bounded WAL checkpoint — safe to call between write batches in
    /// long-running maintenance (embedding sweeps, repair): TRUNCATE with a
    /// small busy budget (fails fast instead of stalling every writer when a
    /// reader holds the WAL), falling back to PASSIVE + a read-generation
    /// advance request so the NEXT truncate can land behind re-pinned
    /// readers. Keeps the WAL bounded under sustained writes — the unbounded
    /// growth path behind the Aug 2026 11GB-WAL incident.
    /// - Returns: frames checkpointed this call (-1 when nothing could run).
    @discardableResult
    public func checkpointBounded(busyBudgetMs: Int64 = 250) -> Int64 {
        backend.checkpointBounded(busyBudgetMs: busyBudgetMs)
    }

    /// Incremental query-planner statistics refresh (`PRAGMA optimize`).
    /// Cheap — only re-analyzes tables with missing or stale stats. Long-lived
    /// processes should call this from maintenance paths; the automatic
    /// close-time refresh never runs when the process is killed.
    public func optimize() {
        backend.optimize()
    }

    /// Drop and rebuild the vec0 index, purging orphan entries that bloat chunk storage.
    @discardableResult
    public func _vacuumVec0<T: Model, V>(_ model: T, for keyPath: KeyPath<T, V>) -> Int64 {
        let tableName = T.entityName
        let t = T.init(isolation: #isolation)
        _ = t[keyPath: keyPath]
        let column = t._lastKeyPathUsed
        return backend.vacuumVec0(table: tableName, column: column ?? "")
    }

    /// Rebuilds the database file's live pages (`VACUUM`). Temporarily closes
    /// this handle's read connections. Returns false when VACUUM failed (the
    /// message is in ``lastQueryError()``) — it never throws, and it used to
    /// report nothing either way.
    ///
    /// - Important: In WAL mode the rebuilt image lands in the WAL; the main
    ///   file only shrinks at the NEXT checkpoint. To get disk space back use
    ///   ``reclaimSpace(maxPasses:)``, which orders the two steps. Another
    ///   connection's open WRITE transaction makes VACUUM fail (busy);
    ///   readers do not block it.
    @discardableResult
    public func vacuum() -> Bool {
        backend.vacuum()
    }

    /// Give the disk space back: release this handle's readers, `VACUUM`,
    /// TRUNCATE-checkpoint, reopen — the order WAL mode needs for the main
    /// file to actually shrink (a checkpoint-then-vacuum sequence leaves it at
    /// its peak). A second pass runs only when the checkpoint lost to a
    /// concurrent reader. Returns page counts before/after so the caller can
    /// see whether it worked instead of inferring from file sizes.
    public func reclaimSpace(maxPasses: Int = 2) -> ReclaimResult {
        backend.reclaimSpace(maxPasses: maxPasses)
    }

    /// Whether the sync WebSocket connection is currently active.
    public var isSyncConnected: Bool {
        backend.isSyncConnected()
    }

    /// Start/resume configured WSS without replacing this handle or its local rows.
    /// Already-open/connecting transport is left alone. Endpoint/token come from
    /// the original configuration; a different delivery scope needs a new handle.
    public func connectSync() throws {
        guard let lifecycle = backend as? any SyncLifecycleBackend else {
            throw Lattice.Error.databaseError("Sync lifecycle is unsupported by this backend")
        }
        try lifecycle.connectSync()
        if backend.isSyncAgent() { resumeGenerations() }
    }

    /// Pause WSS and its pending retries, retaining local storage and ownership.
    /// This is not a suspension boundary: use close() to release database locks.
    public func disconnectSync() throws {
        guard let lifecycle = backend as? any SyncLifecycleBackend else {
            throw Lattice.Error.databaseError("Sync lifecycle is unsupported by this backend")
        }
        try lifecycle.disconnectSync()
    }

    /// Replace only the transport attempt on this same database handle.
    public func reconnectSync() throws {
        guard let lifecycle = backend as? any SyncLifecycleBackend else {
            throw Lattice.Error.databaseError("Sync lifecycle is unsupported by this backend")
        }
        try lifecycle.reconnectSync()
        if backend.isSyncAgent() { resumeGenerations() }
    }

    /// Explicitly close all database connections and tear down the synchronizer.
    /// If a sibling instance exists for the same database, it will inherit sync responsibility.
    public func close() {
        _close(closeBackend: { $0.close() })
    }

    /// Internal seam for the eviction-to-native-close interleaving, matching
    /// the deletion seam without adding a production callback or lock.
    internal func _close(closeBackend: (any LatticeBackend) -> Void) {
        BackgroundSyncBindings.invalidate(identity: backend.identityHash)
        // Retire trampoline lookup before native close. Release the entry outside the cache lock:
        // configuration closures or actor teardown can reenter Lattice during their final release.
        let retired = Self.cacheLock.withLockUnchecked {
            Self.cache.removeValue(forKey: CacheKey(backend))
        }
        defer { withExtendedLifetime(retired) {} }
        // Item A §4.6: tear down this identity's generation coordinator
        // (invalidation hook, keeper holds, shape caches) before the backend
        // closes — the core close additionally retires its whole read pool
        // ahead of connection teardown; a reopened database mints a new
        // identityHash and a fresh coordinator.
        let identityHash = backend.identityHash
        GenerationCoordinatorRegistry.evict(identityHash: identityHash)
        closeBackend(backend)
        Self.retireTransactionStoreState(for: backend)
        // Readers may have recreated a coordinator while native close was
        // still pending. Facades reacquire their coordinator on every access;
        // remove this last pre-close cache before close() returns.
        GenerationCoordinatorRegistry.evict(identityHash: identityHash)
    }

    /// Owner-lineage retirement closes derived identities without recursively
    /// invalidating the owner again. No cache lock crosses native teardown.
    internal static func _closeBackgroundMember(backend: any LatticeBackend) {
        let retired = cacheLock.withLockUnchecked {
            cache.removeValue(forKey: CacheKey(backend))
        }
        defer { withExtendedLifetime(retired) {} }
        let identity = backend.identityHash
        GenerationCoordinatorRegistry.evict(identityHash: identity)
        backend.close()
        retireTransactionStoreState(for: backend)
        GenerationCoordinatorRegistry.evict(identityHash: identity)
    }

    /// Retire every open read generation now (item A §3.6): force-COMMIT
    /// keeper transactions, return pooled connections. Facades re-pin lazily
    /// at the next access; caches keyed by epoch survive if no invalidation
    /// arrived meanwhile.
    ///
    /// Called automatically on app backgrounding where UIKit is available
    /// (`UIApplication.willResignActiveNotification` /
    /// `protectedDataWillBecomeUnavailableNotification`). REQUIRED manually
    /// from app extensions and non-UIKit hosts that share an app-group
    /// container — a suspended process holding WAL read-marks in a shared
    /// container is terminated with `0xdead10cc`. SwiftUI hosts where the
    /// UIKit notifications do not fire should call this from a `ScenePhase`
    /// hook: `.onChange(of: scenePhase) { if $0 == .background {
    /// lattice.retireAllGenerations() } }`.
    public func retireAllGenerations() {
        // Never MINT a coordinator here (retiring must not pin): drop the
        // coordinator's holds when one exists, then force-retire everything
        // this instance still holds core-side.
        //
        // Item A §3.6: retiring LATCHES keeper suppression — retire-all is
        // not a one-shot pass. Any access that races the retire (a stale
        // fill re-resolving) or lands after it (URLSession callbacks,
        // BGTask wrap-up while the app finishes background execution) would
        // otherwise re-pin a fresh keeper that nothing retires again, and
        // the process would suspend holding WAL read-marks — the exact
        // 0xdead10cc state §3.6 forbids. While latched, accesses serve
        // unpinned tolerant (live) reads. The latch clears automatically on
        // `didBecomeActive`/`protectedDataDidBecomeAvailable` where UIKit
        // is available; manual-contract hosts (extensions, non-UIKit
        // daemons) call `resumeGenerations()` after resuming.
        GenerationCoordinatorRegistry.existingCoordinator(identityHash: backend.identityHash)?
            .retireAllGenerations()
        backend.retireAllReadGenerations()
    }

    /// Clear the keeper-suppression latch installed by
    /// `retireAllGenerations()` (item A §3.6). Re-pin stays lazy: the next
    /// live-Results access mints a fresh generation; nothing is pinned here.
    /// Called automatically on `UIApplication.didBecomeActiveNotification` /
    /// `protectedDataDidBecomeAvailableNotification` where UIKit is
    /// available; REQUIRED manually (paired with `retireAllGenerations()`)
    /// from app extensions and non-UIKit hosts.
    public func resumeGenerations() {
        GenerationCoordinatorRegistry.existingCoordinator(identityHash: backend.identityHash)?
            .resumeGenerations()
    }

    // MARK: Sync Progress

    /// Aggregated sync progress across all synchronizers (WSS + IPC).
    public struct SyncProgress: Sendable {
        public let pendingUpload: Int
        public let totalUpload: Int
        public let acked: Int
        public let received: Int
        /// Which sync channel this update belongs to (e.g. "wss:…" or
        /// "ipc:engram-sync"). Multiple synchronizers on one database
        /// multiplex through one stream — without the label, interleaved
        /// counters from different channels are undiagnosable (the Aug 2026
        /// audit-explosion incident's daemon log was exactly this). Empty on
        /// the cross-process derived path, which aggregates all channels.
        public let syncId: String
        public var uploadFraction: Double { totalUpload > 0 ? Double(acked) / Double(totalUpload) : 1.0 }
        public var isUploading: Bool { pendingUpload > 0 }

        package init(pendingUpload: Int, totalUpload: Int, acked: Int, received: Int,
                     syncId: String = "") {
            self.pendingUpload = pendingUpload
            self.totalUpload = totalUpload
            self.acked = acked
            self.received = received
            self.syncId = syncId
        }
    }

    /// Entries in the sync set not yet synchronized across every registered
    /// sync channel — the same number `syncProgressStream` reports as
    /// pending. 0 means fully relayed/acknowledged.
    public var pendingSyncEntryCount: Int {
        Int(backend.pendingSyncEntryCount())
    }

    /// Register a callback for sync errors (connection failures, protocol errors, etc.).
    public func onSyncError(_ handler: @escaping @Sendable (String) -> Void) {
        backend.setOnSyncError(handler)
    }

    /// Register a callback for query failures. The C++ query surface is
    /// sealed — C++ exceptions cannot cross the Swift interop boundary, so a
    /// failed query (e.g. transient SQLITE_NOMEM under system memory
    /// pressure) returns EMPTY results instead of throwing, and reports the
    /// reason here. Fired synchronously on the querying thread, right after
    /// the failed call.
    public func onQueryError(_ handler: @escaping @Sendable (String) -> Void) {
        backend.setOnQueryError(handler)
    }

    /// The last sealed-query failure on the CURRENT THREAD, or nil if the
    /// most recent query call succeeded. Pull-style twin of
    /// ``onQueryError(_:)`` — check immediately after a suspicious empty
    /// result, on the same thread that ran the query.
    public func lastQueryError() -> String? {
        backend.lastQueryError()
    }

    /// Read the store's actual persisted schema version on the current read/transaction
    /// route, independent of this handle's configured migration target. This scalar
    /// query does not migrate or write the store. Missing, malformed, nonpositive,
    /// out-of-range (greater than Int32.max), closed-store, and query failures throw.
    public func storedSchemaVersion() throws -> Int {
        guard let reader = backend as? any StoredSchemaVersionBackend else {
            throw Lattice.Error.databaseError("Stored schema version is unsupported by this backend")
        }
        return try reader.storedSchemaVersion()
    }

    /// Register a callback for sync connection state changes.
    public func onSyncStateChange(_ handler: @escaping @Sendable (Bool) -> Void) {
        backend.setOnSyncStateChange(handler)
    }

    /// The canonical sync-progress API (1.0): an AsyncStream of progress
    /// updates, yielded from the synchronizer's background thread.
    /// Termination: when the consumer cancels iteration, the underlying
    /// handler is cleared (releasing the C++ handler context). Single-slot
    /// underneath (both branches): a second concurrent stream on the same
    /// lattice replaces the first's handler; the replaced stream's later
    /// termination does NOT clear the newer stream's registration (token
    /// guard — a late teardown must not nuke the live subscriber).
    ///
    /// Transparently works cross-process: if this process holds the WSS sync
    /// lock (is_sync_agent), progress comes from the in-process synchronizer;
    /// otherwise it rides the dedicated xproc idle hint (fires on the xproc
    /// background thread) and derives progress from the count of
    /// unsynchronized entries — no query-Lattice open, no AuditLog table
    /// observer (avoids scheduler dispatch to MainActor and the thread
    /// pile-ups that caused).
    public var syncProgressStream: AsyncStream<SyncProgress> {
        let backend = self.backend
        return AsyncStream { continuation in
            let token = _SyncProgressSlot.register(backend)
            // Deferred and background-managed stores are not agents at open.
            // Keep the native subscription ready for later ownership changes.
            backend.setOnSyncProgress { pending, total, acked, received, syncId in
                continuation.yield(SyncProgress(
                    pendingUpload: Int(pending), totalUpload: Int(total),
                    acked: Int(acked), received: Int(received), syncId: syncId
                ))
            }

            // The serial cross-process hint remains the fallback while another
            // process owns sync. Check ownership at delivery, not subscription.
            nonisolated(unsafe) var previousPending = 0
            nonisolated(unsafe) var lastProbe = Date.distantPast
            backend.setOnXprocIdle {
                guard !backend.isSyncAgent() else { return }
                let now = Date()
                guard now.timeIntervalSince(lastProbe) >= 1 else { return }
                lastProbe = now
                let pending = Int(backend.pendingSyncEntryCount())
                let acked = max(0, previousPending - pending)
                previousPending = pending
                continuation.yield(SyncProgress(
                    pendingUpload: pending, totalUpload: pending + acked,
                    acked: acked, received: 0
                ))
            }

            continuation.onTermination = { _ in
                if _SyncProgressSlot.clearIfCurrent(backend, token: token) {
                    backend.setOnSyncProgress(nil)
                    backend.setOnXprocIdle(nil)
                }
            }
        }
    }

    /// Guards the single-slot progress registration: a stream's termination
    /// clears the backend handler only if that stream is still the CURRENT
    /// registrant. Without this, a replaced/finished stream's late
    /// onTermination nils the slot out from under the live subscriber
    /// (observed as fire_progress handler=NULL wedging awaiting consumers).
    private enum _SyncProgressSlot {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var current: [ObjectIdentifier: UInt64] = [:]
        nonisolated(unsafe) private static var nextToken: UInt64 = 0

        static func register(_ backend: any LatticeBackend) -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            nextToken += 1
            current[ObjectIdentifier(backend)] = nextToken
            return nextToken
        }

        static func clearIfCurrent(_ backend: any LatticeBackend, token: UInt64) -> Bool {
            lock.lock(); defer { lock.unlock() }
            let id = ObjectIdentifier(backend)
            guard current[id] == token else { return false }
            current[id] = nil
            return true
        }
    }

    #if canImport(Combine)
    /// Combine adapter over `syncProgressStream` (the canonical progress
    /// API). Cancelling the subscription tears the stream down (clearing the
    /// underlying handler — the old `onSyncProgress`-backed publisher leaked
    /// its callback for the backend's lifetime).
    public var syncProgressPublisher: AnyPublisher<SyncProgress, Never> {
        let stream = syncProgressStream
        let subject = PassthroughSubject<SyncProgress, Never>()
        let pump = Task {
            for await progress in stream {
                subject.send(progress)
            }
            subject.send(completion: .finished)
        }
        return subject
            .handleEvents(receiveCancel: { pump.cancel() })
            .eraseToAnyPublisher()
    }
    #endif

    // MARK: Sync Filter

    /// Update the sync filter at runtime, triggering reconciliation.
    /// Pass `nil` to clear the filter and sync everything.
    public func updateSyncFilter(_ filter: SyncFilter?) {
        if let filter {
            let params = filter.entries.map { SyncFilterParam(tableName: $0.key, whereClause: $0.value) }
            backend.updateSyncFilter(params)
        } else {
            backend.clearSyncFilter()
        }
    }

    /// Update ONE synchronizer's filter at runtime (Stage A2), triggering
    /// reconciliation on that channel only. `channel` is an IPC target's
    /// channel name; pass `""` for the WSS synchronizer. The no-argument
    /// `updateSyncFilter(_:)` fans one filter to every synchronizer — with
    /// multiple differently-filtered IPC targets (one per group), that
    /// overwrite is a cross-channel leak, so per-channel is the only safe
    /// update once more than one filtered target exists.
    public func updateSyncFilter(_ filter: SyncFilter?, forChannel channel: String) {
        if let filter {
            let params = filter.entries.map { SyncFilterParam(tableName: $0.key, whereClause: $0.value) }
            backend.updateSyncFilter(params, forChannel: channel)
        } else {
            backend.clearSyncFilter(forChannel: channel)
        }
    }

    /// Drop a removed channel's sync bookkeeping (Stage A6):
    /// `_lattice_sync_state` rows, its `_lattice_sync_set` partition, and
    /// its replication slot. Call when a sync target is being torn down
    /// permanently (e.g. a group membership ended) — stale confirmed rows
    /// from a dead channel otherwise let audit entries collapse before live
    /// channels have relayed them (silent relay loss), and stale pending
    /// rows pin entries forever.
    ///
    /// `syncId` is the RAW prefixed id the core uses: `"ipc:<channel>"` for
    /// an IPC target, `"wss:<endpoint>"` for a WSS synchronizer. Prefer
    /// `removeSyncChannelState(ipcChannel:)` for the common case.
    public func removeSyncChannelState(syncId: String) {
        backend.removeSyncChannelState(syncId: syncId)
    }

    /// Convenience over `removeSyncChannelState(syncId:)` composing the
    /// core's `"ipc:" + channel` sync-id form.
    public func removeSyncChannelState(ipcChannel channel: String) {
        backend.removeSyncChannelState(syncId: "ipc:" + channel)
    }

    /// Hard-delete rows WITHOUT relaying the deletes.
    ///
    /// Each row's DELETE audit entry carries the core's filter-removal
    /// marker: WSS receivers skip-and-ack it (they never apply it) and IPC
    /// receivers record it fully-synchronized, so the rows vanish from THIS
    /// database while every peer keeps its own copy untouched.
    ///
    /// This exists for exactly one caller: the server-side tombstone purge
    /// on a shared group database. A normal `delete` there would be
    /// catastrophic — members' spokes would apply it, and because purged
    /// rows sit in each member's spoke→hub sync set, the DELETE would
    /// classify onward into their personal hubs and fan out to every one
    /// of their devices. Do not reach for this to "clean up" an ordinary
    /// synced store; divergence is the designed outcome here, not a bug.
    ///
    /// - Returns: the number of rows actually deleted.
    @discardableResult
    public func deleteNoRelay<T: Model>(_ modelType: T.Type, globalIds: [UUID]) -> Int64 {
        let deleted = backend.deleteRowsNoRelay(
            table: T.entityName, globalRowIds: globalIds.map(\.uuidString))
        if deleted > 0 { _noteWrite(tables: [T.entityName]) }
        return deleted
    }

    public func count<T>(_ modelType: T.Type, where: ((Query<T>) -> Query<Bool>)? = nil) -> Int where T: Model {
        // §4.1 in-txn carve-out: the live count routes through the core's
        // read connection on file stores, which cannot see this thread's
        // open transaction — count on the writer connection instead
        // (see InTransactionReads.swift). That writer path is STRING-ONLY, so
        // it takes the literal channel; the live path binds.
        if Self._threadHoldsExplicitTransaction(identityHash: backend.identityHash) {
            return _writerTransactionCount(table: T.entityName,
                                           where: `where`.map { $0(Query<T>()).predicate },
                                           groupBy: nil, distinctBy: nil)
        }
        let rendered = `where`.map { $0(Query<T>())._parameterizedPredicate() }
        return Int(backend.count(table: T.entityName, where: rendered?.sql,
                                 groupBy: nil, distinctBy: nil, params: rendered?.params ?? []))
    }
    
    /// Holds observation state and cancels on deinit
    public final class TableObservationToken: Cancellable, @unchecked Sendable {
        private let backend: any LatticeBackend
        private let tableName: String
        private let scopeKey: String?
        private let observerId: UInt64
        private let cancelled = UnfairLock<Bool>(initialState: false)

        init(backend: any LatticeBackend, tableName: String, observerId: UInt64, scopeKey: String? = nil) {
            self.backend = backend
            self.tableName = tableName
            self.scopeKey = scopeKey
            self.observerId = observerId
        }

        public func cancel() {
            let shouldRemove = cancelled.withLock { state -> Bool in
                guard !state else { return false }
                state = true
                return true
            }
            guard shouldRemove else { return }
            if let scopeKey, let scopedBackend = backend as? any ScopedStorageBackend {
                scopedBackend.removeScopedTableObserver(observerId: observerId)
            } else {
                backend.removeTableObserver(table: tableName, observerId: observerId)
            }
        }

        deinit {
            cancel()
        }
    }

    // The C-fn-ptr table-observer trampoline, its TableChange struct, and the
    // SyncProgress/Error/State context classes that used to live here are gone:
    // the observer/sync-callback registration now happens inside CxxBackend
    // (the `_CxxClosureBox` + @convention(c) thunks), so every call site passes
    // a plain Swift closure through the neutral backend surface instead.

    /// Delivery-ordering contract (1.0): payload-bearing change streams — this
    /// AuditLog observer and the table/collection observers — guarantee that
    /// every committed change from a SAME-PROCESS writer is delivered exactly
    /// once and that each BATCH is walked synchronously in commit order.
    /// Cross-PROCESS delivery is best-effort: a race between the writer's
    /// cursor advance and the notifier's scan can drop a remote commit's
    /// notification (the data itself is durable and readable — only the
    /// wakeup can be lost; poll or re-query on reconnect for guarantees). Cross-batch ARRIVAL order is
    /// best-effort: near-simultaneous commits can interleave under CPU
    /// contention (delivery hops threads between the C++ notify path and the
    /// callback), so consumers needing a total order must sort by AuditLog
    /// id — the ids are commit-ordered by construction. Property-change
    /// signals (`objectWillChange` / `@Observable` triggers) additionally
    /// carry no payload and may coalesce; the row itself always reads
    /// latest-committed. Pinned by ObservationOrderingTests.
    public func observe(_ block: @escaping ([AuditLog]) -> ()) -> AnyCancellable {
        _observeAuditLog(diagnostic: nil, block)
    }

    func _observeAuditLog(diagnostic: PayloadObserverDiagnostic?,
                          _ block: @escaping ([AuditLog]) -> ()) -> AnyCancellable {
        let backend = self.backend
        let workerStoreIdentity = backend.identityHash
        // The C++ side delivers batches per WAL flush; this public Swift API has
        // historically fired the block ONCE PER ROW with a one-element array
        // (the `[AuditLog]` shape was a misnomer — always length 1). Preserve
        // that contract by fanning the batch out here: walk each change in commit
        // order, resolve its AuditLog row, fire `block([auditLog])` per row.
        // Consumers (e.g. CrossProcessTests c556cd2) that count callback fires
        // see the same N firings the per-row implementation gave.
        //
        // The observer callback fires on the synchronizer's background thread, so
        // the neutral surface requires @Sendable; `self`/`block` are not Sendable
        // but are only touched here, so wrap them for capture.
        let s = UncheckedSendable(self)
        let blk = UncheckedSendable(block)
        let observerId = backend.addTableObserver(table: AuditLog.entityName) { changes in
            let diagnosticBatch = diagnostic?.begin(changes)
            diagnosticBatch?.record("enqueue_boundary")
            // C0a: the per-row hydration used to run directly on the sync
            // scheduler's thread (a default-stack std::thread — the same
            // 512KB class as the crashed cooperative pool). Deliver from the
            // big-stack worker instead.
            ObserverDeliveryWorker.shared.enqueue(kind: .audit, table: AuditLog.entityName,
                                                  storeIdentity: workerStoreIdentity, batchID: diagnosticBatch?.id) {
                diagnosticBatch?.record("job_started")
                for change in changes {
                    ObserverDeliveryWorker.shared.diagnosticPhase(.auditHydration)
                    diagnosticBatch?.record("audit_hydration_started")
                    if let auditLog = s.value.object(AuditLog.self, primaryKey: change.rowId) {
                        diagnosticBatch?.record("audit_hydrated")
                        ObserverDeliveryWorker.shared.diagnosticPhase(.userCallback)
                        blk.value([auditLog])
                        diagnosticBatch?.record("audit_callback_returned", count: 1)
                    } else {
                        diagnosticBatch?.record("audit_row_missing")
                    }
                }
            }
        }

        let token = TableObservationToken(backend: backend, tableName: AuditLog.entityName, observerId: observerId)

        return AnyCancellable {
            diagnostic?.record("cancel_requested")
            token.cancel()
            diagnostic?.record("cancel_returned")
        }
    }

    /// Payload-free commit signal: fires once per committed WAL flush that
    /// minted AuditLog rows — from THIS instance, from sibling same-process
    /// instances sharing the file (exactly-once, commit-ordered per the
    /// delivery contract on `observe(_:)`), and — best-effort — from other
    /// processes via the cross-process notifier (a race can drop the wakeup;
    /// the data itself is durable — poll or re-query to recover).
    ///
    /// Consumers that need the entries re-query by cursor (e.g.
    /// `eventsAfter(id:)`); that re-query — not the notification — is the
    /// correctness mechanism, so this deliberately skips the per-row
    /// `AuditLog` hydration and the `ObserverDeliveryWorker` hop that
    /// `observe(_:)` performs. The block runs on the core's notification
    /// thread: it MUST be cheap (set a flag, spawn a task) and hop off
    /// immediately — any SQL or encoding in the callback recreates the C0a
    /// stack/stall class.
    public func observeCommits(_ block: @escaping @Sendable () -> Void) -> AnyCancellable {
        let backend = self.backend
        let observerId = backend.addTableObserver(table: AuditLog.entityName) { _ in
            block()
        }

        let token = TableObservationToken(backend: backend, tableName: AuditLog.entityName, observerId: observerId)

        return AnyCancellable {
            token.cancel()
        }
    }

    /// `changeStream` delivery state. The table observer registers
    /// synchronously at stream creation (a leaf-lock map insert — no SQL) so
    /// no commit between "stream created" and "query handle ready" can be
    /// lost; raw batches buffer here until the blocking query-Lattice open
    /// completes off-task, then flush in arrival order. `emitLock` serializes
    /// the buffered flush against live callback delivery, preserving order;
    /// `lock` guards the fields and is never held across an emit.
    ///
    /// An emit ends in `Continuation.yield`, whose task-resume path takes the
    /// consumer's status-record lock. Cancelling that consumer runs
    /// `onTermination` → `terminate()` while holding the same runtime lock.
    /// Termination must therefore never wait for a lock held across an emit:
    /// both delivery paths release `lock` before emitting, and `terminate()`
    /// never takes `emitLock`. Otherwise cancellation and delivery can park
    /// each other, including the process-wide observer-delivery worker.
    /// A late emit is dropped by a finished stream or left unread by its
    /// cancelled consumer; its query handle stays alive until the emit returns.
    private final class ChangeStreamState: @unchecked Sendable {
        private let emitLock = NSLock()
        private let lock = NSLock()
        private var buffered: [(changes: [TableChangeEvent], diagnostic: PayloadObserverDiagnosticBatch?)] = []
        private var queryLattice: UncheckedSendable<Lattice>?
        private var terminated = false

        /// Observer-callback path: buffer while the open is in flight,
        /// resolve + emit inline once ready.
        func deliver(_ batch: [TableChangeEvent], diagnostic: PayloadObserverDiagnosticBatch?,
                     _ emit: (Lattice, [TableChangeEvent], PayloadObserverDiagnosticBatch?) -> Void) {
            emitLock.lock(); defer { emitLock.unlock() }
            lock.lock()
            guard !terminated else {
                lock.unlock()
                diagnostic?.record("batch_ignored_after_termination")
                return
            }
            guard let queryLattice else {
                buffered.append((batch, diagnostic))
                lock.unlock()
                diagnostic?.record("batch_buffered")
                return
            }
            lock.unlock()
            diagnostic?.record("ready_batch_delivery")
            emit(queryLattice.value, batch, diagnostic)
        }

        /// Open-complete path: flush the buffer in order, then deliver inline.
        func ready(_ lattice: UncheckedSendable<Lattice>,
                   _ emit: (Lattice, [TableChangeEvent], PayloadObserverDiagnosticBatch?) -> Void) {
            emitLock.lock(); defer { emitLock.unlock() }
            lock.lock()
            guard !terminated else { lock.unlock(); return }
            queryLattice = lattice
            let pending = buffered
            buffered.removeAll()
            lock.unlock()
            for batch in pending {
                batch.diagnostic?.record("buffered_batch_flush")
                emit(lattice.value, batch.changes, batch.diagnostic)
            }
        }

        /// Cancellation may hold the consumer's runtime lock: flag and release
        /// only, without waiting for an in-flight emit.
        func terminate() {
            lock.lock(); defer { lock.unlock() }
            terminated = true
            buffered.removeAll()
            queryLattice = nil
        }
    }

    /// A batch already in flight at cancellation may finish resolving afterward.
    public var changeStream: AsyncThrowingStream<[AnySendableReference<AuditLog>], any Swift.Error> {
        _changeStream(diagnostic: nil)
    }

    func _changeStream(diagnostic: PayloadObserverDiagnostic?) -> AsyncThrowingStream<[AnySendableReference<AuditLog>], any Swift.Error> {
        AsyncThrowingStream { [backend, modelTypes, configuration] stream in
            let log = Logger.sync
            let state = ChangeStreamState()
            let workerStoreIdentity = backend.identityHash
            // `[any Model.Type]` isn't structurally Sendable (existential
            // metatype element); the immutable array is safe to send.
            let types = UncheckedSendable(modelTypes)

            // Resolve a raw change batch against the ready query Lattice and
            // yield one frame per WAL flush. Wire-relay consumers (e.g.
            // ClaudeCodeIRC's RoomSyncServer.broadcastEntries) ship one frame
            // per yield — so a cascade delete (parent + N link-table DELETEs
            // from one transaction) reaches the peer as one frame and applies
            // atomically. See the notify_changes_batched comment in
            // LatticeCore for the full rationale.
            let emit: @Sendable (Lattice, [TableChangeEvent], PayloadObserverDiagnosticBatch?) -> Void = { _, changes, diagnosticBatch in
                diagnosticBatch?.record("stream_emission_started")
                // A reference is just the pk. This used to LOAD each AuditLog
                // row (the whole changedFields payload) only to read its key
                // back and log it, and the consumer's `resolve(on:)` loaded it
                // again — two payload reads per change per process. Consumers
                // that resolve still get the row; consumers that only need the
                // header should use `changeHeaders`.
                let refs: [AnySendableReference<AuditLog>] = changes.map { c in
                    AnySendableReference(ModelThreadSafeReference<AuditLog>(primaryKey: c.rowId))
                }
                if !refs.isEmpty {
                    log.debug("changeStream yield: count=\(refs.count)")
                    let result = stream.yield(refs)
                    switch result {
                    case .enqueued(_): diagnosticBatch?.record("stream_yield_enqueued", count: refs.count)
                    case .dropped(_): diagnosticBatch?.record("stream_yield_dropped", count: refs.count)
                    case .terminated: diagnosticBatch?.record("stream_yield_terminated", count: refs.count)
                    @unknown default: diagnosticBatch?.record("stream_yield_unknown", count: refs.count)
                    }
                } else {
                    diagnosticBatch?.record("stream_empty_batch", count: 0)
                }
            }

            // Register synchronously: add_table_observer is a leaf-lock map
            // insert (no SQL, no WAL), and consumers rely on "stream created ⇒
            // subsequent commits are captured" — an async registration would
            // lose any commit that lands during the open below.
            let observerId = backend.addTableObserver(table: AuditLog.entityName) { changes in
                let diagnosticBatch = diagnostic?.begin(changes)
                diagnosticBatch?.record("enqueue_boundary")
                // C0a: emit resolves the batch with SQL — off the sync
                // scheduler's default-stack thread, onto the 8MB worker.
                ObserverDeliveryWorker.shared.enqueue(kind: .stream, table: AuditLog.entityName,
                                                      storeIdentity: workerStoreIdentity, batchID: diagnosticBatch?.id) {
                    diagnosticBatch?.record("job_started")
                    ObserverDeliveryWorker.shared.diagnosticPhase(.streamStateDelivery)
                    state.deliver(changes, diagnostic: diagnosticBatch, emit)
                }
            }

            // The BLOCKING core work hops OFF the caller's task: opening the
            // query Lattice runs ensure_tables() (WAL write lock via INSERT OR
            // IGNORE) and can park on the 30s busy timeout — non-suspending
            // work that would otherwise wedge the caller's context, starving
            // cooperative cancellation (`.timeLimit` traits could never fire).
            Task.detached {
                diagnostic?.record("query_open_started")
                // One Lattice for all queries instead of one per notification:
                // a per-notification open blocks the synchronizer's scheduler
                // thread and risks SQLITE_BUSY under load.
                // Strip sync config — queryLattice only reads AuditLog entries by PK.
                // Keeping ipcTargets/wssEndpoint would join sync channels, receive a
                // catchup of existing data, and generate spurious AuditLog entries that
                // fire observers before the real change arrives.
                var queryConfig = configuration.withoutBackgroundTaskOwnership(queryOnly: true)
                queryConfig.ipcTargets = nil
                queryConfig.wssEndpoint = nil
                queryConfig.wssSyncIdentity = nil
                queryConfig.authorizationToken = nil
                queryConfig.pinnedServerCertificateSHA256 = nil
                queryConfig.auditRetention = nil   // a query handle never prunes
                do {
                    let queryLattice = UncheckedSendable(try Lattice(for: types.value, configuration: queryConfig))
                    diagnostic?.record("query_open_completed")
                    state.ready(queryLattice, emit)
                    diagnostic?.record("query_ready_returned")
                } catch {
                    diagnostic?.record("query_open_failed")
                    // A failed open (deleted file, exhausted descriptors)
                    // surfaces at the consumer's first `try await` instead of
                    // trapping the host process (was `try!`). finish fires
                    // onTermination, which removes the observer.
                    stream.finish(throwing: error)
                }
            }

            stream.onTermination = { termination in
                switch termination {
                case .cancelled: diagnostic?.record("stream_cancelled")
                case .finished(_): diagnostic?.record("stream_finished")
                @unknown default: diagnostic?.record("stream_termination_unknown")
                }
                backend.removeTableObserver(table: AuditLog.entityName, observerId: observerId)
                state.terminate()
                diagnostic?.record("stream_termination_returned")
            }
        }
    }

    /// `changeStream` without the payload: one frame per WAL flush, each change
    /// as a ``ChangeHeader`` (table, operation, row id, global row id, audit
    /// id). Reads only the header columns of each audit row — never
    /// `changedFields`, which for a streamed column is the whole growing body.
    /// Same registration and exactly-once, commit-ordered delivery contract as
    /// `changeStream`; use this when you branch on table/operation and re-read
    /// live rows yourself (every in-repo consumer does).
    /// A batch already in flight at cancellation may finish resolving afterward.
    public var changeHeaders: AsyncThrowingStream<[ChangeHeader], any Swift.Error> {
        _changeHeaders(diagnostic: nil)
    }

    func _changeHeaders(diagnostic: PayloadObserverDiagnostic?) -> AsyncThrowingStream<[ChangeHeader], any Swift.Error> {
        AsyncThrowingStream { [backend, modelTypes, configuration] stream in
            let log = Logger.sync
            let state = ChangeStreamState()
            let workerStoreIdentity = backend.identityHash
            let types = UncheckedSendable(modelTypes)

            let emit: @Sendable (Lattice, [TableChangeEvent], PayloadObserverDiagnosticBatch?) -> Void = { queryLattice, changes, diagnosticBatch in
                diagnosticBatch?.record("headers_resolution_started")
                let headers: [ChangeHeader] = changes.compactMap { c in
                    guard let h = queryLattice.backend.auditHeader(id: c.rowId) else {
                        // Pruned/compacted between commit and delivery — the
                        // header is gone with the row; nothing to say about it.
                        log.debug("changeHeaders: no AuditLog for pk=\(c.rowId)")
                        diagnosticBatch?.record("header_row_missing")
                        return nil
                    }
                    diagnosticBatch?.record("header_resolved")
                    return h
                }
                if !headers.isEmpty {
                    let result = stream.yield(headers)
                    switch result {
                    case .enqueued(_): diagnosticBatch?.record("headers_yield_enqueued", count: headers.count)
                    case .dropped(_): diagnosticBatch?.record("headers_yield_dropped", count: headers.count)
                    case .terminated: diagnosticBatch?.record("headers_yield_terminated", count: headers.count)
                    @unknown default: diagnosticBatch?.record("headers_yield_unknown", count: headers.count)
                    }
                } else {
                    diagnosticBatch?.record("headers_empty_after_resolution", count: 0)
                }
            }

            let observerId = backend.addTableObserver(table: AuditLog.entityName) { changes in
                let diagnosticBatch = diagnostic?.begin(changes)
                diagnosticBatch?.record("enqueue_boundary")
                ObserverDeliveryWorker.shared.enqueue(kind: .headers, table: AuditLog.entityName,
                                                      storeIdentity: workerStoreIdentity, batchID: diagnosticBatch?.id) {
                    diagnosticBatch?.record("job_started")
                    ObserverDeliveryWorker.shared.diagnosticPhase(.headersStateDelivery)
                    state.deliver(changes, diagnostic: diagnosticBatch, emit)
                }
            }

            Task.detached {
                diagnostic?.record("query_open_started")
                var queryConfig = configuration.withoutBackgroundTaskOwnership(queryOnly: true)
                queryConfig.ipcTargets = nil
                queryConfig.wssEndpoint = nil
                queryConfig.wssSyncIdentity = nil
                queryConfig.authorizationToken = nil
                queryConfig.pinnedServerCertificateSHA256 = nil
                queryConfig.auditRetention = nil   // a query handle never prunes
                do {
                    let queryLattice = UncheckedSendable(try Lattice(for: types.value, configuration: queryConfig))
                    diagnostic?.record("query_open_completed")
                    state.ready(queryLattice, emit)
                    diagnostic?.record("query_ready_returned")
                } catch {
                    diagnostic?.record("query_open_failed")
                    stream.finish(throwing: error)
                }
            }

            stream.onTermination = { termination in
                switch termination {
                case .cancelled: diagnostic?.record("stream_cancelled")
                case .finished(_): diagnostic?.record("stream_finished")
                @unknown default: diagnostic?.record("stream_termination_unknown")
                }
                backend.removeTableObserver(table: AuditLog.entityName, observerId: observerId)
                state.terminate()
                diagnostic?.record("stream_termination_returned")
            }
        }
    }

    @dynamicCallable struct UnsafeBlock: @unchecked Sendable {
        let block: (CollectionChange) -> ()
        
        func dynamicallyCall(withArguments args: [CollectionChange]) {
            args.forEach(block)
        }
    }
    
    /// Exactly-once, per-batch commit-ordered delivery — see the
    /// delivery-ordering contract on `observe(_:)` ([AuditLog] overload).
    func observe<T: Model>(_ modelType: T.Type, where: Query<Bool>?,
                           block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        _observeCollection(modelType, where: `where`, diagnostic: nil, block: block)
    }

    internal func _observeScoped<T: Model>(_ modelType: T.Type,
                                           scopeKey: String,
                                           where: Query<Bool>? = nil,
                                           block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        _observeCollection(modelType, scopeKey: scopeKey, where: `where`, diagnostic: nil, block: block)
    }

    func _observeCollection<T: Model>(_ modelType: T.Type,
                                     scopeKey: String? = nil,
                                     where: Query<Bool>? = nil,
                                     diagnostic: PayloadObserverDiagnostic?,
                                     block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        let backend = self.backend
        // Resolving on the worker gives SQL its own nonisolated handle. Keep
        // the attaching actor separately so resolution cannot change where
        // the observer's block is delivered.
        let actorDelivery = self.observerActorDelivery
        let workerStoreIdentity = backend.identityHash

        let block = UnsafeBlock(block: block)

        // Filtered batches resolve SQL state on the worker. Unfiltered batches
        // need only event metadata, while retaining the reference's deletion guard.
        let ref = self.sendableReference
        let usesCoreScopedObserver = (scopeKey != nil) && (backend is any ScopedStorageBackend)

        let onBatch: @Sendable ([TableChangeEvent]) -> Void = { changes in
            let diagnosticBatch = diagnostic?.begin(changes)
            diagnosticBatch?.record("enqueue_boundary")
            // Walk the batch and dispatch one CollectionChange per row,
            // preserving input commit order. Same per-row semantics as
            // the legacy callback — just delivered in one fire instead
            // of N.
            //
            // C0a (Aug 2026 SIGBUS fix): delivery runs on the shared
            // big-stack worker, NOT `Task.detached`. The detached task ran
            // membership SQL (and, without an isolation, the user's block —
            // which routinely runs more SQL) on 512KB cooperative-pool
            // threads, and a daemon sync burst fanned out thousands of them;
            // the production crash was a stack-guard SIGBUS in sqlite3's
            // prepare underneath exactly this closure. On the worker the SQL
            // gets an 8MB stack and batches apply serially. A block bound to
            // an isolation still runs on that actor — only the decision SQL
            // moves.
            ObserverDeliveryWorker.shared.enqueue(kind: .collection, table: T.entityName,
                                                  storeIdentity: workerStoreIdentity, batchID: diagnosticBatch?.id) {
                diagnosticBatch?.record("job_started")
                // Keep a filtered query handle alive through the common
                // emission tail, not merely through membership decisions.
                var queryLattice: Lattice?
                defer { withExtendedLifetime(queryLattice) {} }
                var decisions: [CollectionChange] = []
                let needsMembershipFilter = (`where` != nil) || (scopeKey != nil && !usesCoreScopedObserver)
                if !needsMembershipFilter {
                    // Preserve the dequeue-time deletion guard without opening
                    // a query handle solely to forward already-copied events.
                    guard !ref._backingFileIsMissing else {
                        diagnosticBatch?.record("collection_resolution_nil")
                        return
                    }
                    diagnosticBatch?.record("collection_resolution_skipped")
                    ObserverDeliveryWorker.shared.diagnosticPhase(.collectionDecisions)
                    diagnosticBatch?.record("collection_decisions_started")
                    for entry in changes {
                        switch entry.operation {
                        case "INSERT": decisions.append(.insert(entry.rowId))
                        case "DELETE": decisions.append(.delete(entry.rowId))
                        case "UPDATE": decisions.append(.update(entry.rowId))
                        default: break
                        }
                    }
                } else {
                    ObserverDeliveryWorker.shared.diagnosticPhase(.collectionResolve)
                    diagnosticBatch?.record("collection_resolution_started")
                    guard let resolvedLattice = ref.resolve() else {
                        diagnosticBatch?.record("collection_resolution_nil")
                        return
                    }
                    queryLattice = resolvedLattice
                    diagnosticBatch?.record("collection_resolution_completed")

                    // Filtered observers fire on RESULT-SET membership, not on
                    // "did the changed fields satisfy the predicate". The old
                    // changedFields-vs-predicate check had two failure modes:
                    // (1) a member row mutating an unrelated column (e.g. a
                    // running job's progress tick — predicate is on `status`)
                    // never fired, freezing observing UI; (2) with auditing
                    // disabled (_SyncControl.disabled=1) there are NO AuditLog
                    // rows, so filtered observers never fired at all.
                    //
                    // INSERT membership is knowable (evaluate the predicate
                    // against the live row). UPDATE/DELETE membership-before-the-
                    // change is NOT knowable post-hoc (audit rows carry new
                    // values only), so a row leaving the set can only be caught
                    // by firing conservatively. Conservative fires are cheap:
                    // LatticeQuery debounces and re-fetches at most once per
                    // frame.
                    func rowMatchesNow(_ rowId: Int64) -> Bool {
                        if let `where` {
                            return TableResults<T>(resolvedLattice, scopeKey: scopeKey)
                                .where({ _ in `where` && Query<Bool>.primaryKeyEquals(rowId) })
                                .first != nil
                        }
                        if let scopeKey {
                            return TableResults<T>(resolvedLattice, scopeKey: scopeKey)
                                .where({ _ in Query<Bool>.primaryKeyEquals(rowId) })
                                .first != nil
                        }
                        return true
                    }
                    // Decision SQL runs synchronously here on the worker's 8MB
                    // stack; delivery happens per decision below.
                    ObserverDeliveryWorker.shared.diagnosticPhase(.collectionDecisions)
                    diagnosticBatch?.record("collection_decisions_started")
                    for entry in changes {
                        let operation = entry.operation
                        let rowId = entry.rowId
                        switch operation {
                        case "INSERT":
                            if rowMatchesNow(rowId) {
                                decisions.append(.insert(rowId))
                            }
                        case "DELETE":
                            // Pre-delete membership IS knowable when full auditing is
                            // on: the audit DELETE row carries the OLD values.
                            // Under `.boundedHeaderRing` (changedFields = '{}') or
                            // `.none` (no audit rows), prior column values are
                            // unavailable, so fire conservatively.
                            if let `where` {
                                if resolvedLattice.configuration.effectiveLocalHistory == .fullAuditLog {
                                    let convertedQuery = `where`.convertKeyPathsToEmbedded(rootPath: "changedFields", isAnyProperty: false)
                                    let wasMember = TableResults<AuditLog>(resolvedLattice).where({
                                        $0.rowId == rowId && convertedQuery && $0.operation == .delete
                                    }).first != nil
                                    let deleteAudit = TableResults<AuditLog>(resolvedLattice).where({
                                        $0.rowId == rowId && $0.operation == .delete
                                    }).first
                                    let hasPayload = deleteAudit.map { !$0.changedFields.isEmpty } ?? false
                                    if wasMember || !hasPayload {
                                        decisions.append(.delete(rowId))
                                    }
                                } else {
                                    decisions.append(.delete(rowId))
                                }
                            } else {
                                decisions.append(.delete(rowId))
                            }
                        case "UPDATE":
                            decisions.append(.update(rowId))
                        default:
                            break
                        }
                    }
                }
                diagnosticBatch?.record("collection_decisions_completed", count: decisions.count)
                guard !decisions.isEmpty else { return }
                if let actorDelivery {
                    // The captured mailbox operation already carries the
                    // handle's creation actor, including off-actor registration.
                    // Batches remain whole and FIFO through that actor's drain.
                    let batch = decisions
                    diagnosticBatch?.record("collection_actor_hop")
                    ObserverDeliveryWorker.shared.diagnosticPhase(.actorHandoff)
                    actorDelivery.enqueue {
                        diagnosticBatch?.record("collection_actor_delivery_started")
                        diagnosticBatch?.record("collection_emission_started", count: batch.count)
                        for change in batch { block(change) }
                        diagnosticBatch?.record("collection_emission_returned", count: batch.count)
                    }
                } else {
                    // No isolation requested: deliver ON the worker — the
                    // block's own SQL (per-row hydration in UI observers)
                    // inherits the deep stack too.
                    diagnosticBatch?.record("collection_emission_started", count: decisions.count)
                    ObserverDeliveryWorker.shared.diagnosticPhase(.userCallback)
                    for change in decisions { block(change) }
                    diagnosticBatch?.record("collection_emission_returned", count: decisions.count)
                }
            }
        }

        let observerId: UInt64
        if let scopeKey, let scopedBackend = backend as? any ScopedStorageBackend {
            observerId = scopedBackend.addScopedTableObserver(scopeKey: scopeKey, table: T.entityName, onBatch)
        } else {
            observerId = backend.addTableObserver(table: T.entityName, onBatch)
        }

        let token = TableObservationToken(backend: backend, tableName: T.entityName, observerId: observerId, scopeKey: scopeKey)

        return AnyCancellable {
            diagnostic?.record("cancel_requested")
            token.cancel()
            diagnostic?.record("cancel_returned")
        }
    }

    /// Observes collection changes on this store's owning actor, or on the
    /// shared observation worker when the store has no actor isolation.
    /// The callback must return promptly. A blocking wait parks its executor
    /// (the main thread for a MainActor store) and deadlocks if the awaited
    /// work needs that same actor. Pass a sendable reference to another
    /// executor and resolve its own reader there when a read must be handed off.
    public func observe<T: Model>(_ modelType: T.Type, where: LatticePredicate<T>? = nil,
                                  block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        observe(modelType, where: `where`?(Query()), block: block)
    }

    /// Observe structural changes on a link table (insert/delete/update rows in the link table itself).
    /// Used by List.observe and VirtualList.observe for add/remove/reorder notifications.
    static func observeLinkTable(_ linkTableName: String, backend: any LatticeBackend, block: @escaping (CollectionChange) -> ()) -> AnyCancellable {
        // block is non-Sendable but only invoked from the serial observer
        // callback; wrap for the @Sendable observer closure.
        let blk = UncheckedSendable(block)
        let observerId = backend.addTableObserver(table: linkTableName) { changes in
            // Walk batch synchronously, fire block per row in commit order.
            for entry in changes {
                switch entry.operation {
                case "INSERT":
                    blk.value(.insert(entry.rowId))
                case "DELETE":
                    blk.value(.delete(entry.rowId))
                case "UPDATE":
                    blk.value(.update(entry.rowId))
                default:
                    break
                }
            }
        }

        let token = TableObservationToken(backend: backend, tableName: linkTableName, observerId: observerId)
        return AnyCancellable {
            token.cancel()
        }
    }

    // MARK: Explicit-transaction ownership (item A §4.1)
    //
    // Memory-family live reads take the per-store write gate by riding the
    // lattice-level transaction entry (TableResults._gatedLiveRead /
    // materialized-id captures). When the CURRENT THREAD already holds an
    // explicit transaction ON THIS BACKEND, a nested same-connection BEGIN
    // would wait on itself (the core retry loop waits out "transaction
    // within a transaction" for its full 30 s deadline) — and the enclosing
    // transaction already owns the gate — so the read must skip its own
    // BEGIN and serve through the writer connection (which trivially
    // satisfies read-your-writes inside one's own transaction).
    //
    // Ownership is recorded PER BACKEND IDENTITY in a process-global map,
    // not as a bare thread-local depth, because:
    //  (a) the skip must be scoped to the backend whose gate the
    //      transaction owns — an open transaction on lattice A must not
    //      disable the §4.1 read gate for an unrelated lattice B on the
    //      same thread (cross-lattice contamination would reintroduce the
    //      capture-vs-writer interleaving the gate exists to prevent); and
    //  (b) begin/commit are public and may legally land on different
    //      threads (an `await` between them migrates cooperative-pool
    //      threads) — a process-global record keyed by identity is cleared
    //      by the commit wherever it runs, where a thread-dictionary depth
    //      was stranded at >0 on the begin thread forever, permanently
    //      disabling the gate for every future task scheduled onto it.
    //
    // A DIFFERENT thread's gated read waiting out this thread's transaction
    // is exactly the §4.1 capture-vs-writer exclusion — only the owning
    // thread skips.
    private static let _explicitTxnOwners =
        UnfairLock<[Int64: (owner: ObjectIdentifier, depth: Int)]>(initialState: [:])

    /// True iff the CURRENT THREAD holds an open explicit transaction on the
    /// backend identified by `identityHash`.
    internal static func _threadHoldsExplicitTransaction(identityHash: Int64) -> Bool {
        let current = ObjectIdentifier(Thread.current)
        return _explicitTxnOwners.withLockUnchecked { owners in
            guard let entry = owners[identityHash] else { return false }
            return entry.depth > 0 && entry.owner == current
        }
    }

    private static func _recordExplicitTxnBegin(identityHash: Int64) {
        let current = ObjectIdentifier(Thread.current)
        _explicitTxnOwners.withLockUnchecked { owners in
            if let entry = owners[identityHash], entry.owner == current {
                owners[identityHash] = (current, entry.depth + 1)
            } else {
                // The core serializes explicit transactions per store, so a
                // successful begin from another thread means the previous
                // owner's transaction ended — adopt ownership.
                owners[identityHash] = (current, 1)
            }
        }
    }

    private static func _recordExplicitTxnEnd(identityHash: Int64,
                                              expectedOwner: ObjectIdentifier? = nil) {
        _explicitTxnOwners.withLockUnchecked { owners in
            guard let entry = owners[identityHash] else { return }
            // Checked transactions are synchronous: their cleanup must not
            // erase ownership acquired by a waiting thread after COMMIT.
            // Legacy begin/commit may cross threads and omit this condition.
            if let expectedOwner, entry.owner != expectedOwner { return }
            if entry.depth <= 1 {
                owners.removeValue(forKey: identityHash)
            } else {
                owners[identityHash] = (entry.owner, entry.depth - 1)
            }
        }
    }

    public func beginTransaction(isolation: isolated (any Actor)? = #isolation) {
        // Start the transaction; record ownership only once it is really
        // open (the backend call may block behind another writer).
        backend.beginTransaction()
        Self._recordExplicitTxnBegin(identityHash: backend.identityHash)
    }

    public func commitTransaction(isolation: isolated (any Actor)? = #isolation) {
        backend.commit()
        Self._recordExplicitTxnEnd(identityHash: backend.identityHash)
        // §1.3 Layer 1: an explicit transaction can touch any table (managed
        // property setters included) — the touched set is unknown here, so
        // the settled commit invalidates every shape (tables: nil). (The
        // §2.3 core hook additionally delivers the exact changed-table
        // batch inline during `commit` — a harmless double bump.)
        _noteWrite(tables: nil)
    }

    public func rollbackTransaction(isolation: isolated (any Actor)? = #isolation) {
        backend.rollback()
        Self._recordExplicitTxnEnd(identityHash: backend.identityHash)
    }

    /// Runs `block` inside an explicit transaction. On throw the transaction
    /// is ROLLED BACK and the error rethrown — the block's writes are
    /// discarded and the connection is immediately usable. (Previously a
    /// throw left the transaction OPEN: the next beginTransaction blocked on
    /// the busy timeout and killed the process — far more reachable now that
    /// the `add` family throws.)
    public func transaction<T>(isolation: isolated (any Actor)? = #isolation,
                               _ block: () throws -> T) rethrows -> T {
        beginTransaction()
        do {
            let value = try block()
            commitTransaction()
            return value
        } catch {
            rollbackTransaction()
            throw error
        }
    }
    
    /// Core already owns BEGIN. Read policy from that writer connection and
    /// refuse on sealed query errors instead of consulting a pinned MVCC view.
    internal func _authorizeSyncWrite(_ authorize: () -> Bool) -> Bool {
        guard !TransactionFailureScope.isActive else { return false }
        let failures = TransactionFailureScope(identityHash: backend.identityHash,
            storeState: transactionStoreState, allowsIndependentStores: false)
        let owner = ObjectIdentifier(Thread.current)
        Self._recordExplicitTxnBegin(identityHash: backend.identityHash)
        defer {
            Self._recordExplicitTxnEnd(identityHash: backend.identityHash, expectedOwner: owner)
            failures.restore()
        }
        return authorize() && failures.firstError == nil
    }

    /// Run a synchronous write transaction with catchable backend failures.
    /// A failed BEGIN never executes `block`. A reported query or primitive
    /// write failure rolls back the transaction even if a later operation
    /// succeeds and clears the bridge's last-error slot. Commit failures also
    /// roll back. The original failure is preserved if rollback reports an
    /// additional error. A nested transaction on a different physical store is
    /// independent: its commit survives a later outer rollback. Failures are
    /// retained by their owning handle, even when another store is innermost.
    /// Re-entering the same handle, physical file, or named memory store is
    /// rejected before BEGIN. Callers must use a consistent store lock order;
    /// nesting does not provide a multi-store atomic commit. Handles with
    /// attachments cannot participate in independent-store nesting.
    public func withTransaction<T>(isolation: isolated (any Actor)? = #isolation,
                                   _ block: () throws -> T) throws -> T {
        guard !Self._threadHoldsExplicitTransaction(identityHash: backend.identityHash),
              TransactionFailureScope.canEnter(identityHash: backend.identityHash, storeState: transactionStoreState) else {
            throw LatticeError.transactionError("Nested checked transactions require a different physical store")
        }
        let failures = TransactionFailureScope(identityHash: backend.identityHash, storeState: transactionStoreState)
        defer { failures.restore() }
        try backend.beginTransactionChecked()
        let transactionOwner = ObjectIdentifier(Thread.current)
        Self._recordExplicitTxnBegin(identityHash: backend.identityHash)
        defer {
            Self._recordExplicitTxnEnd(identityHash: backend.identityHash,
                                      expectedOwner: transactionOwner)
        }
        do {
            let value = try block()
            if let message = failures.firstError {
                throw LatticeError.transactionError(message)
            }
            try backend.commitChecked()
            _noteWrite(tables: nil)
            return value
        } catch {
            backend.rollback()
            throw error
        }
    }
    
    public mutating func attach(lattice: Lattice) throws {
        guard configuration.requiredExistingSchemaVersion == nil,
              lattice.configuration.requiredExistingSchemaVersion == nil else {
            throw LatticeError.attachFailed("Existing schema handles cannot participate in attachments")
        }
        guard !TransactionFailureScope.isActive(identityHash: backend.identityHash) else {
            throw LatticeError.attachFailed("Cannot change attachments during this handle's checked transaction")
        }
        try backend.attach(lattice.backend)
        transactionStoreState.attached(lattice.configuration.canonicalPath)
        // Item A §4.2: attaching changes what this handle's tables mean
        // (union views over both stores) — every cached shape is stale. Link
        // the two paths so writes on either store invalidate this handle's
        // shapes while attached, and MINT the attached store's coordinator
        // now: its synchronous core hook (§2.3) is what relays writes that
        // never pass through the attached lattice's Swift write APIs
        // (sync-applied chunks on the synchronizer's own instance, second
        // core handles) to this parent's union shapes via the attach links.
        // Without an active hook on the attached path, those writes would
        // bump only attached-path coordinators that happen to exist — i.e.
        // possibly none — and the parent's cached union counts/pages would
        // be stale indefinitely.
        _ = GenerationCoordinatorRegistry.coordinator(for: lattice.backend,
                                                      tuning: lattice.configuration.resultsTuning)
        GenerationCoordinatorRegistry.linkAttachedPaths(parent: backend.path,
                                                        attached: lattice.backend.path)
        _noteWrite(tables: nil)
        let key = lattice.configuration.canonicalPath
        // Idempotent at the Swift layer too: the C++ side no-ops a repeat
        // attach of the same path — do not double-book its schema (a stale
        // duplicate would survive one detach and poison polymorphic queries).
        guard !attachedSchemas.contains(where: { $0.0 == key }) else { return }
        if baseSchema == nil { baseSchema = schema }
        attachedSchemas.append((key, lattice.schema!))
        schema = schema?.merge(typeErased: lattice.schema!)
    }

    /// Remove a previously attached lattice: drops its union/passthrough
    /// views, DETACHes the database, and rebuilds this handle's merged
    /// schema from the remaining attachments. Keyed by database path (like
    /// the C++ side), so ANY handle over the attached database — including
    /// one reopened later — detaches it. Idempotent: detaching a lattice
    /// that isn't attached is a no-op and leaves the schema untouched.
    public mutating func detach(lattice: Lattice) throws {
        guard !TransactionFailureScope.isActive(identityHash: backend.identityHash) else {
            throw LatticeError.attachFailed("Cannot change attachments during this handle's checked transaction")
        }
        try backend.detach(lattice.backend)
        transactionStoreState.detached(lattice.configuration.canonicalPath)
        GenerationCoordinatorRegistry.unlinkAttachedPaths(parent: backend.path,
                                                          attached: lattice.backend.path)
        _noteWrite(tables: nil)
        let key = lattice.configuration.canonicalPath
        guard let idx = attachedSchemas.firstIndex(where: { $0.0 == key }) else { return }
        attachedSchemas.remove(at: idx)
        // Rebuild from the ORIGINAL pre-attach schema + remaining attachments.
        var rebuilt: any _Schema = baseSchema ?? SchemaCompat(modelTypes: modelTypes)
        for (_, attached) in attachedSchemas {
            rebuilt = rebuilt.merge(typeErased: attached)
        }
        schema = rebuilt
    }

    public func attaching(lattice: Lattice) throws -> Lattice {
        guard configuration.requiredExistingSchemaVersion == nil,
              lattice.configuration.requiredExistingSchemaVersion == nil else {
            throw LatticeError.attachFailed("Existing schema handles cannot participate in attachments")
        }
        // Build a query-only config: strip IPC/WSS to avoid duplicate socket
        // bind and unnecessary sync on a connection used only for UNION ALL reads.
        var queryConfig = configuration.withoutBackgroundTaskOwnership(queryOnly: true)
        queryConfig.ipcTargets = nil
        queryConfig.wssEndpoint = nil
        queryConfig.wssSyncIdentity = nil
        queryConfig.authorizationToken = nil
        queryConfig.pinnedServerCertificateSHA256 = nil
        queryConfig.syncFilter = nil
        try queryConfig.validateBackgroundSyncStore()
        let cxxConfig = queryConfig.cxxConfiguration()
        // UNCACHED construction is load-bearing: when the parent has no
        // sync/IPC, the stripped config's cache key is IDENTICAL to the
        // parent's — the keyed cache would return the PARENT instance and the
        // ATTACH below would mutate the parent's own connection.
        // `_requireLatticeRef` unwraps the FRT-optional / value-non-optional gap.
        let newCxxLattice = _requireLatticeRef(LatticeCxx.swift_lattice_ref.createUncached(swiftConfig: cxxConfig,
                                                                schemas: modelTypes.cxxSchema))
        guard newCxxLattice.attach(lattice.cxxLatticeRef) else {
            let reason = newCxxLattice.last_attach_error()
            throw LatticeError.attachFailed(
                reason.__convertToBool() ? String(reason.pointee) : "unknown attach failure")
        }
        var newLattice = Lattice(backend: CxxBackend(newCxxLattice),
                                 configuration: queryConfig,
                                 modelTypes: modelTypes,
                                 schema: schema,
                                 isolation: isolation,
                                 observerActorDelivery: observerActorDelivery)
        newLattice.transactionStoreState.attached(lattice.configuration.canonicalPath)
        if let lineage = queryConfig.backgroundSyncLineage {
            _ = try BackgroundSyncBindings.attachManaged(backend: newLattice.backend, owner: isolation,
                lineage: lineage, ownsLifecycle: false)
        }
        // Item A §4.2: the clone unions rows from the attached store — writes
        // on either store must invalidate its shapes (see attach(lattice:)).
        // Mint the attached store's coordinator so its core hook relays
        // cross-handle/sync-applied writes through the attach link.
        _ = GenerationCoordinatorRegistry.coordinator(for: lattice.backend,
                                                      tuning: lattice.configuration.resultsTuning)
        GenerationCoordinatorRegistry.linkAttachedPaths(parent: newLattice.backend.path,
                                                        attached: lattice.backend.path)
        // Record the attachment on the clone so detach(lattice:) works on it
        // and a repeat attach can't double-book (same bookkeeping as attach).
        newLattice.baseSchema = schema
        newLattice.attachedSchemas = [(lattice.configuration.canonicalPath, lattice.schema!)]
        newLattice.schema = schema?.merge(typeErased: lattice.schema!)
        Self.cacheLock.withLockUnchecked {
            Self.cache[CacheKey(newLattice.backend)] = WeakCacheEntry(newLattice)
        }
        return newLattice
    }
}

typealias LatticeCxx = lattice

// The schema carries the registered model types so polymorphic/virtual queries
// (`objects(SomeVirtualModel.self)`) can discover which concrete types conform.
// It exposes the type list as a plain array (`modelTypeList`) so it works the
// same with or without parameter packs; `merge` combines two type lists. The
// previous pack-based `merge<each V>` requirement was removed (it forced an
// iOS 17 floor on the whole protocol).
protocol _Schema {
    var modelTypeList: [any Model.Type] { get }
    func merge(typeErased: _Schema) -> _Schema
    func _generateVirtualResults<T>(_ type: T.Type, on lattice: Lattice, scopeKey: String?) -> any VirtualResults<T>
}

extension _Schema {
    func _generateVirtualResults<T>(_ type: T.Type, on lattice: Lattice) -> any VirtualResults<T> {
        _generateVirtualResults(type, on: lattice, scopeKey: nil)
    }

    fileprivate func _generateVirtualResults<T>(matching modelTypes: [any Model.Type], _ type: T.Type, on lattice: Lattice, scopeKey: String?) -> any VirtualResults<T> {
        var matchingTypes: [any Model.Type] = []
        for modelType in modelTypes {
            if modelType.init(isolation: #isolation) is T {
                matchingTypes.append(modelType)
            }
        }
        return _buildVirtualResults(from: matchingTypes, proto: type, lattice: lattice, scopeKey: scopeKey)
    }
}

// Array-backed schema — no parameter packs, so it works on every deployment
// target. This is what `Lattice` stores; both the array and variadic inits build
// it.
struct SchemaCompat: _Schema {
    let modelTypes: [any Model.Type]
    var modelTypeList: [any Model.Type] { modelTypes }
    func merge(typeErased: any _Schema) -> any _Schema {
        SchemaCompat(modelTypes: modelTypes + typeErased.modelTypeList)
    }
    func _generateVirtualResults<T>(_ type: T.Type, on lattice: Lattice, scopeKey: String?) -> any VirtualResults<T> {
        _generateVirtualResults(matching: modelTypes, type, on: lattice, scopeKey: scopeKey)
    }
}


// Build VirtualResults outside of variadic generic context to avoid IRGen crash on Linux.
// Uses existential opening on `any Model.Type` instead of pack element archetypes.
@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
private func _makeInitialVirtualResults<M: Model, T>(
    _ modelType: M.Type, proto: T.Type, lattice: Lattice, scopeKey: String?
) -> any VirtualResults<T> {
    _VirtualResults<M, T>(types: modelType, proto: proto, lattice: lattice, scopeKey: scopeKey)
}

extension Lattice {
    /// Test seam: forces the array-backed compat results types (the < iOS 17
    /// path) even where `#available` would select the parameter-pack types, so
    /// the macOS test suite can runtime-verify the compat surface (which is
    /// otherwise dead code on every test platform). Task-local — scope it with
    /// `Lattice.$_forceCompatPaths.withValue(true) { ... }`.
    @TaskLocal package static var _forceCompatPaths = false
}

private func _buildVirtualResults<T>(
    from types: [any Model.Type], proto: T.Type, lattice: Lattice, scopeKey: String? = nil
) -> any VirtualResults<T> {
    guard let first = types.first else { fatalError("No types conform to \(T.self)") }
    // iOS 17+: build the parameter-pack `_VirtualResults` (grown one type at a
    // time). iOS 15: build the array-backed `_VirtualResultsCompat` directly.
    if !Lattice._forceCompatPaths, #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
        var result = _makeInitialVirtualResults(first, proto: proto, lattice: lattice, scopeKey: scopeKey)
        for remaining in types.dropFirst() {
            result = result._addType(remaining)
        }
        return result
    } else {
        return _VirtualResultsCompat<T>(modelTypes: types, proto: proto, lattice: lattice, scopeKey: scopeKey)
    }
}

extension Array where Element == any Model.Type {
    var cxxSchema: lattice.SchemaVector {
        // Build SchemaVector for C++
        var cxxSchemas = lattice.SchemaVector()
        for modelType in self {
            // Convert Swift constraints to C++ constraints
            var cxxConstraints = lattice.ConstraintVector()
            for constraint in modelType.constraints {
                var cols = lattice.StringVector()
                for col in constraint.columns {
                    cols.push_back(std.string(col))
                }
                let cxxConstraint = lattice.swift_constraint(cols, constraint.allowsUpsert)
                cxxConstraints.push_back(cxxConstraint)
            }

            let entry = lattice.swift_schema_entry(
                std.string(modelType.entityName),
                modelType.cxxPropertyDescriptor(),
                cxxConstraints
            )
            cxxSchemas.push_back(entry)
        }
        return cxxSchemas
    }
}

extension Lattice {
    public enum LogLevel : Int32 {
        case off = 0,
        error = 1,
        warn = 2,
        info = 3,
        debug = 4
    };

    public static func setLogLevel(_ level: LogLevel) {
        lattice.set_log_level(lattice.log_level(rawValue: level.rawValue) ?? .off)
    }

    /// Direct log output to a file instead of stderr.
    /// Pass nil to revert to stderr. Caller owns the FILE* lifetime.
    public static func setLogFile(_ file: UnsafeMutablePointer<FILE>?) {
        lattice.set_log_file(file)
    }
    
    /// Direct log output to a file instead of stderr.
    /// Pass nil to revert to stderr. Caller owns the FILE* lifetime.
    public static func setLogFile(_ fileURL: URL) {
        let path = fileURL.path
        // FileHandle.standardError, never stdout: stdout may be a wire
        // protocol (MCP stdio) and any stray line corrupts the stream.
        // (Not fputs(stderr): on Glibc `stderr` is a shared-mutable global
        // and Swift 6 rejects the reference — broke the Linux build.)
        guard let cFilePointer = fopen(path, "w") else {
            FileHandle.standardError.write(Data("Failed to open log file: \(path)\n".utf8))
            return
        }
        lattice.set_log_file(cFilePointer)
        FileHandle.standardError.write(Data("Log file path: \(path)\n".utf8))
    }
}

extension lattice.cxx_error: Error {
    
}
