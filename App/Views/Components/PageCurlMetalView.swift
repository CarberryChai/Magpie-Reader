import CoreGraphics
import Foundation
import MagpieCore
import Metal
import MetalKit
import SwiftUI
import simd

// Must match PageCurlUniforms in PageCurlShaders.metal byte-for-byte.
struct PageCurlUniforms {
    var viewSize: SIMD2<Float>
    var progress: Float
    var isDark: Float
    var bleedThrough: Float
    var shadowAmount: Float
    var darkEdgeHighlight: Float
    var pad: Float = 0
    var paperColor: SIMD4<Float>
    var coneTheta: Float
    var coneApexY: Float
    var coneRotation: Float
    var coneBlend: Float
    var mvp: simd_float4x4
}

struct PageCurlGridParams {
    var cols: UInt32
    var rows: UInt32
}

struct PageTextureKey: Equatable {
    let pageID: String
    let pixelWidth: Int
    let pixelHeight: Int
    let themeID: ReaderThemeID
    let activeSentenceKey: String
    let layoutSignature: String
}

/// Reusable 3-slot `MTLTexture` pool avoiding 12–21ms cold allocations at drag-start.
@MainActor
final class PageTexturePool {
    private struct Entry {
        var key: PageTextureKey
        var texture: MTLTexture
        var lastUsed: UInt64
    }

    private let maxEntries = 3
    private var entries: [Entry] = []
    private var clock: UInt64 = 0
    private var scratchContext: CGContext?
    private let device: MTLDevice?

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
    }

    func cachedTexture(for key: PageTextureKey) -> MTLTexture? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        clock &+= 1
        entries[index].lastUsed = clock
        return entries[index].texture
    }

    /// Renders `content` into a pooled `bgra8Unorm` texture if not already cached.
    @discardableResult
    func texture<V: View>(
        for key: PageTextureKey,
        logicalSize: CGSize,
        scale: CGFloat,
        @ViewBuilder content: () -> V
    ) -> MTLTexture? {
        if let hit = cachedTexture(for: key) {
            return hit
        }
        guard let device, key.pixelWidth > 0, key.pixelHeight > 0 else { return nil }

        let renderer = ImageRenderer(content: content().frame(width: logicalSize.width, height: logicalSize.height))
        renderer.scale = max(1, scale)
        renderer.proposedSize = ProposedViewSize(logicalSize)
        renderer.isOpaque = true
        guard let cgImage = renderer.cgImage else { return nil }

        let context = ensureScratchContext(width: key.pixelWidth, height: key.pixelHeight)
        guard let data = context.data else { return nil }

        context.clear(CGRect(x: 0, y: 0, width: key.pixelWidth, height: key.pixelHeight))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: key.pixelWidth, height: key.pixelHeight))

        let texture = dequeueTexture(device: device, width: key.pixelWidth, height: key.pixelHeight)
        texture.replace(
            region: MTLRegionMake2D(0, 0, key.pixelWidth, key.pixelHeight),
            mipmapLevel: 0,
            withBytes: data,
            bytesPerRow: context.bytesPerRow
        )

        clock &+= 1
        entries.append(Entry(key: key, texture: texture, lastUsed: clock))
        return texture
    }

    func clear() {
        entries.removeAll(keepingCapacity: false)
        scratchContext = nil
    }

    private func ensureScratchContext(width: Int, height: Int) -> CGContext {
        if let existing = scratchContext, existing.width == width, existing.height == height {
            return existing
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        scratchContext = ctx
        return ctx
    }

    private func dequeueTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture {
        if entries.count >= maxEntries, let victimIdx = entries.indices.min(by: { entries[$0].lastUsed < entries[$1].lastUsed }) {
            let victim = entries.remove(at: victimIdx)
            if victim.texture.width == width && victim.texture.height == height {
                return victim.texture
            }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)!
    }
}

/// Shared Metal renderer powering both iOS and macOS conical page-curl transitions.
@MainActor
final class PageCurlMetalRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let basePipeline: MTLRenderPipelineState?
    private let shadowPipeline: MTLRenderPipelineState?
    private let meshPipeline: MTLRenderPipelineState?
    private let baseDepthState: MTLDepthStencilState?
    private let shadowDepthState: MTLDepthStencilState?
    private let meshDepthState: MTLDepthStencilState?

    private var grid = PageCurlGridParams(cols: 64, rows: 96)
    private var meshVertexCount: Int { Int(grid.cols * grid.rows * 6) }
    private var lastFrameTimestamp: CFTimeInterval?

    var styleConfig: PageCurlStyleConfig = .crispThinPaper
    var isDarkTheme = false
    var paperColor = SIMD4<Float>(1, 1, 1, 1)
    var frontTexture: MTLTexture?
    var backTexture: MTLTexture?
    var currentParameters: PageCurlParameters = .flat
    var onFrameStep: ((Double, Double) -> PageCurlStepResult)?
    var onFinished: ((PageCurlOutcome, PageCurlSession) -> Void)?
    var isActive = false

    override init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()

        if let dev, let library = dev.makeDefaultLibrary() {
            let fsVert = library.makeFunction(name: "pageCurlFullscreenVertex")
            let baseFrag = library.makeFunction(name: "pageCurlBaseFragment")
            let shVert = library.makeFunction(name: "pageCurlShadowVertex")
            let shFrag = library.makeFunction(name: "pageCurlShadowFragment")
            let mVert = library.makeFunction(name: "pageCurlMeshVertex")
            let mFrag = library.makeFunction(name: "pageCurlMeshFragment")

            let baseDesc = MTLRenderPipelineDescriptor()
            baseDesc.vertexFunction = fsVert
            baseDesc.fragmentFunction = baseFrag
            baseDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            baseDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            baseDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.basePipeline = try? dev.makeRenderPipelineState(descriptor: baseDesc)

            let shadowDesc = MTLRenderPipelineDescriptor()
            shadowDesc.vertexFunction = shVert
            shadowDesc.fragmentFunction = shFrag
            let shadowColor = shadowDesc.colorAttachments[0]!
            shadowColor.pixelFormat = .bgra8Unorm
            shadowColor.isBlendingEnabled = true
            shadowColor.rgbBlendOperation = .add
            shadowColor.alphaBlendOperation = .add
            shadowColor.sourceRGBBlendFactor = .one
            shadowColor.destinationRGBBlendFactor = .oneMinusSourceAlpha
            shadowColor.sourceAlphaBlendFactor = .one
            shadowColor.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            shadowDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            shadowDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.shadowPipeline = try? dev.makeRenderPipelineState(descriptor: shadowDesc)

            let meshDesc = MTLRenderPipelineDescriptor()
            meshDesc.vertexFunction = mVert
            meshDesc.fragmentFunction = mFrag
            meshDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            meshDesc.depthAttachmentPixelFormat = .depth32Float_stencil8
            meshDesc.stencilAttachmentPixelFormat = .depth32Float_stencil8
            self.meshPipeline = try? dev.makeRenderPipelineState(descriptor: meshDesc)

            // Base pass: no depth write, no stencil modification.
            let baseDS = MTLDepthStencilDescriptor()
            baseDS.depthCompareFunction = .always
            baseDS.isDepthWriteEnabled = false
            self.baseDepthState = dev.makeDepthStencilState(descriptor: baseDS)

            // Shadow pass: draw each pixel at most once using stencil == 0 -> replace with 1.
            let stencil = MTLStencilDescriptor()
            stencil.stencilCompareFunction = .equal
            stencil.stencilFailureOperation = .keep
            stencil.depthFailureOperation = .keep
            stencil.depthStencilPassOperation = .replace
            stencil.readMask = 0xFF
            stencil.writeMask = 0xFF

            let shadowDS = MTLDepthStencilDescriptor()
            shadowDS.depthCompareFunction = .always
            shadowDS.isDepthWriteEnabled = false
            shadowDS.frontFaceStencil = stencil
            shadowDS.backFaceStencil = stencil
            self.shadowDepthState = dev.makeDepthStencilState(descriptor: shadowDS)

            // Curled mesh pass: full depth occlusion, ignore stencil.
            let meshDS = MTLDepthStencilDescriptor()
            meshDS.depthCompareFunction = .lessEqual
            meshDS.isDepthWriteEnabled = true
            self.meshDepthState = dev.makeDepthStencilState(descriptor: meshDS)
        } else {
            self.basePipeline = nil
            self.shadowPipeline = nil
            self.meshPipeline = nil
            self.baseDepthState = nil
            self.shadowDepthState = nil
            self.meshDepthState = nil
        }

        super.init()
    }

    var isReady: Bool {
        basePipeline != nil && shadowPipeline != nil && meshPipeline != nil && commandQueue != nil
    }

    func resetTiming() {
        lastFrameTimestamp = nil
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard isActive,
              let commandQueue,
              let basePipeline,
              let shadowPipeline,
              let meshPipeline,
              let baseDepthState,
              let shadowDepthState,
              let meshDepthState,
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let frontTexture,
              let backTexture else {
            return
        }

        let drawableSize = view.drawableSize
        guard drawableSize.width > 1, drawableSize.height > 1 else { return }
        let aspect = Double(drawableSize.width / drawableSize.height)

        let now = CFAbsoluteTimeGetCurrent()
        let dt = lastFrameTimestamp.map { min(max(now - $0, 0.0), 0.05) } ?? (1.0 / 60.0)
        lastFrameTimestamp = now

        if let onFrameStep {
            switch onFrameStep(dt, aspect) {
            case .idle:
                isActive = false
                lastFrameTimestamp = nil
                return
            case .active(let params, _):
                currentParameters = params
            case .finished(let outcome, let session):
                currentParameters = PageCurlParameters(
                    progress: outcome == .commit ? 1.0 : 0.0,
                    coneTheta: .pi * 0.5,
                    coneApexY: 1.55,
                    coneRotation: outcome == .commit ? .pi : 0.0,
                    coneBlend: 0.0,
                    shadowStrength: 0.0
                )
                isActive = false
                lastFrameTimestamp = nil
                encodeFrame(
                    commandQueue: commandQueue,
                    rpd: rpd,
                    drawable: drawable,
                    drawableSize: drawableSize,
                    frontTexture: frontTexture,
                    backTexture: backTexture,
                    basePipeline: basePipeline,
                    shadowPipeline: shadowPipeline,
                    meshPipeline: meshPipeline,
                    baseDepthState: baseDepthState,
                    shadowDepthState: shadowDepthState,
                    meshDepthState: meshDepthState
                )
                DispatchQueue.main.async { [weak self] in
                    self?.onFinished?(outcome, session)
                }
                return
            }
        }

        encodeFrame(
            commandQueue: commandQueue,
            rpd: rpd,
            drawable: drawable,
            drawableSize: drawableSize,
            frontTexture: frontTexture,
            backTexture: backTexture,
            basePipeline: basePipeline,
            shadowPipeline: shadowPipeline,
            meshPipeline: meshPipeline,
            baseDepthState: baseDepthState,
            shadowDepthState: shadowDepthState,
            meshDepthState: meshDepthState
        )
    }

    private func encodeFrame(
        commandQueue: MTLCommandQueue,
        rpd: MTLRenderPassDescriptor,
        drawable: CAMetalDrawable,
        drawableSize: CGSize,
        frontTexture: MTLTexture,
        backTexture: MTLTexture,
        basePipeline: MTLRenderPipelineState,
        shadowPipeline: MTLRenderPipelineState,
        meshPipeline: MTLRenderPipelineState,
        baseDepthState: MTLDepthStencilState,
        shadowDepthState: MTLDepthStencilState,
        meshDepthState: MTLDepthStencilState
    ) {
        let w = Float(drawableSize.width)
        let h = Float(drawableSize.height)
        let aspect = w / max(h, 1.0)
        let p = currentParameters

        let shadowAmount = Float(
            p.shadowStrength * (isDarkTheme ? styleConfig.shadowStrengthDark : styleConfig.shadowStrengthLight)
        )
        var uniforms = PageCurlUniforms(
            viewSize: SIMD2<Float>(w, h),
            progress: Float(p.progress),
            isDark: isDarkTheme ? 1.0 : 0.0,
            bleedThrough: Float(styleConfig.bleedThroughOpacity),
            shadowAmount: shadowAmount,
            darkEdgeHighlight: Float(styleConfig.darkEdgeHighlight),
            paperColor: paperColor,
            coneTheta: Float(p.coneTheta),
            coneApexY: Float(p.coneApexY),
            coneRotation: Float(p.coneRotation),
            coneBlend: Float(p.coneBlend),
            mvp: Self.makePerspectiveMVP(aspect: aspect, usePerspective: !p.isFlat)
        )

        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.depthAttachment.loadAction = .clear
        rpd.depthAttachment.storeAction = .dontCare
        rpd.depthAttachment.clearDepth = 1.0
        rpd.stencilAttachment.loadAction = .clear
        rpd.stencilAttachment.storeAction = .dontCare
        rpd.stencilAttachment.clearStencil = 0

        guard let cb = commandQueue.makeCommandBuffer(),
              let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        // 1. Flat revealed base page.
        enc.setRenderPipelineState(basePipeline)
        enc.setDepthStencilState(baseDepthState)
        enc.setFragmentTexture(backTexture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        // 2. Geometrically aligned cast shadow (each pixel written once via stencil == 0).
        if !p.isFlat && shadowAmount > 0.001 {
            enc.setRenderPipelineState(shadowPipeline)
            enc.setDepthStencilState(shadowDepthState)
            enc.setStencilReferenceValue(1)
            enc.setCullMode(.none)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<PageCurlUniforms>.stride, index: 0)
            enc.setVertexBytes(&grid, length: MemoryLayout<PageCurlGridParams>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<PageCurlUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: meshVertexCount)
        }

        // 3. Curled two-sided 64x96 developable conical mesh.
        enc.setRenderPipelineState(meshPipeline)
        enc.setDepthStencilState(meshDepthState)
        enc.setCullMode(.none)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<PageCurlUniforms>.stride, index: 0)
        enc.setVertexBytes(&grid, length: MemoryLayout<PageCurlGridParams>.stride, index: 1)
        enc.setFragmentTexture(frontTexture, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<PageCurlUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: meshVertexCount)

        enc.endEncoding()
        cb.present(drawable)
        cb.commit()
    }

    /// Matches flat ortho projection at `t == 0` for exact zero-pixel-shift handoff,
    /// and gentle perspective framing (`eyeZ = 4.2`) while curling so margins stay visible.
    static func makePerspectiveMVP(aspect: Float, usePerspective: Bool) -> simd_float4x4 {
        let sx = 2.0 / aspect
        if !usePerspective {
            return simd_float4x4(columns: (
                SIMD4<Float>(sx, 0, 0, 0),
                SIMD4<Float>(0, -2.0, 0, 0),
                SIMD4<Float>(0, 0, -0.2, 0),
                SIMD4<Float>(-1.0, 1.0, 0.5, 1.0)
            ))
        }
        let eyeZ: Float = 4.2
        let near: Float = 0.5
        let far: Float = 10.0
        let top: Float = 0.5 * (near / eyeZ)
        let right: Float = (aspect * 0.5) * (near / eyeZ)
        let p00 = near / right
        let p11 = -near / top
        let p22 = -(far + near) / (far - near)
        let p32 = -(2.0 * far * near) / (far - near)
        let proj = simd_float4x4(columns: (
            SIMD4<Float>(p00, 0, 0, 0),
            SIMD4<Float>(0, p11, 0, 0),
            SIMD4<Float>(0, 0, p22, -1),
            SIMD4<Float>(0, 0, p32, 0)
        ))
        let view = simd_float4x4(columns: (
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(-aspect * 0.5, -0.5, -eyeZ, 1)
        ))
        return proj * view
    }
}

#if os(iOS)
struct PageCurlMetalView: UIViewRepresentable {
    let renderer: PageCurlMetalRenderer
    let isActive: Bool

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        configure(view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        uiView.isPaused = !isActive
        uiView.enableSetNeedsDisplay = !isActive
        if isActive {
            uiView.setNeedsDisplay()
        }
    }

    private func configure(_ view: MTKView) {
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float_stencil8
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.preferredFramesPerSecond = 120
        view.framebufferOnly = true
        view.delegate = renderer
        view.isPaused = !isActive
        view.isUserInteractionEnabled = false
    }
}
#elseif os(macOS)
struct PageCurlMetalView: NSViewRepresentable {
    let renderer: PageCurlMetalRenderer
    let isActive: Bool

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        configure(view)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        nsView.isPaused = !isActive
        nsView.enableSetNeedsDisplay = !isActive
        if isActive {
            nsView.setNeedsDisplay(nsView.bounds)
        }
    }

    private func configure(_ view: MTKView) {
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float_stencil8
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 120
        view.framebufferOnly = true
        view.delegate = renderer
        view.isPaused = !isActive
    }
}
#endif
