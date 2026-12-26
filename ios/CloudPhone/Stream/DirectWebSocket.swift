import Foundation
import Network

/// Ultra-low-latency WebSocket built directly on Apple `Network.framework` (`NWConnection` + `NWProtocolWebSocket`).
/// - `TCP_NODELAY = true` for immediate 0ms touch & frame delivery.
/// - Default `.bestEffort` serviceClass so home ISP Wi-Fi routers keep full 802.11ac/ax A-MPDU throughput (no DSCP throttling).
final class DirectWebSocket {
    enum Message {
        case data(Data)
        case text(String)
    }

    private let url: URL
    private let queue: DispatchQueue
    private let connection: NWConnection
    private var closed = false

    var onOpen: (() -> Void)?
    var onMessage: ((Message) -> Void)?
    var onClose: ((Error?) -> Void)?

    private(set) var isReady = false

    init(url: URL, queue: DispatchQueue) {
        self.url = url
        self.queue = queue

        let isSecure = (url.scheme?.lowercased() == "wss" || url.scheme?.lowercased() == "https")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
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

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self, !self.closed else { return }
            switch state {
            case .ready:
                self.isReady = true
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

    func sendBinary(_ data: Data) {
        guard !closed, isReady else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "ws-bin", metadata: [meta])
        connection.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    func sendPing(completion: @escaping (Error?) -> Void) {
        guard !closed, isReady else {
            completion(NWError.posix(.ENOTCONN))
            return
        }
        let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
        meta.setPongHandler(queue) { err in
            completion(err)
        }
        let ctx = NWConnection.ContentContext(identifier: "ws-ping", metadata: [meta])
        connection.send(content: Data([1]), contentContext: ctx, isComplete: true, completion: .contentProcessed { err in
            if let err = err {
                completion(err)
            }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        isReady = false
        onOpen = nil
        onMessage = nil
        onClose = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func receiveNext() {
        guard !closed else { return }
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self = self, !self.closed else { return }
            if let err = error {
                self.finish(error: err)
                return
            }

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

            if !self.closed {
                self.receiveNext()
            }
        }
    }

    private func finish(error: Error?) {
        guard !closed else { return }
        closed = true
        isReady = false
        let cb = onClose
        onOpen = nil
        onMessage = nil
        onClose = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        cb?(error)
    }
}
