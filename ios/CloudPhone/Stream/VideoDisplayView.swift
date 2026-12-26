import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

enum Haptics {
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let medGen = UIImpactFeedbackGenerator(style: .medium)

    static func light() {
        lightGen.impactOccurred()
    }

    static func medium() {
        medGen.impactOccurred()
    }
}

/// Dual-Engine Native Surface:
/// - `gpuMode == .off` (or preview cards): Apple DCP `AVSampleBufferDisplayLayer` (0% GPU).
/// - `gpuMode == .crisp / .ultra`: Full-Power Apple A14+ Metal GPU CAS + Vivid OLED (`MetalCasRenderer`, 100% background queue!).
/// - Direct sub-pixel 120Hz multi-touch firing on isolated `ctrlQueue` (0.0ms video contention!).
final class VideoTouchUIView: UIView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private var metalRenderer: MetalCasRenderer?

    var controller: StreamController? {
        didSet {
            if oldValue !== controller {
                oldValue?.detachDisplayLayerIfMatches(displayLayer)
                displayLayer.flushAndRemoveImage()
                metalRenderer?.invalidateDecoder()
                attachCurrentController()
            }
        }
    }

    var interactive: Bool = true
    var touchLocked: Bool = false
    var fitMode: DisplayFitMode = .fill {
        didSet { if oldValue != fitMode { setNeedsLayout() } }
    }
    var gpuMode: GpuEnhanceMode = .off {
        didSet {
            if oldValue != gpuMode {
                applyGpuMode()
            }
        }
    }
    var videoWidth: Int = 720 {
        didSet { if oldValue != videoWidth { setNeedsLayout() } }
    }
    var videoHeight: Int = 1280 {
        didSet { if oldValue != videoHeight { setNeedsLayout() } }
    }

    private var videoRect: CGRect = .zero
    private var pointerIds: [ObjectIdentifier: Int64] = [:]
    private var nextPointerId: Int64 = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.videoGravity = .resize
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true
        layer.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        controller?.detachDisplayLayerIfMatches(displayLayer)
        metalRenderer?.invalidateDecoder()
    }

    private func ensureMetalIfNeeded() -> MetalCasRenderer? {
        guard interactive, gpuMode != .off else { return nil }
        if let m = metalRenderer { return m }
        let m = MetalCasRenderer()
        layer.addSublayer(m.metalLayer)
        metalRenderer = m
        if videoRect.width > 1 && videoRect.height > 1 {
            let scale = window?.screen.scale ?? UIScreen.main.scale
            m.updateLayout(frame: videoRect, scale: scale)
        }
        setNeedsLayout()
        return m
    }

    private func attachCurrentController() {
        let useMetal = interactive && gpuMode != .off && SharedGpuPipeline.shared.pipelineState != nil
        let metal = useMetal ? ensureMetalIfNeeded() : nil
        metal?.setEnhancement(sharpen: gpuMode.sharpen, vivid: gpuMode.vivid)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.isHidden = useMetal
        metalRenderer?.metalLayer.isHidden = !useMetal
        CATransaction.commit()
        controller?.attachDisplay(layer: displayLayer, metal: metal, useMetal: useMetal)
    }

    private func applyGpuMode() {
        let useMetal = interactive && gpuMode != .off && SharedGpuPipeline.shared.pipelineState != nil
        if useMetal {
            let metal = ensureMetalIfNeeded()
            metal?.setEnhancement(sharpen: gpuMode.sharpen, vivid: gpuMode.vivid)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.isHidden = useMetal
        metalRenderer?.metalLayer.isHidden = !useMetal
        CATransaction.commit()
        if let ctrl = controller {
            if useMetal && metalRenderer != nil {
                ctrl.attachDisplay(layer: displayLayer, metal: metalRenderer, useMetal: true)
            } else {
                ctrl.setUseMetal(false)
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        guard b.width > 0 && b.height > 0 else { return }

        if !interactive {
            let aspect = CGFloat(max(1, videoWidth)) / CGFloat(max(1, videoHeight))
            let boxAspect = b.width / b.height
            let w: CGFloat
            let h: CGFloat
            if boxAspect > aspect {
                h = b.height
                w = h * aspect
            } else {
                w = b.width
                h = w / aspect
            }
            videoRect = CGRect(x: (b.width - w) * 0.5, y: (b.height - h) * 0.5, width: w, height: h)
        } else {
            let safe = safeAreaInsets
            if fitMode == .fit {
                let availW = max(1, b.width - safe.left - safe.right)
                let availH = max(1, b.height - safe.top - safe.bottom)
                let aspect = CGFloat(max(1, videoWidth)) / CGFloat(max(1, videoHeight))
                let boxAspect = availW / availH
                let w: CGFloat
                let h: CGFloat
                if boxAspect > aspect {
                    h = availH
                    w = h * aspect
                } else {
                    w = availW
                    h = w / aspect
                }
                videoRect = CGRect(
                    x: safe.left + (availW - w) * 0.5,
                    y: safe.top + (availH - h) * 0.5,
                    width: w,
                    height: h
                )
            } else {
                videoRect = CGRect(
                    x: safe.left,
                    y: safe.top,
                    width: max(1, b.width - safe.left - safe.right),
                    height: max(1, b.height - safe.top)
                )
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = videoRect
        CATransaction.commit()

        if let m = metalRenderer {
            let scale = window?.screen.scale ?? UIScreen.main.scale
            m.updateLayout(frame: videoRect, scale: scale)
        }
    }

    private func normalizedPoint(for touch: UITouch) -> (Double, Double) {
        let pt = touch.preciseLocation(in: self)
        let r = videoRect.width > 1 && videoRect.height > 1 ? videoRect : bounds
        let nx = Double((pt.x - r.minX) / max(1, r.width))
        let ny = Double((pt.y - r.minY) / max(1, r.height))
        return (min(1, max(0, nx)), min(1, max(0, ny)))
    }

    private func pointerId(for touch: UITouch) -> Int64 {
        let key = ObjectIdentifier(touch)
        if let existing = pointerIds[key] { return existing }
        let id = nextPointerId
        nextPointerId += 1
        pointerIds[key] = id
        return id
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard interactive, !touchLocked, let ctrl = controller else { return }
        for t in touches {
            let (nx, ny) = normalizedPoint(for: t)
            let pid = pointerId(for: t)
            ctrl.sendTouch(action: ScrcpyProtocol.actionDown, normX: nx, normY: ny, pointerId: pid)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard interactive, !touchLocked, let ctrl = controller else { return }
        for t in touches {
            let (nx, ny) = normalizedPoint(for: t)
            let pid = pointerId(for: t)
            ctrl.sendTouch(action: ScrcpyProtocol.actionMove, normX: nx, normY: ny, pointerId: pid)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard interactive else { return }
        for t in touches {
            let key = ObjectIdentifier(t)
            let pid = pointerIds.removeValue(forKey: key) ?? nextPointerId
            if !touchLocked, let ctrl = controller {
                let (nx, ny) = normalizedPoint(for: t)
                ctrl.sendTouch(action: ScrcpyProtocol.actionUp, normX: nx, normY: ny, pointerId: pid)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchesEnded(touches, with: event)
    }
}

struct NativeVideoSurface: UIViewRepresentable {
    let controller: StreamController?
    let interactive: Bool
    let touchLocked: Bool
    let fitMode: DisplayFitMode
    let gpuMode: GpuEnhanceMode
    let videoWidth: Int
    let videoHeight: Int

    func makeUIView(context: Context) -> VideoTouchUIView {
        let view = VideoTouchUIView()
        view.interactive = interactive
        view.touchLocked = touchLocked
        view.fitMode = fitMode
        view.gpuMode = gpuMode
        view.videoWidth = videoWidth
        view.videoHeight = videoHeight
        view.controller = controller
        return view
    }

    func updateUIView(_ uiView: VideoTouchUIView, context: Context) {
        uiView.interactive = interactive
        uiView.touchLocked = touchLocked
        uiView.fitMode = fitMode
        uiView.gpuMode = gpuMode
        uiView.videoWidth = videoWidth
        uiView.videoHeight = videoHeight
        if uiView.controller !== controller {
            uiView.controller = controller
        }
    }
}

/// Defers iOS system edge gestures (Home Bar / Notification Center) so Android edge swipes work on the first try.
final class EdgeDeferringViewController: UIViewController {
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }
}

struct EdgeGestureDeferringHost: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EdgeDeferringViewController {
        let vc = EdgeDeferringViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: EdgeDeferringViewController, context: Context) {}
}
