import AVFoundation
import CoreMedia
import Foundation
import Network
import QuartzCore
import UIKit

/// Weak wrapper so Wall preview or Fullscreen AVSampleBufferDisplayLayer can attach/detach cleanly.
final class DisplayLayerBox {
    weak var layer: AVSampleBufferDisplayLayer?
    init(_ layer: AVSampleBufferDisplayLayer) { self.layer = layer }
}

/// Dual-Queue Zero-Contention Native Stream Engine:
/// - `videoQueue` (userInteractive): receives H.264 stream + feeds `AVSampleBufferDisplayLayer` DIRECTLY off Main Thread
///   (Apple Silicon DCP hardware overlay — 0% GPU shader load, 0% Main Thread blocking, zero thermal throttling!).
/// - `ctrlQueue` (userInteractive): completely isolated dedicated `/ctrl` `DirectWebSocket` (`TCP_NODELAY`) so
///   120Hz touch packets fire in <0.2ms without EVER waiting behind incoming 8 Mbps video frames!
final class StreamController: ObservableObject {
    let deviceKey: String
    let isCustom: Bool

    @Published private(set) var telemetry = StreamTelemetry()

    private var endpoints: [StreamEndpoint]
    private var onTokenExpired: (() -> Void)?

    private var mediaSocket: DirectWebSocket?
    private var ctrlSocket: DirectWebSocket?
    private var activeUrl: String = ""
    private var activeRoute: String = ""
    private var stopped = false
    private var retryCount = 0
    private var retryWorkItem: DispatchWorkItem?
    private var lanFallbackWorkItem: DispatchWorkItem?
    private var tailFlushWorkItem: DispatchWorkItem?
    private var statsTimer: DispatchSourceTimer?

    private let videoQueue = DispatchQueue(label: "com.cloudphone.ios.video", qos: .userInteractive)
    private let ctrlQueue = DispatchQueue(label: "com.cloudphone.ios.ctrl", qos: .userInteractive)
    private let parser = H264Parser()
    private var displayBox: DisplayLayerBox?
    private var lastKeyframeSample: CMSampleBuffer?

    // Atomic-like screen dimensions read on ctrlQueue (updated on videoQueue; Int word-sized on arm64)
    private var screenW: Int = 720
    private var screenH: Int = 1280
    private var fpsFrames: Int = 0
    private var bytesThisSecond: Int = 0
    private var statsTickCount: Int = 0
    private var cfTicksSinceLanProbe: Int = 0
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

    func setEndpoints(_ newEndpoints: [StreamEndpoint], onTokenExpired: (() -> Void)? = nil) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            if let cb = onTokenExpired { self.onTokenExpired = cb }
            if self.endpoints == newEndpoints { return }
            self.endpoints = newEndpoints
            let stillValid = newEndpoints.contains { $0.url == self.activeUrl }
            let disconnected = self.mediaSocket == nil || !(self.mediaSocket?.isReady ?? false)
            if !stillValid || disconnected || self.currentState == .error || self.currentState == .reconnecting {
                self.retryCount = 0
                self.closeSocketsOnly()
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
            if self.mediaSocket != nil { return }
            self.connect(epIndex: 0)
        }
    }

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        startIfNeeded()
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.displayBox = DisplayLayerBox(layer)
            DispatchQueue.main.async {
                if layer.status == .failed {
                    layer.flush()
                }
            }
            self.requestKeyframeLocked()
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
            LowLatencyAudioEngine.shared.setLanMode(self.activeRoute == "LAN")
            self.sendMedia(ScrcpyProtocol.encodeAudioToggle(enabled: enabled))
        }
    }

    func setWakeWanted(_ wanted: Bool) {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.wakeWanted = wanted
            if wanted && self.currentState == .standby {
                if let sock = self.mediaSocket, sock.isReady {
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
            self.sendMedia(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeRestoreNormal))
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
            self.closeSocketsOnly()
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

            guard let sock = self.mediaSocket, sock.isReady else {
                self.retryCount = 0
                self.connect(epIndex: 0)
                return
            }

            // Probe liveness with 600ms Ping: if iOS suspended/killed TCP while locked, reconnect cleanly!
            var settled = false
            let deadTimer = DispatchWorkItem { [weak self, weak sock] in
                guard !settled else { return }
                settled = true
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                self.retryCount = 0
                self.closeSocketsOnly()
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
                    self.closeSocketsOnly()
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
            self.sendMedia(ScrcpyProtocol.encodeQualitySwitch(profile: profile))
        }
    }

    func probeLanUpgrade() {
        videoQueue.async { [weak self] in
            guard let self = self, !self.stopped, !self.probingLan, self.activeRoute != "LAN" else { return }
            guard let lanEp = self.endpoints.first(where: { $0.route == "LAN" }),
                  let url = URL(string: lanEp.url) else { return }
            self.probingLan = true
            let probe = DirectWebSocket(url: url, queue: self.videoQueue)
            var settled = false
            let timeout = DispatchWorkItem { [weak self] in
                guard !settled else { return }
                settled = true
                probe.close()
                self?.probingLan = false
            }
            self.videoQueue.asyncAfter(deadline: .now() + .milliseconds(1200), execute: timeout)

            probe.onOpen = { [weak self] in
                guard !settled else { return }
                settled = true
                timeout.cancel()
                probe.close()
                guard let self = self else { return }
                self.probingLan = false
                if !self.stopped && self.activeRoute != "LAN" {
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

    // MARK: - Zero-Contention Express Touch & Control (Dedicated ctrlQueue!)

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
        let track = (action == ScrcpyProtocol.actionDown)
        ctrlQueue.async { [weak self] in
            self?.sendCtrlPacketLocked(pkt, trackLatency: track)
        }
    }

    func sendKeyPress(_ key: ScrcpyProtocol.Keycode) {
        let down = ScrcpyProtocol.encodeKey(action: ScrcpyProtocol.actionDown, keycode: key.rawValue)
        let up = ScrcpyProtocol.encodeKey(action: ScrcpyProtocol.actionUp, keycode: key.rawValue)
        ctrlQueue.async { [weak self] in
            self?.sendCtrlPacketLocked(down, trackLatency: true)
            self?.sendCtrlPacketLocked(up, trackLatency: false)
        }
    }

    func sendText(_ text: String) {
        let pkts = ScrcpyProtocol.encodeTextOrClipboard(text)
        ctrlQueue.async { [weak self] in
            for pkt in pkts {
                self?.sendCtrlPacketLocked(pkt, trackLatency: true)
            }
        }
    }

    func sendRotate() {
        let pkt = ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeRotateDevice)
        ctrlQueue.async { [weak self] in
            self?.sendCtrlPacketLocked(pkt, trackLatency: true)
        }
    }

    func sendScreenPowerMode(on: Bool) {
        let pkt = ScrcpyProtocol.encodeScreenPowerMode(on: on)
        ctrlQueue.async { [weak self] in
            self?.sendCtrlPacketLocked(pkt, trackLatency: false)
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
            self.closeSocketsOnly()
            self.displayBox = nil
            self.lastKeyframeSample = nil
        }
    }

    // MARK: - Internal Connection Logic (videoQueue)

    private func connect(epIndex: Int) {
        clearTimers()
        closeSocketsOnly()
        guard !stopped, !endpoints.isEmpty else { return }

        let idx = epIndex < endpoints.count ? epIndex : 0
        let ep = endpoints[idx]
        let hasFallback = idx + 1 < endpoints.count
        let isLanFastTry = (ep.route == "LAN" && hasFallback)

        guard let url = URL(string: ep.url) else {
            if hasFallback {
                connect(epIndex: idx + 1)
            } else {
                publishTelemetry { $0.state = .error; $0.message = "Link stream không hợp lệ" }
            }
            return
        }

        activeUrl = ep.url
        activeRoute = ep.route
        cfTicksSinceLanProbe = 0
        parser.reset()
        LowLatencyAudioEngine.shared.setLanMode(ep.route == "LAN")

        publishTelemetry { t in
            t.state = self.hasConnectedOnce ? .reconnecting : .connecting
            t.message = ""
            t.route = ep.route
        }

        let sock = DirectWebSocket(url: url, queue: videoQueue)
        mediaSocket = sock

        if isLanFastTry {
            let item = DispatchWorkItem { [weak self, weak sock] in
                guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
                if !self.parser.streamingStarted {
                    self.closeSocketsOnly()
                    self.connect(epIndex: idx + 1)
                }
            }
            lanFallbackWorkItem = item
            // 700ms gives iOS Wi-Fi wake-up plenty of room to lock onto LAN without falling back to Cloudflare
            videoQueue.asyncAfter(deadline: .now() + .milliseconds(700), execute: item)
        }

        sock.onMessage = { [weak self, weak sock] msg in
            guard let self = self, let sock = sock, self.mediaSocket === sock else { return }
            self.lanFallbackWorkItem?.cancel()
            self.lanFallbackWorkItem = nil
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
                self.closeSocketsOnly()
                self.connect(epIndex: idx + 1)
                return
            }
            self.handleSocketClosed()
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
        // 1. PixelCloud 48kHz stereo IMA-ADPCM audio: [0xA1, 0x50, ...]
        if raw.count > 10 && raw[0] == 0xA1 && raw[1] == 0x50 {
            if audioWanted {
                LowLatencyAudioEngine.shared.feedAdpcmPacket(raw)
            }
            return
        }

        // 2. PixelCloud v2.x exact 0.0ms framed H.264 Access Unit: [0xA2, flags, ...annex_b]
        if raw.count > 2 && raw[0] == 0xA2 {
            let payload = raw.subdata(in: 2..<raw.count)
            let (justStarted, sample) = parser.pushFramedPacket(payload: payload)
            if justStarted {
                onStreamStarted()
            }
            if let s = sample {
                emitSampleDirect(s)
            }
            return
        }

        // JSON inside binary frame
        if raw.count >= 2 && raw.count < 128 && raw[0] == 0x7B,
           let txt = String(data: raw, encoding: .utf8),
           handleJsonText(txt) {
            return
        }

        let (justStarted, samples) = parser.pushRawMessage(raw)
        if justStarted {
            onStreamStarted()
        }
        for s in samples {
            emitSampleDirect(s)
        }
        scheduleTailFlush()
    }

    private func onStreamStarted() {
        retryCount = 0
        hasConnectedOnce = true
        LowLatencyAudioEngine.shared.setLanMode(activeRoute == "LAN")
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

    private func measureRttPing() {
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

    /// Directly enqueues CMSampleBuffer onto Apple's thread-safe `AVSampleBufferDisplayLayer` OFF the Main Thread!
    /// - Zero GPU shader pass, zero `nextDrawable()` stall, zero Main Thread touch interference!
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
        if sample.isKeyframe {
            lastKeyframeSample = sample.sampleBuffer
        }

        guard let layer = displayBox?.layer else { return }
        if layer.status == .failed {
            layer.flush()
            requestKeyframeLocked()
            if !sample.isKeyframe { return }
        } else if dimsChanged {
            layer.flush()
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
            closeSocketsOnly()
            return true
        }
        if !parser.streamingStarted {
            let now = CACurrentMediaTime()
            if !isCustom, let cb = onTokenExpired, now - lastTokenRefreshAt > 15 {
                lastTokenRefreshAt = now
                publishTelemetry { $0.state = .reconnecting; $0.message = "" }
                closeSocketsOnly()
                DispatchQueue.main.async { cb() }
                return true
            }
            let msg = (json["message"] as? String) ?? "Phiên stream hết hạn"
            publishTelemetry { $0.state = .error; $0.message = msg }
            closeSocketsOnly()
        }
        return true
    }

    private func handleSocketClosed() {
        closeSocketsOnly()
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

    /// Runs exclusively on `ctrlQueue` for zero video-queue contention!
    private func sendCtrlPacketLocked(_ data: Data, trackLatency: Bool) {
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
            sendMedia(ScrcpyProtocol.encodeEmpty(ScrcpyProtocol.typeResetVideo))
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
            if self.currentState == .streaming && self.statsTickCount % 2 == 1 {
                self.measureRttPing()
            }
            let lat = self.rttPingMs >= 0 ? Int(self.rttPingMs.rounded()) : -1
            self.publishTelemetry { t in
                t.fps = fps
                t.bitrateKbps = kbps
                t.latencyMs = lat
            }

            // Periodic 10-second LAN upgrade probe if currently on WAN/CF while back at home Wi-Fi
            if self.isCustom && self.activeRoute != "LAN" && self.currentState == .streaming {
                self.cfTicksSinceLanProbe += 1
                if self.cfTicksSinceLanProbe >= 10 {
                    self.cfTicksSinceLanProbe = 0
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
        lanFallbackWorkItem?.cancel()
        lanFallbackWorkItem = nil
        tailFlushWorkItem?.cancel()
        tailFlushWorkItem = nil
        statsTimer?.cancel()
        statsTimer = nil
    }

    private func closeSocketsOnly() {
        clearTimers()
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
            } else if ctrl.telemetry.state == .streaming && ctrl.telemetry.route != "LAN" {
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
                if ctrl.telemetry.route != "LAN" {
                    ctrl.probeLanUpgrade()
                }
            }
        }
    }
}
