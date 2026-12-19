import CoreVideo
import Metal
import MetalKit
import SwiftUI
import simd

/// Uniforms matching `PreviewTransformUniforms` in `PrismShaders.metal`.
private struct PreviewTransformUniforms {
    var scale: SIMD2<Float>
    var offset: SIMD2<Float>
    var rotation: Int32
    var mirrorX: Int32
    var inputType: Int32
    var previewGain: Float
}

/// Real-time 60fps Metal EDR viewfinder running the exact Prism v1.0.0 shader live
/// on iPhone 13 Pro's Super Retina XDR display (`wantsExtendedDynamicRangeContent = true`).
public struct EDRViewfinderView: UIViewRepresentable {
    public let frameBox: LiveFrameBox
    public let settings: PrismSettings
    public let resolvedMatrices: PrismResolvedMatrices
    public let splitPosition: Float
    public let showHDRHighlights: Bool
    public let previewSDRMode: Bool
    /// Stops the 60fps render loop entirely (e.g. while the Gallery covers the camera).
    public let isPaused: Bool
    /// Focus callbacks receive the AVFoundation point of interest and the touch location in the view.
    public typealias FocusHandler = (_ pointOfInterest: CGPoint, _ location: CGPoint) -> Void
    public var onTapToFocus: FocusHandler?
    public var onLongPressToLock: FocusHandler?

    public init(
        frameBox: LiveFrameBox,
        settings: PrismSettings,
        resolvedMatrices: PrismResolvedMatrices,
        splitPosition: Float = 0.0,
        showHDRHighlights: Bool = false,
        previewSDRMode: Bool = false,
        isPaused: Bool = false,
        onTapToFocus: FocusHandler? = nil,
        onLongPressToLock: FocusHandler? = nil
    ) {
        self.frameBox = frameBox
        self.settings = settings
        self.resolvedMatrices = resolvedMatrices
        self.splitPosition = splitPosition
        self.showHDRHighlights = showHDRHighlights
        self.previewSDRMode = previewSDRMode
        self.isPaused = isPaused
        self.onTapToFocus = onTapToFocus
        self.onLongPressToLock = onLongPressToLock
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(frameBox: frameBox)
    }

    public func makeUIView(context: Context) -> MTKView {
        let engine = PrismMetalEngine.shared
        let view = MTKView(frame: .zero, device: engine.device)
        view.colorPixelFormat = .rgba16Float
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = isPaused
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.backgroundColor = .black

        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.colorspace = ColorSpaceFactory.extendedLinearBT709
        }

        view.delegate = context.coordinator

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        view.addGestureRecognizer(longPress)

        context.coordinator.update(
            settings: settings,
            resolved: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode,
            onTapToFocus: onTapToFocus,
            onLongPressToLock: onLongPressToLock
        )
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.update(
            settings: settings,
            resolved: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode,
            onTapToFocus: onTapToFocus,
            onLongPressToLock: onLongPressToLock
        )
        if uiView.isPaused != isPaused {
            uiView.isPaused = isPaused
        }
    }

    public final class Coordinator: NSObject, MTKViewDelegate {
        private let frameBox: LiveFrameBox
        private let engine = PrismMetalEngine.shared
        private var textureCache: CVMetalTextureCache?

        private var settings = PrismSettings.prismRecommended
        private var resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
        private var splitPosition: Float = 0.0
        private var showHDRHighlights = false
        private var previewSDRMode = false
        private var onTapToFocus: FocusHandler?
        private var onLongPressToLock: FocusHandler?

        init(frameBox: LiveFrameBox) {
            self.frameBox = frameBox
            super.init()
            CVMetalTextureCacheCreate(nil, nil, engine.device, nil, &textureCache)
        }

        func update(
            settings: PrismSettings,
            resolved: PrismResolvedMatrices,
            splitPosition: Float,
            showHDRHighlights: Bool,
            previewSDRMode: Bool,
            onTapToFocus: FocusHandler?,
            onLongPressToLock: FocusHandler?
        ) {
            self.settings = settings
            self.resolved = resolved
            self.splitPosition = splitPosition
            self.showHDRHighlights = showHDRHighlights
            self.previewSDRMode = previewSDRMode
            self.onTapToFocus = onTapToFocus
            self.onLongPressToLock = onLongPressToLock
        }

        @MainActor
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            notify(onTapToFocus, from: recognizer)
        }

        @MainActor
        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            notify(onLongPressToLock, from: recognizer)
        }

        @MainActor
        private func notify(_ handler: FocusHandler?, from recognizer: UIGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let loc = recognizer.location(in: view)
            // Portrait camera coordinates: AVFoundation expects (y/h, 1 - x/w) in landscape-right sensor space
            let nx = max(0, min(1, loc.y / view.bounds.height))
            let ny = max(0, min(1, 1.0 - loc.x / view.bounds.width))
            handler?(CGPoint(x: nx, y: ny), loc)
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard let frame = frameBox.latest(),
                  let cache = textureCache,
                  let drawable = view.currentDrawable,
                  let passDesc = view.currentRenderPassDescriptor,
                  let cb = engine.commandQueue.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }

            let pixelBuffer = frame.buffer
            let pixW = CVPixelBufferGetWidth(pixelBuffer)
            let pixH = CVPixelBufferGetHeight(pixelBuffer)
            guard pixW > 0, pixH > 0 else {
                enc.endEncoding()
                return
            }

            let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
            var tex0: MTLTexture?
            var tex1: MTLTexture?
            var inputType: Int32 = 3 // BGRA sRGB default

            if pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
               pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange {
                tex0 = makeCVTexture(cache: cache, buffer: pixelBuffer, format: .r16Unorm, plane: 0)
                tex1 = makeCVTexture(cache: cache, buffer: pixelBuffer, format: .rg16Unorm, plane: 1)
                inputType = 1
            } else if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                      pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                tex0 = makeCVTexture(cache: cache, buffer: pixelBuffer, format: .r8Unorm, plane: 0)
                tex1 = makeCVTexture(cache: cache, buffer: pixelBuffer, format: .rg8Unorm, plane: 1)
                inputType = 2
            } else {
                tex0 = makeCVTexture(cache: cache, buffer: pixelBuffer, format: .bgra8Unorm, plane: 0)
                tex1 = tex0
                inputType = 3
            }

            guard let primaryTex = tex0, let secondaryTex = tex1 else {
                enc.endEncoding()
                return
            }

            // Compute aspect-fit scale inside the MTKView so full 4:3 RAW frame is visible without hidden cropping
            let viewW = Float(view.drawableSize.width)
            let viewH = Float(view.drawableSize.height)
            let viewAspect = viewW / max(1.0, viewH)
            let imgAspect = Float(pixW) / max(1.0, Float(pixH))

            var scale = SIMD2<Float>(1, 1)
            if viewAspect > imgAspect {
                scale.x = viewAspect / imgAspect
            } else {
                scale.y = imgAspect / viewAspect
            }

            let screenHeadroom = Float(view.window?.screen.currentEDRHeadroom ?? 1.0)
            let desiredPeak = (settings.exportFormat.includesHDRGainMap && !previewSDRMode)
                ? min(settings.hdrPeakLinear, max(1.0, screenHeadroom))
                : 1.0

            var prismUniforms = PrismUniforms(
                settings: settings,
                resolved: resolved,
                peakLinear: desiredPeak,
                outputGamut: previewSDRMode ? settings.sdrOutputGamut : settings.hdrOutputGamut,
                outputTransferMode: 0,
                splitPosition: splitPosition,
                displayHeadroom: max(1.0, screenHeadroom),
                gamutWarning: showHDRHighlights,
                sdrPreviewClip: previewSDRMode
            )

            var xform = PreviewTransformUniforms(
                scale: scale,
                offset: .zero,
                rotation: 0,
                mirrorX: frame.isFrontCamera ? 1 : 0,
                inputType: inputType,
                previewGain: 1.0
            )

            enc.setRenderPipelineState(engine.previewRenderPipeline)
            enc.setVertexBytes(&xform, length: MemoryLayout<PreviewTransformUniforms>.stride, index: 0)
            enc.setFragmentTexture(primaryTex, index: 0)
            enc.setFragmentTexture(secondaryTex, index: 1)
            enc.setFragmentBytes(&prismUniforms, length: MemoryLayout<PrismUniforms>.stride, index: 0)
            enc.setFragmentBytes(&xform, length: MemoryLayout<PreviewTransformUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            cb.present(drawable)
            cb.commit()
        }

        private func makeCVTexture(
            cache: CVMetalTextureCache,
            buffer: CVPixelBuffer,
            format: MTLPixelFormat,
            plane: Int
        ) -> MTLTexture? {
            let w = CVPixelBufferGetWidthOfPlane(buffer, plane)
            let h = CVPixelBufferGetHeightOfPlane(buffer, plane)
            let width = w > 0 ? w : CVPixelBufferGetWidth(buffer)
            let height = h > 0 ? h : CVPixelBufferGetHeight(buffer)
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, buffer, nil, format, width, height, plane, &cvTex
            )
            guard status == kCVReturnSuccess, let cvTex else { return nil }
            return CVMetalTextureGetTexture(cvTex)
        }
    }
}

/// Static Metal EDR Image View for the non-destructive RAW Lab (`DevelopView`).
/// Displays a linear BT.709 `MTLTexture` through Prism in true XDR HDR with live SDR/HDR split slider!
public struct EDRStaticPreviewView: UIViewRepresentable {
    public let linearTexture: MTLTexture?
    public let settings: PrismSettings
    public let resolvedMatrices: PrismResolvedMatrices
    public let splitPosition: Float
    public let showHDRHighlights: Bool
    public let previewSDRMode: Bool
    var zoom: PhotoZoom = .identity

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeUIView(context: Context) -> MTKView {
        let engine = PrismMetalEngine.shared
        let view = MTKView(frame: .zero, device: engine.device)
        view.colorPixelFormat = .rgba16Float
        view.framebufferOnly = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.backgroundColor = .black

        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.colorspace = ColorSpaceFactory.extendedLinearBT709
        }

        view.delegate = context.coordinator
        context.coordinator.update(
            texture: linearTexture,
            settings: settings,
            resolved: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode,
            zoom: zoom
        )
        view.setNeedsDisplay()
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        let changed = context.coordinator.update(
            texture: linearTexture,
            settings: settings,
            resolved: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode,
            zoom: zoom
        )
        // Skip redundant Metal redraws on unrelated SwiftUI updates (sheets, toasts, export state).
        if changed {
            uiView.setNeedsDisplay()
        }
    }

    public final class Coordinator: NSObject, MTKViewDelegate {
        private let engine = PrismMetalEngine.shared
        private var texture: MTLTexture?
        private var settings = PrismSettings.prismRecommended
        private var resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
        private var splitPosition: Float = 0.0
        private var showHDRHighlights = false
        private var previewSDRMode = false
        private var zoom = PhotoZoom.identity

        /// Stores the inputs and returns whether any of them changed since the last draw request.
        @discardableResult
        func update(
            texture: MTLTexture?,
            settings: PrismSettings,
            resolved: PrismResolvedMatrices,
            splitPosition: Float,
            showHDRHighlights: Bool,
            previewSDRMode: Bool,
            zoom: PhotoZoom
        ) -> Bool {
            let changed = texture !== self.texture
                || settings != self.settings
                || resolved != self.resolved
                || splitPosition != self.splitPosition
                || showHDRHighlights != self.showHDRHighlights
                || previewSDRMode != self.previewSDRMode
                || zoom != self.zoom
            guard changed else { return false }
            self.texture = texture
            self.settings = settings
            self.resolved = resolved
            self.splitPosition = splitPosition
            self.showHDRHighlights = showHDRHighlights
            self.previewSDRMode = previewSDRMode
            self.zoom = zoom
            return true
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay()
        }

        public func draw(in view: MTKView) {
            guard let tex = texture,
                  let drawable = view.currentDrawable,
                  let passDesc = view.currentRenderPassDescriptor,
                  let cb = engine.commandQueue.makeCommandBuffer(),
                  let enc = cb.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }

            let viewW = Float(view.drawableSize.width)
            let viewH = Float(view.drawableSize.height)
            let viewAspect = viewW / max(1.0, viewH)
            let imgAspect = Float(tex.width) / max(1.0, Float(tex.height))

            // CIContext.render(toMTLTexture:) writes bottom-up (row 0 = image bottom),
            // so invert Y scale here to display upright in MTKView's top-down texture UV space.
            var scale = SIMD2<Float>(1, -1)
            if viewAspect > imgAspect {
                scale.x = viewAspect / imgAspect
            } else {
                scale.y = -(imgAspect / viewAspect)
            }

            // Zoom / pan while sampling: a canvas point `v` shows photo point `(v - offset) / zoom`.
            scale /= Float(max(zoom.scale, 1))
            let pan = SIMD2<Float>(
                Float(zoom.offset.width / max(view.bounds.width, 1)),
                Float(zoom.offset.height / max(view.bounds.height, 1))
            )

            let screenHeadroom = Float(view.window?.screen.currentEDRHeadroom ?? 1.0)
            let desiredPeak = (settings.exportFormat.includesHDRGainMap && !previewSDRMode)
                ? min(settings.hdrPeakLinear, max(1.0, screenHeadroom))
                : 1.0

            var prismUniforms = PrismUniforms(
                settings: settings,
                resolved: resolved,
                peakLinear: desiredPeak,
                outputGamut: previewSDRMode ? settings.sdrOutputGamut : settings.hdrOutputGamut,
                outputTransferMode: 0,
                splitPosition: splitPosition,
                displayHeadroom: max(1.0, screenHeadroom),
                gamutWarning: showHDRHighlights,
                sdrPreviewClip: previewSDRMode
            )

            var xform = PreviewTransformUniforms(
                scale: scale,
                offset: -pan * scale,
                rotation: 0,
                mirrorX: 0,
                inputType: 0,
                previewGain: 1.0
            )

            enc.setRenderPipelineState(engine.previewRenderPipeline)
            enc.setVertexBytes(&xform, length: MemoryLayout<PreviewTransformUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentTexture(tex, index: 1)
            enc.setFragmentBytes(&prismUniforms, length: MemoryLayout<PrismUniforms>.stride, index: 0)
            enc.setFragmentBytes(&xform, length: MemoryLayout<PreviewTransformUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            cb.present(drawable)
            cb.commit()
        }
    }
}
