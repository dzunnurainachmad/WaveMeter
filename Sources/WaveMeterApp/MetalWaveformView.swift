import AppKit
import Metal
import QuartzCore
import simd
import SwiftUI
import WaveMeterCore

/// Vertex layout shared with the Metal shader (32 bytes, 16-byte aligned).
private struct WaveVertex {
    var position: SIMD2<Float>   // NDC (-1...+1)
    var color: SIMD4<Float>      // Premultiplied RGBA
}

/// Uniforms for GPU vertical dB gradient in Mirrored Waveform mode.
private struct GradientUniforms {
    var clipColor: SIMD4<Float>
    var warnColor: SIMD4<Float>
    var primaryColor: SIMD4<Float>
    var centerColor: SIMD4<Float>
    var maxAmpNDC: Float
    var _pad0: Float = 0
    var _pad1: Float = 0
    var _pad2: Float = 0
}

private let waveformMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct WaveVertex {
    float2 position;
    float4 color;
};

struct GradientUniforms {
    float4 clipColor;
    float4 warnColor;
    float4 primaryColor;
    float4 centerColor;
    float maxAmpNDC;
    float _pad0;
    float _pad1;
    float _pad2;
};

struct SolidOut {
    float4 position [[position]];
    float4 color;
};

struct GradientOut {
    float4 position [[position]];
    float normalizedAmp;
};

vertex SolidOut solid_vertex(const device WaveVertex* vertices [[buffer(0)]], uint vid [[vertex_id]]) {
    SolidOut out;
    out.position = float4(vertices[vid].position, 0.0, 1.0);
    out.color = vertices[vid].color;
    return out;
}

fragment float4 solid_fragment(SolidOut in [[stage_in]]) {
    return in.color;
}

vertex GradientOut gradient_vertex(
    const device WaveVertex* vertices [[buffer(0)]],
    constant GradientUniforms& u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    GradientOut out;
    float2 pos = vertices[vid].position;
    out.position = float4(pos, 0.0, 1.0);
    out.normalizedAmp = clamp(abs(pos.y) / max(0.001, u.maxAmpNDC), 0.0, 1.0);
    return out;
}

fragment float4 gradient_fragment(
    GradientOut in [[stage_in]],
    constant GradientUniforms& u [[buffer(1)]]
) {
    float a = in.normalizedAmp;
    float4 col;
    if (a < 0.32) {
        col = mix(u.centerColor, u.primaryColor, a / 0.32);
    } else if (a < 0.72) {
        col = mix(u.primaryColor, u.warnColor, (a - 0.32) / 0.40);
    } else {
        col = mix(u.warnColor, u.clipColor, (a - 0.72) / 0.28);
    }
    return float4(col.rgb * col.a, col.a);
}
"""

/// Native macOS opaque CAMetalLayer view rendering Grid + Waveform / Stereo L/R / Oscilloscope
/// entirely on the GPU with Apple Silicon on-chip memoryless 4x MSAA and triple-buffered vertex rings.
@MainActor
final class MetalWaveformNSView: NSView {
    private unowned let renderController: LiveRenderController

    var displayMode: WaveformDisplayMode = .mirrored {
        didSet { gridDirty = true }
    }
    var gainScale: WaveformGainScale = .x1 {
        didSet { gridDirty = true }
    }
    var theme: MeterTheme = .studioEmerald

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var solidPipeline: MTLRenderPipelineState?
    private var gradientPipeline: MTLRenderPipelineState?
    private var msaaTexture: MTLTexture?
    private var msaaSize: (Int, Int) = (0, 0)
    private let sampleCount = 4
    private let supportsMemorylessMSAA: Bool

    // Reusable render pass descriptor (zero ObjC allocation churn per frame)
    private let passDescriptor: MTLRenderPassDescriptor = {
        let d = MTLRenderPassDescriptor()
        d.colorAttachments[0].loadAction = .clear
        d.colorAttachments[0].storeAction = .multisampleResolve
        // Exact StudioPalette.canvasBackground so layer is 100% opaque (zero WindowServer alpha blending!)
        d.colorAttachments[0].clearColor = MTLClearColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0)
        return d
    }()

    // Triple-buffered shared vertex buffers (8192 verts fits 4x Chaikin stereo strips + clip quads)
    private let maxVertices = 8192
    private var vertexBuffers: [MTLBuffer] = []
    private var currentBufferIndex = 0

    // Static GPU gridline buffers (rebuilt ONLY when mode or gain changes)
    private var gridBuffer: MTLBuffer?
    private var gridVertexCount: Int = 0
    private var ceilingBuffer: MTLBuffer?
    private var ceilingVertexCount: Int = 0
    private var gridDirty: Bool = true

    // Pre-allocated CPU scratch buffers for smooth Chaikin subdivision
    private var subPointsX: [Float] = []
    private var subPointsA: [Float] = []

    private var metalLayer: CAMetalLayer? {
        layer as? CAMetalLayer
    }

    init(renderController: LiveRenderController) {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        self.supportsMemorylessMSAA = dev?.supportsFamily(.apple4) ?? false
        self.renderController = renderController
        super.init(frame: .zero)

        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        subPointsX.reserveCapacity(1024)
        subPointsA.reserveCapacity(1024)

        setupMetal()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer {
        let mLayer = CAMetalLayer()
        mLayer.device = MTLCreateSystemDefaultDevice()
        mLayer.pixelFormat = .bgra8Unorm
        mLayer.framebufferOnly = true
        // Opaque Metal surface skips WindowServer alpha-blending of 1500x600 Retina frames!
        mLayer.isOpaque = true
        mLayer.presentsWithTransaction = false
        mLayer.maximumDrawableCount = 3
        mLayer.cornerRadius = 10
        mLayer.masksToBounds = true
        return mLayer
    }

    override var isOpaque: Bool { true }

    override func layout() {
        super.layout()
        updateDrawableSize()
        renderNow()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        renderNow()
    }

    private func setupMetal() {
        guard let device else { return }
        metalLayer?.device = device

        do {
            let library = try device.makeLibrary(source: waveformMetalShaderSource, options: nil)
            guard let solidVert = library.makeFunction(name: "solid_vertex"),
                  let solidFrag = library.makeFunction(name: "solid_fragment"),
                  let gradVert = library.makeFunction(name: "gradient_vertex"),
                  let gradFrag = library.makeFunction(name: "gradient_fragment") else {
                return
            }

            let solidDesc = MTLRenderPipelineDescriptor()
            solidDesc.vertexFunction = solidVert
            solidDesc.fragmentFunction = solidFrag
            solidDesc.rasterSampleCount = sampleCount
            solidDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            solidDesc.colorAttachments[0].isBlendingEnabled = true
            solidDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            solidDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            solidDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            solidDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.solidPipeline = try device.makeRenderPipelineState(descriptor: solidDesc)

            let gradDesc = MTLRenderPipelineDescriptor()
            gradDesc.vertexFunction = gradVert
            gradDesc.fragmentFunction = gradFrag
            gradDesc.rasterSampleCount = sampleCount
            gradDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            gradDesc.colorAttachments[0].isBlendingEnabled = true
            gradDesc.colorAttachments[0].sourceRGBBlendFactor = .one
            gradDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            gradDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
            gradDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.gradientPipeline = try device.makeRenderPipelineState(descriptor: gradDesc)

            let bufferBytes = maxVertices * MemoryLayout<WaveVertex>.stride
            for _ in 0..<3 {
                if let buf = device.makeBuffer(length: bufferBytes, options: .storageModeShared) {
                    vertexBuffers.append(buf)
                }
            }
            gridBuffer = device.makeBuffer(length: 128 * MemoryLayout<WaveVertex>.stride, options: .storageModeShared)
            ceilingBuffer = device.makeBuffer(length: 32 * MemoryLayout<WaveVertex>.stride, options: .storageModeShared)
        } catch {
            return
        }
    }

    private func updateDrawableSize() {
        guard let mLayer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        mLayer.contentsScale = scale
        let pw = max(1, Int((bounds.width * scale).rounded()))
        let ph = max(1, Int((bounds.height * scale).rounded()))
        mLayer.drawableSize = CGSize(width: pw, height: ph)
        ensureMSAATexture(width: pw, height: ph)
    }

    private func ensureMSAATexture(width: Int, height: Int) {
        guard let device, width > 0, height > 0 else { return }
        if msaaSize.0 == width && msaaSize.1 == height && msaaTexture != nil {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.textureType = .type2DMultisample
        desc.sampleCount = sampleCount
        desc.usage = .renderTarget
        // On Apple Silicon TBDR GPUs, memoryless MSAA stays 100% in on-chip tile memory (zero DRAM traffic!)
        desc.storageMode = supportsMemorylessMSAA ? .memoryless : .private
        msaaTexture = device.makeTexture(descriptor: desc)
        msaaSize = (width, height)
    }

    private func rebuildGridBufferIfNeeded() {
        guard gridDirty, let gridBuffer, let ceilingBuffer else { return }
        gridDirty = false
        let ptr = gridBuffer.contents().bindMemory(to: WaveVertex.self, capacity: 128)
        let ceilPtr = ceilingBuffer.contents().bindMemory(to: WaveVertex.self, capacity: 32)
        var c = 0
        var cc = 0
        let dim = SIMD4<Float>(0.075, 0.075, 0.075, 0.075)
        let midGuide = SIMD4<Float>(0.11, 0.11, 0.11, 0.11)
        let axis = SIMD4<Float>(0.18, 0.18, 0.18, 0.18)
        // Clear studio coral-red 0 dBFS headroom ceiling line (premultiplied RGBA)
        let ceilingRed = premul((1.00, 0.28, 0.32), alpha: 0.48)

        func addLine(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ color: SIMD4<Float>) {
            guard c + 2 <= 128 else { return }
            ptr[c] = WaveVertex(position: SIMD2<Float>(x0, y0), color: color)
            ptr[c + 1] = WaveVertex(position: SIMD2<Float>(x1, y1), color: color)
            c += 2
        }

        func addCeilingLine(_ y: Float) {
            guard cc + 2 <= 32 else { return }
            ceilPtr[cc] = WaveVertex(position: SIMD2<Float>(-1.0, y), color: ceilingRed)
            ceilPtr[cc + 1] = WaveVertex(position: SIMD2<Float>(1.0, y), color: ceilingRed)
            cc += 2
        }

        let g = Float(gainScale.rawValue)

        switch displayMode {
        case .mirrored:
            for i in 1..<4 {
                let x = -1.0 + 2.0 * Float(i) / 4.0
                addLine(x, -1.0, x, 1.0, dim)
            }
            addLine(-1.0, 0.0, 1.0, 0.0, axis)

            let maxAmp: Float = 0.88
            // 0 dBFS ceiling lines (visible at 1x gain)
            if g <= 1.01 {
                addCeilingLine(maxAmp)
                addCeilingLine(-maxAmp)
            }
            // -6 dB (0.501) and -12 dB (0.251) reference guides
            let y6 = 0.501 * g
            if y6 <= 1.02 {
                let ny = min(1.0, y6) * maxAmp
                addLine(-1.0, ny, 1.0, ny, midGuide)
                addLine(-1.0, -ny, 1.0, -ny, midGuide)
            }
            let y12 = 0.251 * g
            if y12 <= 1.02 {
                let ny = min(1.0, y12) * maxAmp
                addLine(-1.0, ny, 1.0, ny, dim)
                addLine(-1.0, -ny, 1.0, -ny, dim)
            }

        case .stereoSplit:
            for i in 1..<4 {
                let x = -1.0 + 2.0 * Float(i) / 4.0
                addLine(x, -1.0, x, 1.0, dim)
            }
            addLine(-1.0, 0.0, 1.0, 0.0, axis)
            addLine(-1.0, 0.5, 1.0, 0.5, axis)
            addLine(-1.0, -0.5, 1.0, -0.5, axis)

            let maxAmp: Float = 0.42
            // 0 dBFS ceiling lines for BOTH Left (+0.5 ± 0.42) and Right (-0.5 ± 0.42)
            if g <= 1.01 {
                addCeilingLine(0.5 + maxAmp)
                addCeilingLine(0.5 - maxAmp)
                addCeilingLine(-0.5 + maxAmp)
                addCeilingLine(-0.5 - maxAmp)
            }
            // -6 dB reference guides for BOTH L and R
            let y6 = 0.501 * g
            if y6 <= 1.02 {
                let dy = min(1.0, y6) * maxAmp
                addLine(-1.0, 0.5 + dy, 1.0, 0.5 + dy, midGuide)
                addLine(-1.0, 0.5 - dy, 1.0, 0.5 - dy, midGuide)
                addLine(-1.0, -0.5 + dy, 1.0, -0.5 + dy, midGuide)
                addLine(-1.0, -0.5 - dy, 1.0, -0.5 - dy, midGuide)
            }

        case .oscilloscope:
            for i in 1..<8 {
                let x = -1.0 + 2.0 * Float(i) / 8.0
                addLine(x, -1.0, x, 1.0, i == 4 ? axis : dim)
            }
            for j in 1..<6 {
                let y = -1.0 + 2.0 * Float(j) / 6.0
                addLine(-1.0, y, 1.0, y, j == 3 ? axis : dim)
            }
            if g <= 1.01 {
                addCeilingLine(0.86)
                addCeilingLine(-0.86)
            }
        }
        gridVertexCount = c
        ceilingVertexCount = cc
    }

    /// Directly encodes and submits one GPU frame synced to the CADisplayLink VSync.
    func renderNow() {
        autoreleasepool {
            guard let mLayer = metalLayer,
                  let commandQueue,
                  let solidPipeline,
                  let gradientPipeline,
                  !vertexBuffers.isEmpty,
                  bounds.width > 10, bounds.height > 10 else {
                return
            }

            if mLayer.drawableSize.width <= 0 || mLayer.drawableSize.height <= 0 {
                updateDrawableSize()
            }
            ensureMSAATexture(
                width: max(1, Int(mLayer.drawableSize.width)),
                height: max(1, Int(mLayer.drawableSize.height))
            )
            rebuildGridBufferIfNeeded()

            guard let msaaTex = msaaTexture,
                  let drawable = mLayer.nextDrawable(),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return
            }

            passDescriptor.colorAttachments[0].texture = msaaTex
            passDescriptor.colorAttachments[0].resolveTexture = drawable.texture

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
                return
            }

            // 1. Static GPU gridlines (1 draw call)
            if let gridBuffer, gridVertexCount > 0 {
                encoder.setRenderPipelineState(solidPipeline)
                encoder.setVertexBuffer(gridBuffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: gridVertexCount)
            }

            // 2. Dynamic waveform / oscilloscope vertices
            let buffer = vertexBuffers[currentBufferIndex]
            currentBufferIndex = (currentBufferIndex + 1) % vertexBuffers.count
            let ptr = buffer.contents().bindMemory(to: WaveVertex.self, capacity: maxVertices)
            var cursor = 0

            switch displayMode {
            case .mirrored:
                encodeMirrored(encoder: encoder, buffer: buffer, ptr: ptr, cursor: &cursor, gradientPipeline: gradientPipeline, solidPipeline: solidPipeline)
            case .stereoSplit:
                encodeStereoSplit(encoder: encoder, buffer: buffer, ptr: ptr, cursor: &cursor, solidPipeline: solidPipeline)
            case .oscilloscope:
                encodeOscilloscope(encoder: encoder, buffer: buffer, ptr: ptr, cursor: &cursor, solidPipeline: solidPipeline)
            }

            // 3. Draw 0 dBFS ceiling reference lines ON TOP of waveform so headroom is always crystal clear
            if let ceilingBuffer, ceilingVertexCount > 0 {
                encoder.setRenderPipelineState(solidPipeline)
                encoder.setVertexBuffer(ceilingBuffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: ceilingVertexCount)
            }

            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    /// Renders the exact current Metal GPU frame (grid + waveform/scope + 4x MSAA) to a readable CGImage for screenshots.
    func renderToCGImage() -> CGImage? {
        guard let device,
              let commandQueue,
              let solidPipeline,
              let gradientPipeline,
              !vertexBuffers.isEmpty,
              bounds.width > 10, bounds.height > 10 else {
            return nil
        }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let pw = max(1, Int((bounds.width * scale).rounded()))
        let ph = max(1, Int((bounds.height * scale).rounded()))

        let resolveDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pw,
            height: ph,
            mipmapped: false
        )
        resolveDesc.usage = [.renderTarget, .shaderRead]
        resolveDesc.storageMode = .shared

        let msaaDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pw,
            height: ph,
            mipmapped: false
        )
        msaaDesc.textureType = .type2DMultisample
        msaaDesc.sampleCount = sampleCount
        msaaDesc.usage = .renderTarget
        msaaDesc.storageMode = supportsMemorylessMSAA ? .memoryless : .private

        guard let resolveTex = device.makeTexture(descriptor: resolveDesc),
              let tempMSAA = device.makeTexture(descriptor: msaaDesc),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        rebuildGridBufferIfNeeded()

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tempMSAA
        pass.colorAttachments[0].resolveTexture = resolveTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return nil
        }

        if let gridBuffer, gridVertexCount > 0 {
            encoder.setRenderPipelineState(solidPipeline)
            encoder.setVertexBuffer(gridBuffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: gridVertexCount)
        }

        let buffer = vertexBuffers[currentBufferIndex]
        currentBufferIndex = (currentBufferIndex + 1) % vertexBuffers.count
        let ptr = buffer.contents().bindMemory(to: WaveVertex.self, capacity: maxVertices)
        var cursor = 0

        switch displayMode {
        case .mirrored:
            encodeMirrored(encoder: encoder, buffer: buffer, ptr: ptr, cursor: &cursor, gradientPipeline: gradientPipeline, solidPipeline: solidPipeline)
        case .stereoSplit:
            encodeStereoSplit(encoder: encoder, buffer: buffer, ptr: ptr, cursor: &cursor, solidPipeline: solidPipeline)
        case .oscilloscope:
            encodeOscilloscope(encoder: encoder, buffer: buffer, ptr: ptr, cursor: &cursor, solidPipeline: solidPipeline)
        }

        if let ceilingBuffer, ceilingVertexCount > 0 {
            encoder.setRenderPipelineState(solidPipeline)
            encoder.setVertexBuffer(ceilingBuffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: ceilingVertexCount)
        }

        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let bytesPerRow = pw * 4
        var pixelData = Data(count: bytesPerRow * ph)
        pixelData.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            resolveTex.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, pw, ph), mipmapLevel: 0)
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let provider = CGDataProvider(data: pixelData as CFData) else { return nil }
        return CGImage(
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Helpers

    private func premul(_ rgb: (CGFloat, CGFloat, CGFloat), alpha: Float) -> SIMD4<Float> {
        SIMD4<Float>(Float(rgb.0) * alpha, Float(rgb.1) * alpha, Float(rgb.2) * alpha, alpha)
    }

    private func appendSmoothEnvelopeStrip(
        ptr: UnsafeMutablePointer<WaveVertex>,
        cursor: inout Int,
        count: Int,
        centerY: Float,
        maxAmpY: Float,
        stepX: Float,
        shiftX: Float,
        color: SIMD4<Float>,
        amplitudeAt: (Int) -> Float
    ) -> (start: Int, vertexCount: Int) {
        guard count > 2 else { return (cursor, 0) }
        subPointsX.removeAll(keepingCapacity: true)
        subPointsA.removeAll(keepingCapacity: true)

        subPointsX.append(-1.0 - shiftX)
        subPointsA.append(amplitudeAt(0) * maxAmpY)

        for i in 0..<(count - 1) {
            let x0 = -1.0 + Float(i) * stepX - shiftX
            let x1 = -1.0 + Float(i + 1) * stepX - shiftX
            let a0 = amplitudeAt(i) * maxAmpY
            let a1 = amplitudeAt(i + 1) * maxAmpY
            subPointsX.append(x0 * 0.75 + x1 * 0.25)
            subPointsA.append(a0 * 0.75 + a1 * 0.25)
            subPointsX.append(x0 * 0.25 + x1 * 0.75)
            subPointsA.append(a0 * 0.25 + a1 * 0.75)
        }

        let lastX = -1.0 + Float(count - 1) * stepX - shiftX
        subPointsX.append(lastX)
        subPointsA.append(amplitudeAt(count - 1) * maxAmpY)

        let n = subPointsX.count
        let needed = n * 2
        guard cursor + needed <= maxVertices else { return (cursor, 0) }

        let start = cursor
        for i in 0..<n {
            let x = subPointsX[i]
            let a = subPointsA[i]
            ptr[cursor] = WaveVertex(position: SIMD2<Float>(x, centerY + a), color: color)
            ptr[cursor + 1] = WaveVertex(position: SIMD2<Float>(x, centerY - a), color: color)
            cursor += 2
        }
        return (start, needed)
    }

    private func appendClipQuads(
        ptr: UnsafeMutablePointer<WaveVertex>,
        cursor: inout Int,
        cols: [WaveformColumn],
        stepX: Float,
        shiftX: Float
    ) -> (start: Int, vertexCount: Int) {
        let start = cursor
        let clipCol = premul((1.00, 0.26, 0.30), alpha: 1.0)
        let halfW = max(0.004, stepX * 0.55)
        let topY: Float = 0.992
        let botY: Float = 0.960

        for i in 0..<cols.count where cols[i].clipped {
            guard cursor + 6 <= maxVertices else { break }
            let cx = -1.0 + Float(i) * stepX - shiftX
            let x0 = cx - halfW
            let x1 = cx + halfW
            ptr[cursor + 0] = WaveVertex(position: SIMD2<Float>(x0, topY), color: clipCol)
            ptr[cursor + 1] = WaveVertex(position: SIMD2<Float>(x0, botY), color: clipCol)
            ptr[cursor + 2] = WaveVertex(position: SIMD2<Float>(x1, topY), color: clipCol)
            ptr[cursor + 3] = WaveVertex(position: SIMD2<Float>(x1, topY), color: clipCol)
            ptr[cursor + 4] = WaveVertex(position: SIMD2<Float>(x0, botY), color: clipCol)
            ptr[cursor + 5] = WaveVertex(position: SIMD2<Float>(x1, botY), color: clipCol)
            cursor += 6
        }
        return (start, cursor - start)
    }

    // MARK: - Mode Encoders

    private func encodeMirrored(
        encoder: MTLRenderCommandEncoder,
        buffer: MTLBuffer,
        ptr: UnsafeMutablePointer<WaveVertex>,
        cursor: inout Int,
        gradientPipeline: MTLRenderPipelineState,
        solidPipeline: MTLRenderPipelineState
    ) {
        let cols = renderController.columns
        let count = cols.count
        guard count > 2 else { return }

        let gain = Float(gainScale.rawValue)
        let maxAmpNDC: Float = 0.88
        let stepX = 2.0 / Float(max(1, count - 2))
        let shiftX = Float(renderController.scrollFraction) * stepX

        let peakRange = appendSmoothEnvelopeStrip(
            ptr: ptr,
            cursor: &cursor,
            count: count,
            centerY: 0.0,
            maxAmpY: maxAmpNDC,
            stepX: stepX,
            shiftX: shiftX,
            color: .zero
        ) { i in
            min(1.0, cols[i].peakCombined * gain)
        }

        let rmsColor = premul(theme.rmsCoreRGB, alpha: 0.68)
        let rmsRange = appendSmoothEnvelopeStrip(
            ptr: ptr,
            cursor: &cursor,
            count: count,
            centerY: 0.0,
            maxAmpY: maxAmpNDC,
            stepX: stepX,
            shiftX: shiftX,
            color: rmsColor
        ) { i in
            min(1.0, cols[i].rmsCombined * gain)
        }

        let clipRange = appendClipQuads(ptr: ptr, cursor: &cursor, cols: cols, stepX: stepX, shiftX: shiftX)

        if peakRange.vertexCount > 0 {
            let p = theme.primaryRGB
            var uniforms = GradientUniforms(
                clipColor: SIMD4<Float>(1.00, 0.26, 0.30, 0.90),
                warnColor: SIMD4<Float>(1.00, 0.76, 0.18, 0.78),
                primaryColor: SIMD4<Float>(Float(p.0), Float(p.1), Float(p.2), 0.64),
                centerColor: SIMD4<Float>(Float(p.0), Float(p.1), Float(p.2), 0.32),
                maxAmpNDC: maxAmpNDC
            )
            encoder.setRenderPipelineState(gradientPipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<GradientUniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GradientUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: peakRange.start, vertexCount: peakRange.vertexCount)
        }

        encoder.setRenderPipelineState(solidPipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)

        if rmsRange.vertexCount > 0 {
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: rmsRange.start, vertexCount: rmsRange.vertexCount)
        }
        if clipRange.vertexCount > 0 {
            encoder.drawPrimitives(type: .triangle, vertexStart: clipRange.start, vertexCount: clipRange.vertexCount)
        }
    }

    private func encodeStereoSplit(
        encoder: MTLRenderCommandEncoder,
        buffer: MTLBuffer,
        ptr: UnsafeMutablePointer<WaveVertex>,
        cursor: inout Int,
        solidPipeline: MTLRenderPipelineState
    ) {
        let cols = renderController.columns
        let count = cols.count
        guard count > 2 else { return }

        let gain = Float(gainScale.rawValue)
        let maxAmpNDC: Float = 0.42
        let stepX = 2.0 / Float(max(1, count - 2))
        let shiftX = Float(renderController.scrollFraction) * stepX

        let peakL = appendSmoothEnvelopeStrip(
            ptr: ptr, cursor: &cursor, count: count, centerY: 0.5, maxAmpY: maxAmpNDC, stepX: stepX, shiftX: shiftX,
            color: premul(theme.primaryRGB, alpha: 0.50)
        ) { i in
            let c = cols[i]
            return min(1.0, max(abs(c.minL), abs(c.maxL)) * gain)
        }

        let rmsL = appendSmoothEnvelopeStrip(
            ptr: ptr, cursor: &cursor, count: count, centerY: 0.5, maxAmpY: maxAmpNDC, stepX: stepX, shiftX: shiftX,
            color: premul(theme.rmsCoreRGB, alpha: 0.72)
        ) { i in
            min(1.0, cols[i].rmsL * gain)
        }

        let peakR = appendSmoothEnvelopeStrip(
            ptr: ptr, cursor: &cursor, count: count, centerY: -0.5, maxAmpY: maxAmpNDC, stepX: stepX, shiftX: shiftX,
            color: premul(theme.secondaryRGB, alpha: 0.50)
        ) { i in
            let c = cols[i]
            return min(1.0, max(abs(c.minR), abs(c.maxR)) * gain)
        }

        let rmsR = appendSmoothEnvelopeStrip(
            ptr: ptr, cursor: &cursor, count: count, centerY: -0.5, maxAmpY: maxAmpNDC, stepX: stepX, shiftX: shiftX,
            color: premul((1.0, 1.0, 1.0), alpha: 0.58)
        ) { i in
            min(1.0, cols[i].rmsR * gain)
        }

        let clipRange = appendClipQuads(ptr: ptr, cursor: &cursor, cols: cols, stepX: stepX, shiftX: shiftX)

        encoder.setRenderPipelineState(solidPipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        if peakL.vertexCount > 0 { encoder.drawPrimitives(type: .triangleStrip, vertexStart: peakL.start, vertexCount: peakL.vertexCount) }
        if rmsL.vertexCount > 0 { encoder.drawPrimitives(type: .triangleStrip, vertexStart: rmsL.start, vertexCount: rmsL.vertexCount) }
        if peakR.vertexCount > 0 { encoder.drawPrimitives(type: .triangleStrip, vertexStart: peakR.start, vertexCount: peakR.vertexCount) }
        if rmsR.vertexCount > 0 { encoder.drawPrimitives(type: .triangleStrip, vertexStart: rmsR.start, vertexCount: rmsR.vertexCount) }
        if clipRange.vertexCount > 0 { encoder.drawPrimitives(type: .triangle, vertexStart: clipRange.start, vertexCount: clipRange.vertexCount) }
    }

    private func encodeOscilloscope(
        encoder: MTLRenderCommandEncoder,
        buffer: MTLBuffer,
        ptr: UnsafeMutablePointer<WaveVertex>,
        cursor: inout Int,
        solidPipeline: MTLRenderPipelineState
    ) {
        let left = renderController.scopeLeft
        let right = renderController.scopeRight
        let n = left.count
        guard n > 1, right.count == n else { return }

        let gain = Float(gainScale.rawValue)
        let maxAmpNDC: Float = 0.86
        let aspect = Float(max(1.0, bounds.width) / max(1.0, bounds.height))

        let rightRibbon = appendScopeRibbon(
            samples: right, ptr: ptr, cursor: &cursor, gain: gain, maxAmpY: maxAmpNDC,
            halfWidthPts: 1.0, aspect: aspect, color: premul(theme.secondaryRGB, alpha: 0.80)
        )

        let leftRibbon = appendScopeRibbon(
            samples: left, ptr: ptr, cursor: &cursor, gain: gain, maxAmpY: maxAmpNDC,
            halfWidthPts: 1.35, aspect: aspect, color: premul(theme.primaryRGB, alpha: 1.0)
        )

        encoder.setRenderPipelineState(solidPipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        if rightRibbon.vertexCount > 0 {
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: rightRibbon.start, vertexCount: rightRibbon.vertexCount)
        }
        if leftRibbon.vertexCount > 0 {
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: leftRibbon.start, vertexCount: leftRibbon.vertexCount)
        }
    }

    private func appendScopeRibbon(
        samples: [Float],
        ptr: UnsafeMutablePointer<WaveVertex>,
        cursor: inout Int,
        gain: Float,
        maxAmpY: Float,
        halfWidthPts: Float,
        aspect: Float,
        color: SIMD4<Float>
    ) -> (start: Int, vertexCount: Int) {
        let n = samples.count
        let needed = n * 2
        guard n > 1, cursor + needed <= maxVertices else { return (cursor, 0) }

        let hPts = Float(max(1.0, bounds.height))
        let halfY = (halfWidthPts * 2.0) / hPts
        let halfX = halfY / aspect
        let stepX = 2.0 / Float(n - 1)
        let start = cursor

        for i in 0..<n {
            let x = -1.0 + Float(i) * stepX
            let y = max(-1.05, min(1.05, samples[i] * gain)) * maxAmpY

            let iPrev = max(0, i - 1)
            let iNext = min(n - 1, i + 1)
            let dx = Float(iNext - iPrev) * stepX * aspect
            let dy = (max(-1.05, min(1.05, samples[iNext] * gain)) - max(-1.05, min(1.05, samples[iPrev] * gain))) * maxAmpY
            let len = max(1e-5, sqrt(dx * dx + dy * dy))
            let nx = (-dy / len) * halfX
            let ny = (dx / len) * halfY

            ptr[cursor] = WaveVertex(position: SIMD2<Float>(x + nx, y + ny), color: color)
            ptr[cursor + 1] = WaveVertex(position: SIMD2<Float>(x - nx, y - ny), color: color)
            cursor += 2
        }
        return (start, needed)
    }
}
