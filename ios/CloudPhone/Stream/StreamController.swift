import AVFoundation
import CoreMedia
import Foundation
import Network
import QuartzCore
import UIKit
import os

/// Weak wrapper supporting seamless live switch between Apple DCP (`AVSampleBufferDisplayLayer`)
/// and Full-Power Metal GPU CAS (`MetalCasRenderer`)!
final class DisplayLayerBox {
    weak var layer: AVSampleBufferDisplayLayer?
    weak var metal: MetalCasRenderer?
    var useMetal: Bool
    init(layer: AVSampleBufferDisplayLayer, metal: MetalCasRenderer?, useMetal: Bool) {
        self.layer = layer
        self.metal = metal
        self.useMetal = useMetal
    }
}

/// Dual-Stack Zero-Contention Native Stream Engine (CloudPhone 3.3):
/// - Local / Personal (`LAN-UDP`, `WAN-UDP`): Pure UDP with Block XOR-FEC + 2x Reliable Touch on `ctrlQueue`.
/// - Cloud (`Bestmoon` TCP WebSocket):
///   * Zero-hop thread-safe touch send directly on `NWConnection` (bypasses `videoQueue` H.264 parsing!)
///     + smart `12ms` move coalescing & `maxInFlight = 3` backpressure so rapid scrolling never delays taps!
///   * Strict Ping/Pong + touch-response watchdog (auto-reconnects silently on half-open/frozen Cloud proxies).
///   * `waitingForKey` auto-recovery (if Cloud stays stuck waiting for IDR >= 2.2s while P-frames flow, silently reconnects for instant clean IDR).
///   * `StreamSessionPool.focusOnly(_:)` pauses hidden grid previews while fullscreen is open so 100% bandwidth & decoder go to active phone!
final class StreamController: ObservableObject {
    let deviceKey: String
    let isCustom: Bool

    @Published private(set) var telemetry = StreamTelemetry()

    private var endpoints: [StreamEndpoint]
    private var onTokenExpired: (() -> Void)?

    // Lock-protected fast references so touch events bypass `videoQueue` completely!
    private var sockLock = os_unfair_lock_s()
    private var _fastUdp: DirectUdpTransport?
    private var _fastMediaSocket: DirectWebSocket?
    private var _fastCtrlSocket: DirectWebSocket?
    private var _fastScreenW: Int = 720
    private var _fastScreenH: Int = 1280
    private var _fastLastCloudMoveAt: CFTimeInterval = 0
    private var _fastLastCtrlSentAt: CFTimeInterval = 0

    private var udpTransport: DirectUdpTransport?
    private var mediaSocket: DirectWebSocket?
    private var ctrlSocket: DirectWebSocket?
    private var activeUrl: String = ""
    private var activeRoute: String = ""
    private var stopped = false
    private var pausedByFocus = false
    private var retryCount = 0
    private var retryWorkItem: DispatchWorkItem?
    private var fastFallbackWorkItem: DispatchWorkItem?
    private var tailFlushWorkItem: DispatchWorkItem?
    private var statsTimer: DispatchSourceTimer?

    private let videoQueue = DispatchQueue(label: "com.cloudphone.ios.video", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let ctrlQueue = DispatchQueue(label: "com.cloudphone.ios.ctrl", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let parser = H264Parser()
    private var displayBox: DisplayLayerBox?
    private var perfActivity: NSObjectProtocol?

    private var screenW: Int = 720
    private var screenH: Int = 1280
    private var fpsFrames: Int = 0
    private var bytesThisSecond: Int = 0
    private var statsTickCount: Int = 0
    private var extTicksSinceLanProbe: Int = 0
    private var rttPingMs: Double = -1
    private var hasConnectedOnce = false
    private var lastKeyReqAt: CFTimeInterval = 0
    private var lastTokenRefreshAt: CFTimeInterval = 0
    private var audioWanted = false
    private var wakeWanted = false
    private var probingLan = false
    private var currentState: StreamState = .idle

    // Cloud/TCP anti-freeze watchdog state (videoQueue only)
    private var pingInFlightSince: CFTimeInterval = 0
    private var consecutivePingFailures: Int = 0
    private var waitingKeySince: CFTimeInterval = 0
    private var backpressureCount: Int = 0
    private var lastWatchdogLogAt: CFTimeInterval = 0

    init(deviceKey: String, endpoints: [StreamEndpoint], isCustom: Bool, onTokenExpired: (() -> Void)? = nil) {
        self.deviceKey = deviceKey
        self.endpoints = endpoints
        self.isCustom = isCustom
        self.onTokenExpired = onTokenExpired
    }

    private var isLanRoute: Bool {
        activeRoute == "LAN" || activeRoute == "LAN-UDP"
    }

    private func setFastUdp(_ u: DirectUdpTransport?) {
        os_unfair_lock_lock(&sockLock)
        _fastUdp = u
        os_unfair_lock_unlock(&sockLock)
    }

    private func setFastMediaSocket(_ s: DirectWebSocket?) {
        os_unfair_lock_lock(&sockLock)
        _fastMediaSocket = s
        os_unfair_lock_unlock(&sockLock)
    }

    private func setFastCtrlSocket(_ s: DirectWebSocket?) {
        os_unfair_lock_lock(&sockLock)
        _fastCtrlSocket = s
        os_unfair_lock_unlock(&sockLock)
    }

    private func setFastScreenSize(w: Int, h: Int) {
        os_unfair_lock_lock(&sockLock)
        _fastScreenW = w
        _fastScreenH = h
        os_unfair_lock_unlock(&sockLock)
    }

    private func markFastCtrlSent() {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&sockLock)
        _fastLastCtrlSentAt = now
        os_unfair_lock_unlock(&sockLock)
    }

    private func readFastCtrlSent() -> CFTimeInterval {
        os_unfair_lock_lock(&sockLock)
        let t = _fastLastCtrlSentAt
        os_unfair_lock_unlock(&sockLock)
        return t
    }

    private func clearFastCtrlSent() {
        os_unfair_lock_lock(&sockLock)
        _fastLastCtrlSentAt = 0
        os_unfair_lock_unlock(&sockLock)
    }

    func setEndpoints(_ newEndpoints: [StreamEndpoint], onTokenExpired: (() -> Void)? = nil) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            if let cb = onTokenExpired { self.onTokenExpired = cb }
            if self.endpoints == newEndpoints { return }
            self.endpoints = newEndpoints
            let stillValid = newEndpoints.contains { $0.url == self.activeUrl }
            let disconnected = (self.udpTransport == nil && self.mediaSocket == nil)
            if !stillValid || disconnected || self.currentState == .error || self.currentState == .reconnecting {
                self.retryCount = 0
                self.closeTransportsOnly(sendBye: false)
                if !self.stopped && !self.pausedByFocus && !newEndpoints.isEmpty {
                    self.connect(epIndex: 0)
                }
            }
        }
    }

    func startIfNeeded() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.pausedByFocus = false
            self.stopped = false
            if self.perfActivity == nil {
                self.perfActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "CloudPhone Unthrottled Realtime Stream"
                )
            }
            if self.udpTransport != nil || self.mediaSocket != nil { return }
            self.connect(epIndex: 0)
        }
    }

    /// Suspends hidden background preview streams while user focuses another device in Fullscreen.
    func pauseForBackgroundFocus() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            if self.pausedByFocus { return }
            self.pausedByFocus = true
            self.stopped = true
            self.closeTransportsOnly(sendBye: true)
            if let act = self.perfActivity {
                ProcessInfo.processInfo.endActivity(act)
                self.perfActivity = nil
            }
            self.publishTelemetry { t in
                if t.state != .standby {
                    t.state = .idle
                    t.fps = 0
                    t.bitrateKbps = 0
                    t.latencyMs = -1
                }
            }
        }
    }

    func attachDisplay(layer: AVSampleBufferDisplayLayer, metal: MetalCasRenderer?, useMetal: Bool) {
        startIfNeeded()
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.displayBox = DisplayLayerBox(layer: layer, metal: metal, useMetal: useMetal)
            if !useMetal {
                DispatchQueue.main.async {
                    if layer.status == .failed {
                        layer.flush()
                    }
                }
            }
            self.requestKeyframeLocked(sendWireReset: true)
        }
    }

    func setUseMetal(_ useMetal: Bool) {
        videoQueue.async { [weak self] in
            guard let self = self, let box = self.displayBox else { return }
            if box.useMetal != useMetal {
                box.useMetal = useMetal
                if !useMetal {
                    box.metal?.invalidateDecoder()
                }
                self.requestKeyframeLocked(sendWireReset: true)
            }
        }
    }

    func detachDisplayLayerIfMatches(_ layer: AVSampleBufferDisplayLayer) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            if self.displayBox?.layer === layer {
                self.displayBox = nil
            }
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.audioWanted = enabled
            LowLatencyAudioEngine.shared.setLanMode(self.isLanRoute)
            if let udp = self.udpTransport {
                udp.updateFlags(audioWanted: enabled, wakeWanted: self.wakeWanted)
            } else {
                self.sendMedia(ScrcpyProtocol.encodeAudioToggle(enabled: enabled))
            }
        }
    }

    func setWakeWanted(_ wanted: Bool) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.wakeWanted = wanted
            if wanted && self.currentState == .standby {
                if let udp = self.udpTransport {
                    udp.updateFlags(audioWanted: self.audioWanted, wakeWanted: true)
                    udp.sendControl(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeWakeStandby), reliable: true)
                } else if let sock = self.mediaSocket, sock.isReady {
                    self.sendMedia(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeWakeStandby))
                } else {
                    self.pausedByFocus = false
                    self.stopped = false
                    self.connect(epIndex: 0)
                }
            }
        }
    }

    func sendRestoreNormal() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.wakeWanted = false
            self.audioWanted = false
            let pkt = ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeRestoreNormal)
            if let udp = self.udpTransport {
                udp.sendControl(pkt, reliable: true)
            } else {
                self.sendMedia(pkt)
            }
            self.publishTelemetry { t in
                t.state = .standby
                t.message = "Đang ngắt"
            }
        }
    }

    func reconnect(startIndex: Int = 0) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.retryCount = 0
            self.pausedByFocus = false
            self.stopped = false
            self.closeTransportsOnly(sendBye: true)
            self.connect(epIndex: startIndex)
        }
    }

    func resumeFromBackground() {
        videoQueue.async { [weak self] in
            guard let self = self, !self.stopped, !self.pausedByFocus, self.currentState != .standby else { return }
            self.parser.forceWaitKeyframe()
            self.waitingKeySince = CACurrentMediaTime()
            if let layer = self.displayBox?.layer {
                DispatchQueue.main.async {
                    layer.flush()
                }
            }
            self.displayBox?.metal?.invalidateDecoder()

            if let udp = self.udpTransport {
                udp.updateFlags(audioWanted: self.audioWanted, wakeWanted: self.wakeWanted)
                udp.requestCleanIdr()
                return
            }

            guard let sock = self.mediaSocket, sock.isReady else {
                self.retryCount = 0
                self.connect(epIndex: 0)
                return
            }

            var settled = false
            let deadTimer = DispatchWorkItem { [weak self, weak sock] in
                guard !settled else { return }
                settled = true
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                self.retryCount = 0
                self.closeTransportsOnly(sendBye: false)
                if !self.stopped { self.connect(epIndex: 0) }
            }
            self.videoQueue.asyncAfter(deadline: .now() + .milliseconds(700), execute: deadTimer)

            sock.sendPing { [weak self, weak sock] err in
                guard !settled else { return }
                settled = true
                deadTimer.cancel()
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                if err != nil {
                    self.retryCount = 0
                    self.closeTransportsOnly(sendBye: false)
                    if !self.stopped { self.connect(epIndex: 0) }
                } else {
                    self.consecutivePingFailures = 0
                    self.pingInFlightSince = 0
                    self.requestKeyframeLocked(sendWireReset: true)
                    if self.isCustom {
                        self.openCtrlLane(forMediaUrl: self.activeUrl)
                        if self.audioWanted {
                            self.sendMedia(ScrcpyProtocol.encodeAudioToggle(enabled: true))
                        }
                    }
                }
            }
        }
    }

    func sendQualityProfile(_ profile: UInt8) {
        videoQueue.async { [weak self] in
            guard let self = self, self.isCustom else { return }
            self.parser.forceWaitKeyframe()
            self.waitingKeySince = CACurrentMediaTime()
            let pkt = ScrcpyProtocol.encodeQualitySwitch(profile: profile)
            if let udp = self.udpTransport {
                udp.sendControl(pkt, reliable: true)
            } else {
                self.sendMedia(pkt)
            }
        }
    }

    func probeLanUpgrade() {
        videoQueue.async { [weak self] in
            guard let self = self, !self.stopped, !self.pausedByFocus, !self.probingLan, !self.isLanRoute else { return }
            guard let lanEp = self.endpoints.first(where: { $0.route == "LAN-UDP" || $0.route == "LAN" }) else { return }
            self.probingLan = true

            if lanEp.isUdp, let probe = DirectUdpTransport(host: lanEp.udpHost, port: lanEp.udpPort, token: lanEp.udpToken, queue: self.videoQueue, ctrlQueue: self.ctrlQueue) {
                var settled = false
                let timeout = DispatchWorkItem { [weak self] in
                    guard !settled else { return }
                    settled = true
                    probe.close(sendBye: false)
                    self?.probingLan = false
                }
                self.videoQueue.asyncAfter(deadline: .now() + .milliseconds(500), execute: timeout)
                probe.onHelloAck = { [weak self] status, _, _, _ in
                    guard !settled else { return }
                    settled = true
                    timeout.cancel()
                    probe.close(sendBye: true)
                    guard let self = self else { return }
                    self.probingLan = false
                    if status == 0 && !self.stopped && !self.isLanRoute {
                        self.connect(epIndex: 0)
                    }
                }
                probe.onClose = { [weak self] _ in
                    guard !settled else { return }
                    settled = true
                    timeout.cancel()
                    self?.probingLan = false
                }
                probe.start(audioWanted: false, wakeWanted: false)
                return
            }

            guard let url = URL(string: lanEp.url) else { self.probingLan = false; return }
            let probe = DirectWebSocket(url: url, queue: self.videoQueue)
            var settled = false
            let timeout = DispatchWorkItem { [weak self] in
                guard !settled else { return }
                settled = true
                probe.close()
                self?.probingLan = false
            }
            self.videoQueue.asyncAfter(deadline: .now() + .milliseconds(1000), execute: timeout)
            probe.onOpen = { [weak self] in
                guard !settled else { return }
                settled = true
                timeout.cancel()
                probe.close()
                guard let self = self else { return }
                self.probingLan = false
                if !self.stopped && !self.isLanRoute {
                    self.connect(epIndex: 0)
                }
            }
            probe.onClose = { [weak self] _ in
                guard !settled else { return }
                settled = true
                timeout.cancel()
                self?.probingLan = false
            }
            probe.start()
        }
    }

    // MARK: - Zero-Contention Express Touch & Control (Zero `videoQueue` bounce!)

    func sendTouch(action: UInt8, normX: Double, normY: Double, pointerId: Int64) {
        let now = CACurrentMediaTime()
        os_unfair_lock_lock(&sockLock)
        let udp = _fastUdp
        let ctrlSock = _fastCtrlSocket
        let mediaSock = _fastMediaSocket
        let w = _fastScreenW
        let h = _fastScreenH
        let isCloudMove = (!isCustom && udp == nil && action == ScrcpyProtocol.actionMove)
        if isCloudMove {
            // Coalesce Cloud TCP MOVE gently (~80Hz / 12ms) so fast scrolling never clogs proxy TCP buffers!
            if now - _fastLastCloudMoveAt < 0.012 {
                os_unfair_lock_unlock(&sockLock)
                return
            }
            _fastLastCloudMoveAt = now
        }
        if action == ScrcpyProtocol.actionDown {
            _fastLastCtrlSentAt = now
        }
        os_unfair_lock_unlock(&sockLock)

        let pkt = ScrcpyProtocol.encodeTouch(
            action: action,
            normX: normX,
            normY: normY,
            pointerId: pointerId,
            screenW: w,
            screenH: h
        )
        if let udp = udp {
            udp.sendControl(pkt, reliable: action != ScrcpyProtocol.actionMove)
            return
        }
        let target: DirectWebSocket? = (ctrlSock?.isReady == true) ? ctrlSock : mediaSock
        guard let sock = target, sock.isReady else { return }
        if isCloudMove {
            sock.sendMoveBinary(pkt, maxInFlight: 3)
        } else {
            // Direct thread-safe NWConnection send — ZERO bounce behind videoQueue H.264 parsing!
            sock.sendBinary(pkt)
        }
    }

    func sendKeyPress(_ key: ScrcpyProtocol.Keycode) {
        let down = ScrcpyProtocol.encodeKey(action: ScrcpyProtocol.actionDown, keycode: key.rawValue)
        let up = ScrcpyProtocol.encodeKey(action: ScrcpyProtocol.actionUp, keycode: key.rawValue)
        markFastCtrlSent()
        sendPriorityControl(down, reliable: true)
        sendPriorityControl(up, reliable: true)
    }

    func sendText(_ text: String) {
        let pkts = ScrcpyProtocol.encodeTextOrClipboard(text)
        markFastCtrlSent()
        for pkt in pkts {
            sendPriorityControl(pkt, reliable: true)
        }
    }

    func sendRotate() {
        markFastCtrlSent()
        sendPriorityControl(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeRotateDevice), reliable: true)
    }

    func sendScreenPowerMode(on: Bool) {
        sendPriorityControl(ScrcpyProtocol.encodeScreenPowerMode(on: on), reliable: true)
    }

    private func sendPriorityControl(_ pkt: Data, reliable: Bool) {
        os_unfair_lock_lock(&sockLock)
        let udp = _fastUdp
        let ctrlSock = _fastCtrlSocket
        let mediaSock = _fastMediaSocket
        os_unfair_lock_unlock(&sockLock)

        if let udp = udp {
            udp.sendControl(pkt, reliable: reliable)
            return
        }
        let target: DirectWebSocket? = (ctrlSock?.isReady == true) ? ctrlSock : mediaSock
        target?.sendBinary(pkt)
    }

    func requestKeyframe() {
        videoQueue.async { [weak self] in
            self?.requestKeyframeLocked(sendWireReset: true)
        }
    }

    func release() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.stopped = true
            self.pausedByFocus = false
            self.closeTransportsOnly(sendBye: true)
            if let act = self.perfActivity {
                ProcessInfo.processInfo.endActivity(act)
                self.perfActivity = nil
            }
            self.displayBox = nil
        }
    }

    // MARK: - Internal Connection Logic (videoQueue)

    private func connect(epIndex: Int) {
        clearTimers()
        closeTransportsOnly(sendBye: false)
        guard !stopped, !pausedByFocus, !endpoints.isEmpty else { return }

        let idx = epIndex < endpoints.count ? epIndex : 0
        let ep = endpoints[idx]
        let hasFallback = idx + 1 < endpoints.count

        activeUrl = ep.url
        activeRoute = ep.route
        extTicksSinceLanProbe = 0
        rttPingMs = -1
        pingInFlightSince = 0
        consecutivePingFailures = 0
        waitingKeySince = 0
        backpressureCount = 0
        clearFastCtrlSent()
        parser.reset()
        LowLatencyAudioEngine.shared.setLanMode(ep.route == "LAN" || ep.route == "LAN-UDP")

        publishTelemetry { t in
            t.state = self.hasConnectedOnce ? .reconnecting : .connecting
            t.message = ""
            t.route = ep.route
        }

        if ep.isUdp {
            connectUdp(ep: ep, epIndex: idx, hasFallback: hasFallback)
        } else {
            connectTcpWebSocket(ep: ep, epIndex: idx, hasFallback: hasFallback)
        }
    }

    private func connectUdp(ep: StreamEndpoint, epIndex: Int, hasFallback: Bool) {
        guard let udp = DirectUdpTransport(host: ep.udpHost, port: ep.udpPort, token: ep.udpToken, queue: videoQueue, ctrlQueue: ctrlQueue) else {
            if hasFallback { connect(epIndex: epIndex + 1) }
            return
        }
        udpTransport = udp
        setFastUdp(udp)

        if hasFallback {
            let ms = (ep.route == "LAN-UDP") ? 350 : 950
            let item = DispatchWorkItem { [weak self, weak udp] in
                guard let self = self, let udp = udp, self.udpTransport === udp else { return }
                if !udp.isAuthed {
                    self.closeTransportsOnly(sendBye: false)
                    self.connect(epIndex: epIndex + 1)
                }
            }
            fastFallbackWorkItem = item
            videoQueue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
        }

        udp.onHelloAck = { [weak self, weak udp] status, rttMs, w, h in
            guard let self = self, let udp = udp, self.udpTransport === udp else { return }
            self.fastFallbackWorkItem?.cancel()
            self.fastFallbackWorkItem = nil

            if rttMs >= 0 {
                self.rttPingMs = self.rttPingMs < 0 ? rttMs : (self.rttPingMs * 0.6 + rttMs * 0.4)
            }
            if w >= 64 && h >= 64 && (w != self.screenW || h != self.screenH) {
                self.screenW = w
                self.screenH = h
                self.setFastScreenSize(w: w, h: h)
                self.publishTelemetry { t in
                    t.videoWidth = w
                    t.videoHeight = h
                }
            }

            switch status {
            case 0:
                if self.currentState != .streaming {
                    self.retryCount = 0
                    self.hasConnectedOnce = true
                    self.publishTelemetry { t in
                        t.state = .streaming
                        t.message = ""
                        t.hasConnectedOnce = true
                        t.route = ep.route
                    }
                }
            case 1:
                self.publishTelemetry { $0.state = .error; $0.message = "Sai mã truy cập máy riêng" }
                self.closeTransportsOnly(sendBye: false)
            case 2:
                self.publishTelemetry { $0.state = .reconnecting; $0.message = "Đang khởi động..." }
            case 3:
                if self.wakeWanted {
                    udp.updateFlags(audioWanted: self.audioWanted, wakeWanted: true)
                    self.publishTelemetry { $0.state = .connecting; $0.message = "" }
                } else {
                    self.publishTelemetry { $0.state = .standby; $0.message = "Đang ngắt" }
                }
            default:
                break
            }
        }

        udp.onBytesReceived = { [weak self] count in
            self?.bytesThisSecond += count
        }

        udp.onAudioPacket = { [weak self] adpcm in
            guard let self = self, self.audioWanted else { return }
            LowLatencyAudioEngine.shared.feedAdpcmPacket(adpcm)
        }

        udp.onFrameDropped = { [weak self] in
            self?.parser.forceWaitKeyframe()
        }

        udp.onVideoFrame = { [weak self, weak udp] _, payload in
            guard let self = self, let udp = udp, self.udpTransport === udp else { return }
            let (justStarted, sample) = self.parser.pushFramedPacket(payload: payload)
            if justStarted {
                self.retryCount = 0
                self.hasConnectedOnce = true
                self.publishTelemetry { t in
                    t.state = .streaming
                    t.message = ""
                    t.hasConnectedOnce = true
                    t.route = ep.route
                }
            }
            if let s = sample {
                self.emitSampleDirect(s)
            }
        }

        udp.onClose = { [weak self, weak udp] _ in
            guard let self = self, let udp = udp, self.udpTransport === udp else { return }
            if !udp.isAuthed && hasFallback {
                self.closeTransportsOnly(sendBye: false)
                self.connect(epIndex: epIndex + 1)
                return
            }
            self.handleTransportClosed()
        }

        startStatsTimer()
        udp.start(audioWanted: audioWanted, wakeWanted: wakeWanted)
    }

    private func connectTcpWebSocket(ep: StreamEndpoint, epIndex: Int, hasFallback: Bool) {
        let isLanFastTry = (ep.route == "LAN" && hasFallback)
        guard let url = URL(string: ep.url) else {
            if hasFallback {
                connect(epIndex: epIndex + 1)
            } else {
                publishTelemetry { $0.state = .error; $0.message = "Link stream không hợp lệ" }
            }
            return
        }

        let sock = DirectWebSocket(url: url, queue: videoQueue)
        mediaSocket = sock
        setFastMediaSocket(sock)

        if isLanFastTry {
            let item = DispatchWorkItem { [weak self, weak sock] in
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                if !self.parser.streamingStarted {
                    self.closeTransportsOnly(sendBye: false)
                    self.connect(epIndex: epIndex + 1)
                }
            }
            fastFallbackWorkItem = item
            videoQueue.asyncAfter(deadline: .now() + .milliseconds(700), execute: item)
        } else if !isCustom {
            // Bestmoon Cloud initial handshake timeout: if proxy accepts TCP/WS or hangs silently > 8s with 0 video, reconnect!
            let item = DispatchWorkItem { [weak self, weak sock] in
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                if !self.parser.streamingStarted && self.currentState != .error && self.currentState != .standby {
                    self.handleTransportClosed()
                }
            }
            fastFallbackWorkItem = item
            videoQueue.asyncAfter(deadline: .now() + .milliseconds(8000), execute: item)
        }

        sock.onMessage = { [weak self, weak sock] msg in
            guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
            self.consecutivePingFailures = 0
            switch msg {
            case .text(let txt):
                _ = self.handleJsonText(txt)
            case .data(let data):
                self.bytesThisSecond += data.count
                self.handleBinaryMessage(data)
            }
        }

        sock.onClose = { [weak self, weak sock] _ in
            guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
            if !self.parser.streamingStarted && isLanFastTry && hasFallback {
                self.closeTransportsOnly(sendBye: false)
                self.connect(epIndex: epIndex + 1)
                return
            }
            self.handleTransportClosed()
        }

        startStatsTimer()
        sock.start()
    }

    private func openCtrlLane(forMediaUrl mediaUrl: String) {
        guard isCustom, mediaUrl.contains("/ws"),
              let url = URL(string: mediaUrl.replacingOccurrences(of: "/ws", with: "/ctrl")) else { return }
        ctrlQueue.async { [weak self] in
            guard let self = self else { return }
            self.ctrlSocket?.close()
            self.ctrlSocket = nil
            self.setFastCtrlSocket(nil)
            let ct = DirectWebSocket(url: url, queue: self.ctrlQueue)
            self.ctrlSocket = ct
            self.setFastCtrlSocket(ct)
            ct.onClose = { [weak self, weak ct] _ in
                guard let self = self, let ct = ct else { return }
                if self.ctrlSocket === ct {
                    self.ctrlSocket = nil
                    self.setFastCtrlSocket(nil)
                }
            }
            ct.start()
        }
    }

    private func handleBinaryMessage(_ raw: Data) {
        guard !raw.isEmpty else { return }
        let base = raw.startIndex
        let b0 = raw[base]

        if raw.count > 10 && b0 == 0xA1 && raw[base + 1] == 0x50 {
            if audioWanted {
                LowLatencyAudioEngine.shared.feedAdpcmPacket(raw)
            }
            return
        }

        if raw.count > 2 && b0 == 0xA2 {
            fastFallbackWorkItem?.cancel()
            fastFallbackWorkItem = nil
            let payload = raw.subdata(in: (base + 2)..<(base + raw.count))
            let (justStarted, sample) = parser.pushFramedPacket(payload: payload)
            if justStarted {
                onTcpStreamStarted()
            }
            if let s = sample {
                emitSampleDirect(s)
            }
            return
        }

        if raw.count >= 2 && raw.count < 128 && b0 == 0x7B,
           let txt = String(data: raw, encoding: .utf8),
           handleJsonText(txt) {
            return
        }

        let (justStarted, samples) = parser.pushRawMessage(raw)
        if justStarted {
            fastFallbackWorkItem?.cancel()
            fastFallbackWorkItem = nil
            onTcpStreamStarted()
        }
        for s in samples {
            emitSampleDirect(s)
        }
        if parser.isWaitingForKeyframe && waitingKeySince == 0 {
            waitingKeySince = CACurrentMediaTime()
        }
        scheduleTailFlush()
    }

    private func onTcpStreamStarted() {
        retryCount = 0
        hasConnectedOnce = true
        consecutivePingFailures = 0
        pingInFlightSince = 0
        LowLatencyAudioEngine.shared.setLanMode(isLanRoute)
        publishTelemetry { t in
            t.state = .streaming
            t.message = ""
            t.hasConnectedOnce = true
            t.route = self.activeRoute
        }
        if isCustom {
            openCtrlLane(forMediaUrl: activeUrl)
            if audioWanted {
                sendMedia(ScrcpyProtocol.encodeAudioToggle(enabled: true))
            }
        } else {
            sendMedia(ScrcpyProtocol.encodeVideoSettings())
        }
    }

    private func runTcpWatchdogTick() {
        guard let sock = mediaSocket, sock.isReady else { return }
        let now = CACurrentMediaTime()

        // 1. Detect hung `waitingForKey` on Bestmoon Cloud (e.g. server ignored opcode 17 or decoder reset loop)
        if !isCustom && parser.isWaitingForKeyframe {
            if waitingKeySince == 0 {
                waitingKeySince = now
            } else if now - waitingKeySince >= 2.2 && (parser.droppedWhileWaiting >= 6 || bytesThisSecond > 0) {
                waitingKeySince = 0
                if now - lastWatchdogLogAt >= 2.0 {
                    lastWatchdogLogAt = now
                    handleTransportClosed()
                }
                return
            }
        } else {
            waitingKeySince = 0
        }

        // 2. Check if an in-flight Ping timed out (> 3.5s)
        if pingInFlightSince > 0 && now - pingInFlightSince >= 3.5 {
            pingInFlightSince = 0
            consecutivePingFailures += 1
            if consecutivePingFailures >= 2 || (now - sock.lastAnyRxAt >= 6.5) {
                handleTransportClosed()
                return
            }
        }

        // 3. Touch-response probe: if user tapped and zero bytes/pongs arrived in >= 2.5s, ping right away
        let lastTap = readFastCtrlSent()
        let needTouchProbe = (lastTap > 0 && sock.lastAnyRxAt < lastTap && (now - lastTap) >= 2.5)
        let needPeriodicPing = (statsTickCount % 2 == 1)

        if pingInFlightSince == 0 && (needTouchProbe || needPeriodicPing) {
            pingInFlightSince = now
            let t0 = now
            sock.sendPing { [weak self, weak sock] err in
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                self.pingInFlightSince = 0
                if let _ = err {
                    self.consecutivePingFailures += 1
                    if self.consecutivePingFailures >= 2 {
                        self.handleTransportClosed()
                    }
                    return
                }
                self.consecutivePingFailures = 0
                let ms = (CACurrentMediaTime() - t0) * 1000.0
                if ms >= 0 && ms < 5000 {
                    self.rttPingMs = self.rttPingMs < 0 ? ms : (self.rttPingMs * 0.6 + ms * 0.4)
                }
            }
        }

        // 4. Hard silent-proxy stall fallback: nothing at all received (no video, no text, no pong) for >= 8.0s
        if currentState == .streaming && (now - sock.lastAnyRxAt) >= 8.0 {
            handleTransportClosed()
        }
    }

    private func emitSampleDirect(_ sample: ParsedVideoSample) {
        fpsFrames += 1
        if sample.isKeyframe {
            waitingKeySince = 0
        }
        var dimsChanged = false
        if sample.width != screenW || sample.height != screenH {
            screenW = sample.width
            screenH = sample.height
            setFastScreenSize(w: sample.width, h: sample.height)
            dimsChanged = true
            publishTelemetry { t in
                t.videoWidth = sample.width
                t.videoHeight = sample.height
            }
        }

        guard let box = displayBox else { return }
        if box.useMetal, let metal = box.metal {
            metal.enqueueSample(sample) { [weak self] in
                self?.requestKeyframe()
            }
            return
        }
        guard let layer = box.layer else { return }
        if layer.status == .failed {
            backpressureCount = 0
            layer.flush()
            requestKeyframeLocked(sendWireReset: true)
            if !sample.isKeyframe { return }
        } else if dimsChanged {
            backpressureCount = 0
            layer.flush()
        } else if !layer.isReadyForMoreMediaData {
            backpressureCount += 1
            let limit = isCustom ? 2 : 6
            if backpressureCount >= limit {
                backpressureCount = 0
                layer.flush()
                if !sample.isKeyframe {
                    parser.forceWaitKeyframe()
                    waitingKeySince = CACurrentMediaTime()
                    return
                }
            } else {
                return
            }
        } else {
            backpressureCount = 0
        }
        layer.enqueue(sample.sampleBuffer)
    }

    private func scheduleTailFlush() {
        tailFlushWorkItem?.cancel()
        tailFlushWorkItem = nil
        guard let ms = parser.recommendedFlushDelayMs() else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.tailFlushWorkItem = nil
            if let s = self.parser.flushTail() {
                self.emitSampleDirect(s)
            }
        }
        tailFlushWorkItem = item
        videoQueue.asyncAfter(deadline: .now() + .milliseconds(ms), execute: item)
    }

    private func handleJsonText(_ txt: String) -> Bool {
        guard let data = txt.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let code = json["code"] as? Int else {
            return false
        }
        if code == 1 { return true }
        if code == 2 {
            fastFallbackWorkItem?.cancel()
            fastFallbackWorkItem = nil
            let reason = (json["reason"] as? String) ?? "Đang khởi động..."
            publishTelemetry { $0.state = .reconnecting; $0.message = reason }
            return true
        }
        if code == 3 {
            fastFallbackWorkItem?.cancel()
            fastFallbackWorkItem = nil
            if wakeWanted {
                sendMedia(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeWakeStandby))
                publishTelemetry { $0.state = .connecting; $0.message = "" }
            } else {
                publishTelemetry { $0.state = .standby; $0.message = "Đang ngắt" }
            }
            return true
        }
        if code == 10 {
            wakeWanted = false
            publishTelemetry { $0.state = .standby; $0.message = "Đang ngắt" }
            closeTransportsOnly(sendBye: false)
            return true
        }
        if !parser.streamingStarted {
            let now = CACurrentMediaTime()
            if !isCustom, let cb = onTokenExpired, now - lastTokenRefreshAt > 15 {
                lastTokenRefreshAt = now
                publishTelemetry { $0.state = .reconnecting; $0.message = "" }
                closeTransportsOnly(sendBye: false)
                DispatchQueue.main.async { cb() }
                return true
            }
            let msg = (json["message"] as? String) ?? "Phiên stream hết hạn"
            publishTelemetry { $0.state = .error; $0.message = msg }
            closeTransportsOnly(sendBye: false)
        }
        return true
    }

    private func handleTransportClosed() {
        closeTransportsOnly(sendBye: false)
        if stopped || pausedByFocus || currentState == .error || (currentState == .standby && !wakeWanted) {
            return
        }
        let delays = [180, 450, 900, 1800, 3200]
        let waitMs = delays[min(retryCount, delays.count - 1)]
        retryCount += 1
        publishTelemetry { $0.state = .reconnecting; $0.message = "" }
        let item = DispatchWorkItem { [weak self] in
            self?.connect(epIndex: 0)
        }
        retryWorkItem = item
        videoQueue.asyncAfter(deadline: .now() + .milliseconds(waitMs), execute: item)
    }

    private func sendMedia(_ data: Data) {
        mediaSocket?.sendBinary(data)
    }

    private func requestKeyframeLocked(sendWireReset: Bool) {
        parser.forceWaitKeyframe()
        if waitingKeySince == 0 {
            waitingKeySince = CACurrentMediaTime()
        }
        guard sendWireReset else { return }
        let now = CACurrentMediaTime()
        if now - lastKeyReqAt >= 0.45 {
            lastKeyReqAt = now
            if let udp = udpTransport {
                udp.requestCleanIdr()
            } else {
                sendMedia(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeResetVideo))
            }
        }
    }

    private func startStatsTimer() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.statsTickCount += 1
            let fps = self.fpsFrames
            self.fpsFrames = 0
            let kbps = (self.bytesThisSecond * 8) / 1000
            self.bytesThisSecond = 0
            if self.udpTransport == nil && self.currentState == .streaming {
                self.runTcpWatchdogTick()
            }
            let lat = self.rttPingMs >= 0 ? Int(self.rttPingMs.rounded()) : -1
            self.publishTelemetry { t in
                t.fps = fps
                t.bitrateKbps = kbps
                t.latencyMs = lat
            }

            if self.isCustom && !self.isLanRoute && self.currentState == .streaming {
                self.extTicksSinceLanProbe += 1
                if self.extTicksSinceLanProbe >= 10 {
                    self.extTicksSinceLanProbe = 0
                    self.probeLanUpgrade()
                }
            }
        }
        statsTimer = timer
        timer.resume()
    }

    private func clearTimers() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
        fastFallbackWorkItem?.cancel()
        fastFallbackWorkItem = nil
        tailFlushWorkItem?.cancel()
        tailFlushWorkItem = nil
        statsTimer?.cancel()
        statsTimer = nil
    }

    private func closeTransportsOnly(sendBye: Bool) {
        clearTimers()
        pingInFlightSince = 0
        consecutivePingFailures = 0
        waitingKeySince = 0
        backpressureCount = 0

        let oldUdp = udpTransport
        let oldMedia = mediaSocket
        udpTransport = nil
        mediaSocket = nil
        setFastUdp(nil)
        setFastMediaSocket(nil)
        setFastCtrlSocket(nil)

        oldUdp?.close(sendBye: sendBye)
        oldMedia?.close()
        ctrlQueue.async { [weak self] in
            self?.ctrlSocket?.close()
            self?.ctrlSocket = nil
        }
    }

    private func publishTelemetry(_ mutate: @escaping (inout StreamTelemetry) -> Void) {
        var probe = StreamTelemetry()
        probe.state = currentState
        mutate(&probe)
        currentState = probe.state
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var copy = self.telemetry
            mutate(&copy)
            if copy != self.telemetry {
                self.telemetry = copy
            }
        }
    }
}

final class StreamSessionPool {
    static let shared = StreamSessionPool()

    private var map: [String: StreamController] = [:]
    private var focusedKey: String? = nil
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.cloudphone.ios.net")

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            DispatchQueue.main.async {
                self?.onNetworkChanged()
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func acquire(
        deviceKey: String,
        endpoints: [StreamEndpoint],
        isCustom: Bool,
        onTokenExpired: (() -> Void)? = nil
    ) -> StreamController {
        if let existing = map[deviceKey] {
            existing.setEndpoints(endpoints, onTokenExpired: onTokenExpired)
            if focusedKey == nil || focusedKey == deviceKey {
                existing.startIfNeeded()
            }
            return existing
        }
        let ctrl = StreamController(
            deviceKey: deviceKey,
            endpoints: endpoints,
            isCustom: isCustom,
            onTokenExpired: onTokenExpired
        )
        map[deviceKey] = ctrl
        if focusedKey == nil || focusedKey == deviceKey {
            ctrl.startIfNeeded()
        }
        return ctrl
    }

    /// Pauses ALL other hidden preview streams when user opens a device in Fullscreen!
    func focusOnly(_ key: String) {
        focusedKey = key
        for (k, ctrl) in map {
            if k == key {
                ctrl.startIfNeeded()
            } else {
                ctrl.pauseForBackgroundFocus()
            }
        }
    }

    func clearFocus() {
        focusedKey = nil
    }

    func pauseAll() {
        for ctrl in map.values {
            ctrl.pauseForBackgroundFocus()
        }
    }

    func updateIfExists(deviceKey: String, endpoints: [StreamEndpoint]) {
        map[deviceKey]?.setEndpoints(endpoints)
    }

    func pruneToKeys(_ activeKeys: Set<String>) {
        for (k, ctrl) in map where !activeKeys.contains(k) {
            ctrl.release()
            map.removeValue(forKey: k)
        }
    }

    func onNetworkChanged() {
        for (k, ctrl) in map {
            if let fk = focusedKey, fk != k { continue }
            if ctrl.telemetry.state == .reconnecting || ctrl.telemetry.state == .idle {
                ctrl.reconnect(startIndex: 0)
            } else if ctrl.telemetry.state == .streaming && ctrl.telemetry.route != "LAN" && ctrl.telemetry.route != "LAN-UDP" {
                ctrl.probeLanUpgrade()
            }
        }
    }

    func ensureAllAliveOnResume() {
        for (k, ctrl) in map {
            if let fk = focusedKey, fk != k { continue }
            if ctrl.telemetry.state == .standby { continue }
            if ctrl.telemetry.state == .reconnecting || ctrl.telemetry.state == .idle {
                ctrl.reconnect(startIndex: 0)
            } else if ctrl.telemetry.state == .streaming {
                ctrl.resumeFromBackground()
                if ctrl.telemetry.route != "LAN" && ctrl.telemetry.route != "LAN-UDP" {
                    ctrl.probeLanUpgrade()
                }
            }
        }
    }
}
