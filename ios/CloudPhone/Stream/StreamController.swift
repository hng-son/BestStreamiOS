import AVFoundation
import CoreMedia
import Foundation
import Network
import QuartzCore
import UIKit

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

/// Dual-Stack Zero-Contention Native Stream Engine (CloudPhone 3.0):
/// - Priority 1/2: Pure UDP (`DirectUdpTransport` with Block XOR-FEC + 2x Reliable Touch) -> zero TCP throttling on 4G/5G!
/// - Priority 3+: Automatic TCP WebSocket (`DirectWebSocket` + isolated `/ctrl` queue) if UDP is blocked.
/// - Video frames enqueue directly onto Apple Silicon `AVSampleBufferDisplayLayer` off Main Thread.
final class StreamController: ObservableObject {
    let deviceKey: String
    let isCustom: Bool

    @Published private(set) var telemetry = StreamTelemetry()

    private var endpoints: [StreamEndpoint]
    private var onTokenExpired: (() -> Void)?

    private var udpTransport: DirectUdpTransport?
    private var mediaSocket: DirectWebSocket?
    private var ctrlSocket: DirectWebSocket?
    private var activeUrl: String = ""
    private var activeRoute: String = ""
    private var stopped = false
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

    init(deviceKey: String, endpoints: [StreamEndpoint], isCustom: Bool, onTokenExpired: (() -> Void)? = nil) {
        self.deviceKey = deviceKey
        self.endpoints = endpoints
        self.isCustom = isCustom
        self.onTokenExpired = onTokenExpired
    }

    private var isLanRoute: Bool {
        activeRoute == "LAN" || activeRoute == "LAN-UDP"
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
                if !self.stopped && !newEndpoints.isEmpty {
                    self.connect(epIndex: 0)
                }
            }
        }
    }

    func startIfNeeded() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.stopped = false
            if self.perfActivity == nil {
                // Force Apple iOS XNU scheduler & silicon clocks to MAX unthrottled real-time performance!
                self.perfActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "CloudPhone Unthrottled Realtime Stream"
                )
            }
            if self.udpTransport != nil || self.mediaSocket != nil { return }
            self.connect(epIndex: 0)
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
            self.requestKeyframeLocked()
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
                self.requestKeyframeLocked()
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
            self.closeTransportsOnly(sendBye: true)
            if !self.stopped {
                self.connect(epIndex: startIndex)
            }
        }
    }

    func resumeFromBackground() {
        videoQueue.async { [weak self] in
            guard let self = self, !self.stopped, self.currentState != .standby else { return }
            self.parser.forceWaitKeyframe()
            if let layer = self.displayBox?.layer {
                DispatchQueue.main.async {
                    layer.flush()
                }
            }
            self.displayBox?.metal?.invalidateDecoder()

            if let udp = self.udpTransport {
                // UDP is stateless & wakes instantly: send fresh HELLO + IDR sync!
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
            self.videoQueue.asyncAfter(deadline: .now() + .milliseconds(600), execute: deadTimer)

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
                    self.requestKeyframeLocked()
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
            guard let self = self, !self.stopped, !self.probingLan, !self.isLanRoute else { return }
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

    // MARK: - Zero-Contention Express Touch & Control

    func sendTouch(action: UInt8, normX: Double, normY: Double, pointerId: Int64) {
        let w = screenW
        let h = screenH
        let pkt = ScrcpyProtocol.encodeTouch(
            action: action,
            normX: normX,
            normY: normY,
            pointerId: pointerId,
            screenW: w,
            screenH: h
        )
        let reliable = (action != ScrcpyProtocol.actionMove)
        if let udp = udpTransport {
            udp.sendControl(pkt, reliable: reliable)
            return
        }
        ctrlQueue.async { [weak self] in
            self?.sendTcpCtrlPacketLocked(pkt)
        }
    }

    func sendKeyPress(_ key: ScrcpyProtocol.Keycode) {
        let down = ScrcpyProtocol.encodeKey(action: ScrcpyProtocol.actionDown, keycode: key.rawValue)
        let up = ScrcpyProtocol.encodeKey(action: ScrcpyProtocol.actionUp, keycode: key.rawValue)
        if let udp = udpTransport {
            udp.sendControl(down, reliable: true)
            udp.sendControl(up, reliable: true)
            return
        }
        ctrlQueue.async { [weak self] in
            self?.sendTcpCtrlPacketLocked(down)
            self?.sendTcpCtrlPacketLocked(up)
        }
    }

    func sendText(_ text: String) {
        let pkts = ScrcpyProtocol.encodeTextOrClipboard(text)
        if let udp = udpTransport {
            for pkt in pkts { udp.sendControl(pkt, reliable: true) }
            return
        }
        ctrlQueue.async { [weak self] in
            for pkt in pkts { self?.sendTcpCtrlPacketLocked(pkt) }
        }
    }

    func sendRotate() {
        let pkt = ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeRotateDevice)
        if let udp = udpTransport {
            udp.sendControl(pkt, reliable: true)
            return
        }
        ctrlQueue.async { [weak self] in
            self?.sendTcpCtrlPacketLocked(pkt)
        }
    }

    func sendScreenPowerMode(on: Bool) {
        let pkt = ScrcpyProtocol.encodeScreenPowerMode(on: on)
        if let udp = udpTransport {
            udp.sendControl(pkt, reliable: true)
            return
        }
        ctrlQueue.async { [weak self] in
            self?.sendTcpCtrlPacketLocked(pkt)
        }
    }

    func requestKeyframe() {
        videoQueue.async { [weak self] in
            self?.requestKeyframeLocked()
        }
    }

    func release() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.stopped = true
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
        guard !stopped, !endpoints.isEmpty else { return }

        let idx = epIndex < endpoints.count ? epIndex : 0
        let ep = endpoints[idx]
        let hasFallback = idx + 1 < endpoints.count

        activeUrl = ep.url
        activeRoute = ep.route
        extTicksSinceLanProbe = 0
        rttPingMs = -1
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

        // Fast-try timeout: 350ms for LAN-UDP, 950ms for WAN-UDP -> automatically falls back to next endpoint!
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
            // Frame lost >1 packet in a FEC group -> lock cleanly onto next live IDR (<=1s), zero green smudges!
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
        }

        sock.onMessage = { [weak self, weak sock] msg in
            guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
            self.fastFallbackWorkItem?.cancel()
            self.fastFallbackWorkItem = nil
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
            let ct = DirectWebSocket(url: url, queue: self.ctrlQueue)
            self.ctrlSocket = ct
            ct.onClose = { [weak self, weak ct] _ in
                guard let self = self, let ct = ct else { return }
                if self.ctrlSocket === ct {
                    self.ctrlSocket = nil
                }
            }
            ct.start()
        }
    }

    private func handleBinaryMessage(_ raw: Data) {
        if raw.count > 10 && raw[0] == 0xA1 && raw[1] == 0x50 {
            if audioWanted {
                LowLatencyAudioEngine.shared.feedAdpcmPacket(raw)
            }
            return
        }

        if raw.count > 2 && raw[0] == 0xA2 {
            let payload = raw.subdata(in: 2..<raw.count)
            let (justStarted, sample) = parser.pushFramedPacket(payload: payload)
            if justStarted {
                onTcpStreamStarted()
            }
            if let s = sample {
                emitSampleDirect(s)
            }
            return
        }

        if raw.count >= 2 && raw.count < 128 && raw[0] == 0x7B,
           let txt = String(data: raw, encoding: .utf8),
           handleJsonText(txt) {
            return
        }

        let (justStarted, samples) = parser.pushRawMessage(raw)
        if justStarted {
            onTcpStreamStarted()
        }
        for s in samples {
            emitSampleDirect(s)
        }
        scheduleTailFlush()
    }

    private func onTcpStreamStarted() {
        retryCount = 0
        hasConnectedOnce = true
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

    private func measureTcpRttPing() {
        guard let sock = mediaSocket, sock.isReady else { return }
        let t0 = CACurrentMediaTime()
        sock.sendPing { [weak self, weak sock] err in
            guard let self = self, let sock = sock, self.mediaSocket === sock, err == nil else { return }
            let ms = (CACurrentMediaTime() - t0) * 1000.0
            if ms >= 0 && ms < 5000 {
                self.rttPingMs = self.rttPingMs < 0 ? ms : (self.rttPingMs * 0.6 + ms * 0.4)
            }
        }
    }

    private func emitSampleDirect(_ sample: ParsedVideoSample) {
        fpsFrames += 1
        var dimsChanged = false
        if sample.width != screenW || sample.height != screenH {
            screenW = sample.width
            screenH = sample.height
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
            layer.flush()
            requestKeyframeLocked()
            if !sample.isKeyframe { return }
        } else if dimsChanged {
            layer.flush()
        } else if !layer.isReadyForMoreMediaData {
            layer.flush()
            if !sample.isKeyframe {
                parser.forceWaitKeyframe()
                return
            }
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
            let reason = (json["reason"] as? String) ?? "Đang khởi động..."
            publishTelemetry { $0.state = .reconnecting; $0.message = reason }
            return true
        }
        if code == 3 {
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
        if stopped || currentState == .error || (currentState == .standby && !wakeWanted) {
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

    private func sendTcpCtrlPacketLocked(_ data: Data) {
        if let ct = ctrlSocket, ct.isReady {
            ct.sendBinary(data)
            return
        }
        videoQueue.async { [weak self] in
            guard let self = self, let m = self.mediaSocket, m.isReady else { return }
            m.sendBinary(data)
        }
    }

    private func requestKeyframeLocked() {
        parser.forceWaitKeyframe()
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
            if self.udpTransport == nil && self.currentState == .streaming && self.statsTickCount % 2 == 1 {
                self.measureTcpRttPing()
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
        udpTransport?.close(sendBye: sendBye)
        udpTransport = nil
        mediaSocket?.close()
        mediaSocket = nil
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
            existing.startIfNeeded()
            return existing
        }
        let ctrl = StreamController(
            deviceKey: deviceKey,
            endpoints: endpoints,
            isCustom: isCustom,
            onTokenExpired: onTokenExpired
        )
        map[deviceKey] = ctrl
        ctrl.startIfNeeded()
        return ctrl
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
        for ctrl in map.values {
            if ctrl.telemetry.state == .reconnecting || ctrl.telemetry.state == .idle {
                ctrl.reconnect(startIndex: 0)
            } else if ctrl.telemetry.state == .streaming && ctrl.telemetry.route != "LAN" && ctrl.telemetry.route != "LAN-UDP" {
                ctrl.probeLanUpgrade()
            }
        }
    }

    func ensureAllAliveOnResume() {
        for ctrl in map.values {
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
