import Foundation
import Network
import QuartzCore
import os

/// Ultra-low-latency thread-safe WebSocket built directly on Apple `Network.framework` (`NWConnection` + `NWProtocolWebSocket`).
/// - `TCP_NODELAY = true` for immediate 0ms touch & frame delivery.
/// - Thread-safe `sendBinary` / `sendMoveBinary` so touch packets fire straight from `ctrlQueue` with ZERO `videoQueue` bounce!
/// - Tracks `lastAnyRxAt` across `.binary`, `.text`, and `.pong` for strict half-open proxy freeze detection.
final class DirectWebSocket {
    enum Message {
        case data(Data)
        case text(String)
    }

    private let url: URL
    private let queue: DispatchQueue
    private let connection: NWConnection

    private var lock = os_unfair_lock_s()
    private var closed = false
    private var ready = false
    private var pendingMoves: Int = 0
    private var _lastAnyRxAt: CFTimeInterval = 0

    var onOpen: (() -> Void)?
    var onMessage: ((Message) -> Void)?
    var onClose: ((Error?) -> Void)?

    var isReady: Bool {
        os_unfair_lock_lock(&lock)
        let r = ready && !closed
        os_unfair_lock_unlock(&lock)
        return r
    }

    var lastAnyRxAt: CFTimeInterval {
        os_unfair_lock_lock(&lock)
        let t = _lastAnyRxAt
        os_unfair_lock_unlock(&lock)
        return t
    }

    init(url: URL, queue: DispatchQueue) {
        self.url = url
        self.queue = queue

        let isSecure = (url.scheme?.lowercased() == "wss" || url.scheme?.lowercased() == "https")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 8

        let tls: NWProtocolTLS.Options? = isSecure ? NWProtocolTLS.Options() : nil
        let params = NWParameters(tls: tls, tcp: tcp)
        params.serviceClass = .bestEffort

        let wsOpts = NWProtocolWebSocket.Options()
        wsOpts.autoReplyPing = true
        wsOpts.maximumMessageSize = 8 * 1024 * 1024
        params.defaultProtocolStack.applicationProtocols.insert(wsOpts, at: 0)

        self.connection = NWConnection(to: .url(url), using: params)
    }

    private func markRxNow() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&lock)
        _lastAnyRxAt = now
        os_unfair_lock_unlock(&lock)
    }

    func start() {
        markRxNow()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                let now = CACurrentMediaTime()
                os_unfair_lock_lock(&self.lock)
                if self.closed {
                    os_unfair_lock_unlock(&self.lock)
                    return
                }
                self.ready = true
                self._lastAnyRxAt = now
                os_unfair_lock_unlock(&self.lock)
                self.onOpen?()
                self.receiveNext()
            case .failed(let err):
                self.finish(error: err)
            case .cancelled:
                self.finish(error: nil)
            case .waiting(let err):
                if case .posix(let code) = err,
                   code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH || code == .ETIMEDOUT {
                    self.finish(error: err)
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Thread-safe priority send (never dropped; safe to call straight from `ctrlQueue` or `videoQueue`).
    func sendBinary(_ data: Data) {
        os_unfair_lock_lock(&lock)
        let ok = ready && !closed
        os_unfair_lock_unlock(&lock)
        guard ok else { return }

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "ws-bin", metadata: [meta])
        connection.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    /// Thread-safe backpressure-capped send for high-frequency `ACTION_MOVE` events over WAN/Cloud TCP.
    /// Prevents flooding cloud proxy input buffers when scrolling fast while keeping DOWN/UP instant!
    func sendMoveBinary(_ data: Data, maxInFlight: Int = 3) {
        os_unfair_lock_lock(&lock)
        guard ready && !closed && pendingMoves < maxInFlight else {
            os_unfair_lock_unlock(&lock)
            return
        }
        pendingMoves += 1
        os_unfair_lock_unlock(&lock)

        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "ws-move", metadata: [meta])
        connection.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.lock)
            if self.pendingMoves > 0 { self.pendingMoves -= 1 }
            os_unfair_lock_unlock(&self.lock)
        })
    }

    /// Single-fire WebSocket Ping with guaranteed heap-stable lock, single completion call, and `lastAnyRxAt` refresh.
    func sendPing(completion: @escaping (Error?) -> Void) {
        guard isReady else {
            completion(NWError.posix(.ENOTCONN))
            return
        }
        final class PingOnceBox {
            private var lock = os_unfair_lock_s()
            private var done = false
            func tryFire() -> Bool {
                os_unfair_lock_lock(&lock)
                defer { os_unfair_lock_unlock(&lock) }
                if done { return false }
                done = true
                return true
            }
        }
        let once = PingOnceBox()
        let finishOnce: (Error?) -> Void = { [weak self] err in
            guard once.tryFire() else { return }
            if err == nil {
                self?.markRxNow()
            }
            completion(err)
        }

        let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
        meta.setPongHandler(queue) { err in
            finishOnce(err)
        }
        let ctx = NWConnection.ContentContext(identifier: "ws-ping", metadata: [meta])
        connection.send(content: Data([1]), contentContext: ctx, isComplete: true, completion: .contentProcessed { err in
            if let err = err {
                finishOnce(err)
            }
        })
    }

    func close() {
        os_unfair_lock_lock(&lock)
        if closed {
            os_unfair_lock_unlock(&lock)
            return
        }
        closed = true
        ready = false
        pendingMoves = 0
        os_unfair_lock_unlock(&lock)

        onOpen = nil
        onMessage = nil
        onClose = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func receiveNext() {
        os_unfair_lock_lock(&lock)
        let isClosed = closed
        os_unfair_lock_unlock(&lock)
        guard !isClosed else { return }

        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self = self else { return }
            os_unfair_lock_lock(&self.lock)
            let isClosedNow = self.closed
            os_unfair_lock_unlock(&self.lock)
            guard !isClosedNow else { return }

            if let err = error {
                self.finish(error: err)
                return
            }

            self.markRxNow()

            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch meta.opcode {
                case .binary:
                    if let d = data, !d.isEmpty {
                        self.onMessage?(.data(d))
                    }
                case .text:
                    if let d = data, let s = String(data: d, encoding: .utf8) {
                        self.onMessage?(.text(s))
                    }
                case .close:
                    self.finish(error: nil)
                    return
                default:
                    break
                }
            } else if let d = data, !d.isEmpty {
                self.onMessage?(.data(d))
            }

            os_unfair_lock_lock(&self.lock)
            let stillOpen = !self.closed
            os_unfair_lock_unlock(&self.lock)
            if stillOpen {
                self.receiveNext()
            }
        }
    }

    private func finish(error: Error?) {
        os_unfair_lock_lock(&lock)
        if closed {
            os_unfair_lock_unlock(&lock)
            return
        }
        closed = true
        ready = false
        pendingMoves = 0
        os_unfair_lock_unlock(&lock)

        let cb = onClose
        onOpen = nil
        onMessage = nil
        onClose = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        cb?(error)
    }
}
