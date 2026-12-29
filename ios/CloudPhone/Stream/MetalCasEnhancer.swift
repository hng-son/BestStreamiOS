import CoreMedia
import CoreVideo
import Foundation
import Metal
import QuartzCore
import UIKit
import VideoToolbox
import os

/// Shared Metal GPU Pipeline (BT.709 YCbCr -> RGB + AMD FidelityFX CAS Sharpening + Vivid OLED Lift).
final class SharedGpuPipeline {
    static let shared = SharedGpuPipeline()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let pipelineState: MTLRenderPipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct Uniforms {
        float2 texelSize;
        float sharpen;
        float vivid;
    };

    vertex VertexOut cpVertex(uint vid [[vertex_id]]) {
        const float2 pos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uv[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.texCoord = uv[vid];
        return out;
    }

    fragment half4 cpFragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> texY [[texture(0)]],
        texture2d<float, access::sample> texCbCr [[texture(1)]],
        constant Uniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float yC = texY.sample(s, in.texCoord).r;

        // FidelityFX CAS on Y luminance plane (ultra-crisp text & edges, zero color halo)
        if (u.sharpen > 0.01) {
            float2 dx = float2(u.texelSize.x, 0.0);
            float2 dy = float2(0.0, u.texelSize.y);
            float yN = texY.sample(s, in.texCoord - dy).r;
            float yS = texY.sample(s, in.texCoord + dy).r;
            float yW = texY.sample(s, in.texCoord - dx).r;
            float yE = texY.sample(s, in.texCoord + dx).r;

            float mn = min(yC, min(min(yN, yS), min(yW, yE)));
            float mx = max(yC, max(max(yN, yS), max(yW, yE)));
            float amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, 0.001), 0.0, 1.0));
            float w = -amp * (0.16 * u.sharpen);
            yC = clamp((yC + (yN + yS + yW + yE) * w) / (1.0 + 4.0 * w), 0.0, 1.0);
        }

        float2 cbcr = texCbCr.sample(s, in.texCoord).rg - float2(0.5, 0.5);
        float y = (yC - (16.0 / 255.0)) * (255.0 / 219.0);
        float cb = cbcr.x * (255.0 / 224.0);
        float cr = cbcr.y * (255.0 / 224.0);

        float3 rgb = float3(
            y + 1.5748 * cr,
            y - 0.1873 * cb - 0.4681 * cr,
            y + 1.8556 * cb
        );

        // Optional subtle OLED saturation boost
        if (u.vivid > 0.01) {
            float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
            rgb = mix(float3(luma), rgb, 1.0 + 0.08 * u.vivid);
        }

        return half4(half3(clamp(rgb, 0.0, 1.0)), half(1.0));
    }
    """

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            device = nil
            commandQueue = nil
            pipelineState = nil
            return
        }
        device = dev
        commandQueue = queue
        do {
            let lib = try dev.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "cpVertex")
            desc.fragmentFunction = lib.makeFunction(name: "cpFragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            pipelineState = nil
        }
    }
}

private struct GpuUniforms {
    var texelSize: SIMD2<Float>
    var sharpen: Float
    var vivid: Float
}

/// Zero-Main-Thread-Blocking, Zero-Leak Metal GPU Renderer:
/// - Runs 100% on dedicated `renderQueue` (NEVER touches Main Thread -> 0ms touch latency!).
/// - Triple-buffered (`maximumDrawableCount = 3`) + non-blocking `inFlightSemaphore` -> NEVER stalls!
/// - Flushes `CVMetalTextureCacheFlush(cache, 0)` on EVERY frame -> ZERO VideoToolbox IOSurface pool exhaustion!
final class MetalCasRenderer {
    let metalLayer = CAMetalLayer()

    private let renderQueue = DispatchQueue(label: "com.cloudphone.ios.metal", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let inFlight = DispatchSemaphore(value: 2)
    private var textureCache: CVMetalTextureCache?

    private var vtSession: VTDecompressionSession?
    private var vtFormatDesc: CMVideoFormatDescription?
    private var lock = os_unfair_lock_s()
    private var sharpenAmount: Float = 0.55
    private var vividAmount: Float = 0.4
    private var lastPixelBuffer: CVPixelBuffer?
    private var consecutiveDecodeErrors = 0

    init() {
        let pipe = SharedGpuPipeline.shared
        metalLayer.device = pipe.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        // Triple-buffered so nextDrawable() NEVER blocks!
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = UIColor.black.cgColor
        metalLayer.contentsScale = UIScreen.main.scale

        if let dev = pipe.device {
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
            textureCache = cache
        }
    }

    deinit {
        invalidateDecoder()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func setEnhancement(sharpen: Float, vivid: Float) {
        os_unfair_lock_lock(&lock)
        sharpenAmount = sharpen
        vividAmount = vivid
        let pb = lastPixelBuffer
        os_unfair_lock_unlock(&lock)
        if let pb = pb {
            renderQueue.async { [weak self] in
                self?.drawPixelBuffer(pb)
            }
        }
    }

    func updateLayout(frame: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = frame
        metalLayer.contentsScale = scale
        let dw = max(1, Int((frame.width * scale).rounded()))
        let dh = max(1, Int((frame.height * scale).rounded()))
        if Int(metalLayer.drawableSize.width) != dw || Int(metalLayer.drawableSize.height) != dh {
            metalLayer.drawableSize = CGSize(width: dw, height: dh)
        }
        CATransaction.commit()
    }

    func invalidateDecoder() {
        renderQueue.async { [weak self] in
            guard let self = self else { return }
            if let s = self.vtSession {
                VTDecompressionSessionInvalidate(s)
                self.vtSession = nil
            }
            self.vtFormatDesc = nil
            os_unfair_lock_lock(&self.lock)
            self.lastPixelBuffer = nil
            os_unfair_lock_unlock(&self.lock)
            if let cache = self.textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
    }

    /// Decodes H.264 CMSampleBuffer on Apple Silicon VideoToolbox (`RealTime`) and renders immediately on `renderQueue`!
    func enqueueSample(_ sample: ParsedVideoSample, onResetNeeded: @escaping () -> Void) {
        renderQueue.async { [weak self] in
            guard let self = self else { return }
            if self.vtSession == nil || self.vtFormatDesc == nil || !CMFormatDescriptionEqual(self.vtFormatDesc, otherFormatDescription: sample.formatDescription) {
                self.rebuildSession(sample.formatDescription)
            }
            guard let s = self.vtSession else { return }

            let status = VTDecompressionSessionDecodeFrame(
                s,
                sampleBuffer: sample.sampleBuffer,
                flags: [._EnableAsynchronousDecompression],
                infoFlagsOut: nil
            ) { [weak self] decStatus, _, imageBuffer, _, _ in
                guard let self = self else { return }
                if decStatus == noErr, let pb = imageBuffer {
                    os_unfair_lock_lock(&self.lock)
                    self.consecutiveDecodeErrors = 0
                    self.lastPixelBuffer = pb
                    os_unfair_lock_unlock(&self.lock)
                    self.renderQueue.async { [weak self] in
                        self?.drawPixelBuffer(pb)
                    }
                } else {
                    os_unfair_lock_lock(&self.lock)
                    self.consecutiveDecodeErrors += 1
                    let errs = self.consecutiveDecodeErrors
                    os_unfair_lock_unlock(&self.lock)
                    if decStatus == kVTInvalidSessionErr || decStatus == kVTVideoDecoderMalfunctionErr || errs >= 3 {
                        os_unfair_lock_lock(&self.lock)
                        self.consecutiveDecodeErrors = 0
                        os_unfair_lock_unlock(&self.lock)
                        self.invalidateDecoder()
                        onResetNeeded()
                    }
                }
            }

            if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
                self.invalidateDecoder()
                onResetNeeded()
            }
        }
    }

    private func rebuildSession(_ formatDesc: CMVideoFormatDescription) {
        if let s = vtSession {
            VTDecompressionSessionInvalidate(s)
            vtSession = nil
        }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]
        ]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let valid = newSession else { return }
        if let cfTrue = kCFBooleanTrue {
            VTSessionSetProperty(valid, key: kVTDecompressionPropertyKey_RealTime, value: cfTrue)
        }
        vtSession = valid
        vtFormatDesc = formatDesc
    }

    private func drawPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        // Non-blocking semaphore: if 2 frames are already in flight on GPU, drop stale frame instead of stalling!
        guard inFlight.wait(timeout: .now()) == .success else { return }

        let pipe = SharedGpuPipeline.shared
        guard let queue = pipe.commandQueue,
              let state = pipe.pipelineState,
              let cache = textureCache,
              metalLayer.bounds.width > 1,
              metalLayer.bounds.height > 1 else {
            inFlight.signal()
            return
        }

        // CRITICAL: Always flush CVMetalTextureCache so old IOSurfaces return to VideoToolbox pool immediately!
        CVMetalTextureCacheFlush(cache, 0)

        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let cw = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let ch = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        guard w > 0, h > 0, cw > 0, ch > 0 else {
            inFlight.signal()
            return
        }

        var cvTexY: CVMetalTexture?
        var cvTexCbCr: CVMetalTexture?
        let s1 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, w, h, 0, &cvTexY
        )
        let s2 = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, cw, ch, 1, &cvTexCbCr
        )
        guard s1 == kCVReturnSuccess, s2 == kCVReturnSuccess,
              let tY = cvTexY, let tC = cvTexCbCr,
              let mtlY = CVMetalTextureGetTexture(tY),
              let mtlCbCr = CVMetalTextureGetTexture(tC) else {
            inFlight.signal()
            return
        }

        guard let drawable = metalLayer.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer() else {
            inFlight.signal()
            return
        }

        os_unfair_lock_lock(&lock)
        let sharp = sharpenAmount
        let viv = vividAmount
        os_unfair_lock_unlock(&lock)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else {
            inFlight.signal()
            return
        }
        enc.setRenderPipelineState(state)
        enc.setFragmentTexture(mtlY, index: 0)
        enc.setFragmentTexture(mtlCbCr, index: 1)
        var u = GpuUniforms(
            texelSize: SIMD2<Float>(1.0 / Float(w), 1.0 / Float(h)),
            sharpen: sharp,
            vivid: viv
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<GpuUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        cmdBuf.addCompletedHandler { [weak self] _ in
            // Release semaphore + keep CVMetalTexture references alive until GPU finishes!
            _ = tY
            _ = tC
            self?.inFlight.signal()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
