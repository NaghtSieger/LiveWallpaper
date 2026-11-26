import AVFoundation
import Cocoa
import CoreVideo
import Metal
import MetalKit
import simd

private struct CASUniforms {
    var sharpness: Float
    var padding: Float
    var uvScale: simd_float2
    var uvOffset: simd_float2
}

final class MetalSharedContext {
    static let shared: MetalSharedContext? = MetalSharedContext()

    static let casShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct CASUniforms {
        float sharpness;
        float padding;
        float2 uvScale;
        float2 uvOffset;
    };

    inline half3 sampleBT709(
        texture2d<half, access::sample> texY,
        texture2d<half, access::sample> texCbCr,
        sampler s,
        float2 p
    ) {
        float y = (float(texY.sample(s, p).r) - 0.0627451) * 1.16438356;
        float2 cbcr = (float2(texCbCr.sample(s, p * 0.5).rg) - 0.5019608) * 1.13839286;
        float u = cbcr.x;
        float v = cbcr.y;
        float3 rgb = float3(
            y + 1.5748 * v,
            y - 0.187324 * u - 0.468124 * v,
            y + 1.8556 * u
        );
        return half3(saturate(rgb));
    }

    vertex VertexOut casVertex(uint vertexID [[vertex_id]]) {
        float2 pos[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        float2 uv[3] = {
            float2(0.0, 1.0),
            float2(2.0, 1.0),
            float2(0.0, -1.0)
        };
        VertexOut out;
        out.position = float4(pos[vertexID], 0.0, 1.0);
        out.texCoord = uv[vertexID];
        return out;
    }

    fragment half4 casFragment(
        VertexOut in [[stage_in]],
        texture2d<half, access::sample> texY [[texture(0)]],
        texture2d<half, access::sample> texCbCr [[texture(1)]],
        constant CASUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler linearSampler(coord::pixel, address::clamp_to_edge, filter::linear);
        float2 texUV = in.texCoord * u.uvScale + u.uvOffset;
        if (texUV.x < 0.0 || texUV.x > 1.0 || texUV.y < 0.0 || texUV.y > 1.0) {
            return half4(0.0);
        }

        float2 dims = float2(texY.get_width(), texY.get_height());
        float2 p = texUV * dims;

        half3 c = sampleBT709(texY, texCbCr, linearSampler, p);
        if (u.sharpness <= 0.001) {
            return half4(c, 1.0h);
        }

        half3 n = sampleBT709(texY, texCbCr, linearSampler, p + float2( 0.0, -1.0));
        half3 s = sampleBT709(texY, texCbCr, linearSampler, p + float2( 0.0,  1.0));
        half3 w = sampleBT709(texY, texCbCr, linearSampler, p + float2(-1.0,  0.0));
        half3 e = sampleBT709(texY, texCbCr, linearSampler, p + float2( 1.0,  0.0));

        half3 minRGB = min(min(n, s), min(min(w, e), c));
        half3 maxRGB = max(max(n, s), max(max(w, e), c));

        half3 rcpMax = 1.0h / max(maxRGB, half3(1e-4h));
        half3 amp = saturate(min(minRGB, 1.0h - maxRGB) * rcpMax);
        amp = sqrt(amp);

        half peak = half(mix(-0.06, -0.20, clamp(u.sharpness, 0.0, 1.0)));
        half3 weight = amp * peak;

        half3 outRGB = saturate((c + (n + s + w + e) * weight) / (1.0h + 4.0h * weight));
        return half4(outRGB, 1.0h);
    }
    """

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState
    let textureCache: CVMetalTextureCache

    private init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return nil
        }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache) == kCVReturnSuccess,
              let resolvedCache = cache else {
            return nil
        }

        do {
            let library = try dev.makeLibrary(source: Self.casShaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "casVertex")
            desc.fragmentFunction = library.makeFunction(name: "casFragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            AppLog.error("Failed to create shared Metal CAS pipeline: \(error.localizedDescription)")
            return nil
        }

        self.device = dev
        self.commandQueue = queue
        self.textureCache = resolvedCache
    }
}

final class MetalVideoView: MTKView, MTKViewDelegate {
    private weak var source: PlaybackSource?
    private let sharedContext: MetalSharedContext

    private var lastRenderedFrameID: UInt64 = 0
    private var lastRenderedSharpness: Float = -1
    private var lastRenderedSize: CGSize = .zero
    private var drawCount: UInt64 = 0

    var contentModeFill: Bool = true
    var sharpness: Float = 0.0

    static func compileCASShader() -> Bool {
        MetalSharedContext.shared != nil
    }

    static func makeIfSupported(frame: NSRect) -> MetalVideoView? {
        guard let ctx = MetalSharedContext.shared else { return nil }
        return MetalVideoView(frame: frame, sharedContext: ctx)
    }

    init(frame frameRect: NSRect, sharedContext: MetalSharedContext) {
        self.sharedContext = sharedContext
        super.init(frame: frameRect, device: sharedContext.device)
        setupView()
    }

    required init(coder: NSCoder) {
        guard let ctx = MetalSharedContext.shared else {
            fatalError("Metal device unavailable")
        }
        self.sharedContext = ctx
        super.init(coder: coder)
        self.device = ctx.device
        setupView()
    }

    private func setupView() {
        delegate = self
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        preferredFramesPerSecond = 30
        enableSetNeedsDisplay = false
        isPaused = true
        wantsLayer = true
        updateOpaqueAppearance()
    }

    func configure(source: PlaybackSource?, contentModeFill: Bool, sharpness: Float, active: Bool) {
        let sourceChanged = self.source !== source
        self.source = source
        self.contentModeFill = contentModeFill
        self.sharpness = sharpness
        if let fps = source?.item.fps, fps > 0 {
            preferredFramesPerSecond = max(24, min(60, Int(fps.rounded())))
        }
        if sourceChanged {
            lastRenderedFrameID = 0
        }
        lastRenderedSharpness = -1
        updateOpaqueAppearance()
        setActive(active && source != nil)
    }

    func setActive(_ active: Bool) {
        let shouldRun = active && (source != nil) && !(source?.isStopped ?? true)
        if isPaused == shouldRun {
            isPaused = !shouldRun
        }
    }

    private func updateOpaqueAppearance() {
        if contentModeFill {
            clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            layer?.isOpaque = true
        } else {
            clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            layer?.isOpaque = false
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lastRenderedSize = .zero
    }

    func draw(in view: MTKView) {
        guard let source = source, !source.isStopped else {
            isPaused = true
            return
        }

        guard let frame = source.sharedPixelBuffer(lastSeenFrameID: lastRenderedFrameID) else {
            return
        }

        let needsRedraw = frame.isNew
            || abs(sharpness - lastRenderedSharpness) > 0.001
            || drawableSize != lastRenderedSize
        guard needsRedraw else {
            return
        }

        let pixelBuffer = frame.buffer
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return }

        let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        var yCVTex: CVMetalTexture?
        var cCVTex: CVMetalTexture?
        let cache = sharedContext.textureCache

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yCVTex
        )
        let cStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, cW, cH, 1, &cCVTex
        )

        guard yStatus == kCVReturnSuccess, cStatus == kCVReturnSuccess,
              let yTexRef = yCVTex, let cTexRef = cCVTex,
              let yTex = CVMetalTextureGetTexture(yTexRef),
              let cTex = CVMetalTextureGetTexture(cTexRef),
              let passDesc = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              drawableSize.width > 0, drawableSize.height > 0 else {
            return
        }

        let viewAspect = Float(drawableSize.width / drawableSize.height)
        let texAspect = Float(yTex.width) / Float(max(1, yTex.height))

        var uvScale = simd_float2(1, 1)
        var uvOffset = simd_float2(0, 0)
        if contentModeFill {
            if texAspect > viewAspect {
                uvScale.x = viewAspect / texAspect
                uvOffset.x = (1.0 - uvScale.x) * 0.5
            } else if texAspect < viewAspect {
                uvScale.y = texAspect / viewAspect
                uvOffset.y = (1.0 - uvScale.y) * 0.5
            }
        } else {
            if texAspect > viewAspect {
                uvScale.y = texAspect / viewAspect
                uvOffset.y = (1.0 - uvScale.y) * 0.5
            } else if texAspect < viewAspect {
                uvScale.x = viewAspect / texAspect
                uvOffset.x = (1.0 - uvScale.x) * 0.5
            }
        }

        var uniforms = CASUniforms(
            sharpness: sharpness,
            padding: 0,
            uvScale: uvScale,
            uvOffset: uvOffset
        )

        guard let cmdBuf = sharedContext.commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        encoder.setRenderPipelineState(sharedContext.pipelineState)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(cTex, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CASUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        // Keep CVMetalTexture wrappers alive until GPU command buffer finishes
        cmdBuf.addCompletedHandler { _ in
            _ = yTexRef
            _ = cTexRef
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()

        lastRenderedFrameID = frame.frameID
        lastRenderedSharpness = sharpness
        lastRenderedSize = drawableSize
        drawCount &+= 1
        if drawCount % 120 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
}
