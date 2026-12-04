#if os(Linux)
import Foundation
import WebSocketKit
import NIOCore
import NIOPosix
@_exported import LatticeSwiftCppBridge
@_exported import LatticeSwiftModule

/// NIO-backed WebSocket client for Linux, bridging to C++ generic_websocket_client.
internal final class NIOWebsocketClient: @unchecked Sendable {
    private var ws: WebSocket?
    private var currentState: lattice.transport_state = .closed
    private let stateLock = NSRecursiveLock()
    private var generation: UInt64 = 0
    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock(); defer { stateLock.unlock() }; return body()
    }
    private let eventLoopGroup: MultiThreadedEventLoopGroup

    // Pointer to the C++ generic_websocket_client for triggering callbacks.
    // Guarded by callbackCond so C++ triggers never run under stateLock (avoiding
    // AB-BA deadlocks with synchronizer_v2::mutex_ -> transport->send -> stateLock).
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

    init() {
        eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    func createCxxClient() -> UnsafeMutableRawPointer {
        let clientPtr = Unmanaged.passRetained(self).toOpaque()

        let cxxClient = lattice.generic_sync_transport(
            clientPtr,
            // connect_fn
            { ptr, urlPtr, headersPtr in
                guard let ptr = ptr, let urlPtr = urlPtr, let headersPtr = headersPtr else { return }
                let client = Unmanaged<NIOWebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                let url = String(urlPtr.assumingMemoryBound(to: std.string.self).pointee)
                let headers = headersPtr.assumingMemoryBound(to: lattice.HeadersMap.self).pointee
                client.performConnect(url: url, headers: headers)
            },
            // disconnect_fn
            { ptr in
                guard let ptr = ptr else { return }
                let client = Unmanaged<NIOWebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                client.performDisconnect()
            },
            // state_fn
            { ptr in
                guard let ptr = ptr else { return .closed }
                let client = Unmanaged<NIOWebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                return client.withState { client.currentState }
            },
            // send_fn
            { ptr, messagePtr in
                guard let ptr = ptr, let messagePtr = messagePtr else { return }
                let client = Unmanaged<NIOWebsocketClient>.fromOpaque(ptr).takeUnretainedValue()
                let message = messagePtr.assumingMemoryBound(to: lattice.transport_message.self).pointee
                client.performSend(message)
            }
        )

        let cxxPtr = UnsafeMutablePointer<lattice.generic_sync_transport>.allocate(capacity: 1)
        cxxPtr.initialize(to: cxxClient)
        self.cxxClientPtr = UnsafeMutableRawPointer(cxxPtr)
        cxxPtr.pointee.set_destroy_callback { ptr in
            guard let ptr else { return }
            let client = Unmanaged<NIOWebsocketClient>.fromOpaque(ptr).takeRetainedValue()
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

        return UnsafeMutableRawPointer(cxxPtr)
    }

    private func performConnect(url urlString: String, headers: lattice.HeadersMap) {
        stateLock.lock(); defer { stateLock.unlock() }
        generation &+= 1
        let attempt = generation
        _ = ws?.close(code: .normalClosure)
        ws = nil
        currentState = .connecting

        // WebSocketKit asserts ws:// or wss:// schemes; convert http(s) URLs
        let wsURL: String
        if urlString.hasPrefix("http://") {
            wsURL = "ws://" + urlString.dropFirst("http://".count)
        } else if urlString.hasPrefix("https://") {
            wsURL = "wss://" + urlString.dropFirst("https://".count)
        } else {
            wsURL = urlString
        }

        var httpHeaders = NIOHTTP1.HTTPHeaders()
        headers.forEach { keyValuePair in
            httpHeaders.add(name: String(keyValuePair.first), value: String(keyValuePair.second))
        }

        let wsConfig = WebSocketClient.Configuration(maxFrameSize: 1 << 28) // 256 MB
        WebSocket.connect(to: wsURL, headers: httpHeaders, configuration: wsConfig, on: eventLoopGroup) { [weak self] ws in
            guard let self else { _ = ws.close(code: .normalClosure); return }
            let admitted = self.withState { () -> Bool in
                guard self.generation == attempt else { return false }
                self.ws = ws
                self.currentState = .open
                ws.onText { [weak self] _, text in
                    guard let self else { return }
                    guard self.withState({ self.generation == attempt }) else { return }
                    self.triggerMessage(lattice.transport_message.from_string(std.string(text)))
                }
                ws.onBinary { [weak self] _, buffer in
                    guard let self else { return }
                    guard self.withState({ self.generation == attempt }) else { return }
                    var buf = buffer
                    let data = buf.readBytes(length: buf.readableBytes) ?? []
                    var vec = lattice.ByteVector()
                    for byte in data { vec.push_back(byte) }
                    self.triggerMessage(lattice.transport_message.from_binary(vec))
                }
                ws.onClose.whenComplete { [weak self] _ in
                    guard let self else { return }
                    let shouldNotify = self.withState { () -> Bool in
                        guard self.generation == attempt else { return false }
                        self.currentState = .closed
                        self.ws = nil
                        return true
                    }
                    if shouldNotify {
                        self.triggerClose(code: Int(ws.closeCode.map { UInt16(webSocketErrorCode: $0) } ?? 1000), reason: "")
                    }
                }
                return true
            }
            if !admitted {
                _ = ws.close(code: .normalClosure)
                return
            }
            self.triggerOpen()
        }.whenFailure { [weak self] error in
            guard let self else { return }
            let shouldNotify = self.withState { () -> Bool in
                guard self.generation == attempt else { return false }
                self.currentState = .closed
                self.ws = nil
                return true
            }
            if shouldNotify {
                self.triggerError(error.localizedDescription)
                self.triggerClose(code: 1006, reason: error.localizedDescription)
            }
        }
    }

    private func performDisconnect() {
        stateLock.lock(); defer { stateLock.unlock() }
        generation &+= 1
        currentState = .closed
        _ = ws?.close(code: .normalClosure)
        ws = nil
        // Keep the bridge through pause/resume; destruction retires it.
    }

    private func performSend(_ message: lattice.transport_message) {
        let currentWS = withState { ws }
        guard let currentWS else { return }

        if message.msg_type == .text {
            currentWS.send(String(message.as_string()))
        } else {
            // Index loop, NOT Array(...): the CxxConvertibleToCollection
            // conformance for std.vector jumps through a null witness on
            // aarch64 Linux — see CxxBackend.receiveSyncData.
            let vec = message.data
            var bytes = [UInt8]()
            bytes.reserveCapacity(vec.size())
            var i = 0
            while i < vec.size() {
                bytes.append(vec[i])
                i += 1
            }
            currentWS.send(bytes)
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

    deinit {
        // The final callback may release this object on its own event loop.
        // Asynchronous shutdown avoids joining that same thread.
        eventLoopGroup.shutdownGracefully(queue: .global()) { _ in }
    }
}
#endif
