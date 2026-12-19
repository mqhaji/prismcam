import CoreVideo
import Metal
import MetalKit
import SwiftUI

// MARK: - Preview Uniforms

/// Uniforms matching `PreviewTransformUniforms` in `PrismShaders.metal`.
private struct PreviewTransformUniforms {
    var scale: SIMD2<Float>
    var offset: SIMD2<Float>
    var rotation: Int32
    var mirrorX: Int32
    var inputType: Int32
    var previewGain: Float
}

// MARK: - Shared Preview Setup

/// Everything the preview shader's Prism uniforms depend on, apart from the display's current headroom.
private struct PreviewInputs: Equatable {
    var settings = PrismSettings.prismRecommended
    var resolved = PrismPrimaryAuthoring.resolve(.prismDefault)
    var splitPosition: Float = 0.0
    var showHDRHighlights = false
    var previewSDRMode = false

    func uniforms(screenHeadroom: Float) -> PrismUniforms {
        let headroom = max(1.0, screenHeadroom)
        let showsHDR = settings.rendersHDR && !previewSDRMode
        return PrismUniforms(
            settings: settings,
            resolved: resolved,
            peakLinear: showsHDR ? min(settings.hdrPeakLinear, headroom) : 1.0,
            outputGamut: previewSDRMode ? settings.sdrOutputGamut : settings.hdrOutputGamut,
            outputTransferMode: 0,
            splitPosition: splitPosition,
            displayHeadroom: headroom,
            gamutWarning: showHDRHighlights,
            sdrPreviewClip: previewSDRMode
        )
    }
}

extension MTKView {
    /// Black, extended linear BT.709 view that presents Prism output in EDR.
    fileprivate static func makeEDRPreview() -> MTKView {
        let view = MTKView(frame: .zero, device: PrismMetalEngine.shared.device)
        view.colorPixelFormat = .rgba16Float
        // Nothing reads the drawable back, so the GPU may keep it losslessly compressed.
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.backgroundColor = .black

        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.colorspace = ColorSpaceFactory.extendedLinearBT709
        }
        return view
    }

    fileprivate var screenHeadroom: Float {
        Float(window?.screen.currentEDRHeadroom ?? 1.0)
    }
}

// MARK: - Live Viewfinder

/// Everything a drawn viewfinder image depends on. Drawing again from an equal state would change nothing.
struct ViewfinderDrawState: Equatable {
    var frameGeneration: UInt64
    var uniformsVersion: UInt64
    var drawableSize: CGSize
}

/// Real-time 60fps Metal EDR viewfinder running the exact Prism v1.1.0 shader live
/// on iPhone 13 Pro's Super Retina XDR display (`wantsExtendedDynamicRangeContent = true`).
struct EDRViewfinderView: UIViewRepresentable {
    /// Focus callbacks receive the AVFoundation point of interest and the touch location in the view.
    typealias FocusHandler = (_ pointOfInterest: CGPoint, _ location: CGPoint) -> Void

    let frameBox: LiveFrameBox
    let settings: PrismSettings
    let resolvedMatrices: PrismResolvedMatrices
    let splitPosition: Float
    let showHDRHighlights: Bool
    let previewSDRMode: Bool
    /// Stops the 60fps render loop entirely (e.g. while the Gallery covers the camera or the app is inactive).
    let isPaused: Bool
    let onTapToFocus: FocusHandler
    let onLongPressToLock: FocusHandler

    private var inputs: PreviewInputs {
        PreviewInputs(
            settings: settings,
            resolved: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(frameBox: frameBox)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView.makeEDRPreview()
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        context.coordinator.attach(to: view, isPaused: isPaused)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        view.addGestureRecognizer(longPress)

        context.coordinator.update(
            inputs: inputs,
            onTapToFocus: onTapToFocus,
            onLongPressToLock: onLongPressToLock
        )
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.update(
            inputs: inputs,
            onTapToFocus: onTapToFocus,
            onLongPressToLock: onLongPressToLock
        )
        context.coordinator.setPaused(isPaused)
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private let frameBox: LiveFrameBox
        private let engine = PrismMetalEngine.shared
        private var textureCache: CVMetalTextureCache?

        private weak var mtkView: MTKView?
        private var desiredPaused = false
        private var isAppActive = UIApplication.shared.applicationState != .background

        private var inputs = PreviewInputs()
        /// Uniforms for `inputs` at `headroom`, reused until either changes.
        private var cachedUniforms: (headroom: Float, uniforms: PrismUniforms)?
        /// Bumped whenever `cachedUniforms` is rebuilt.
        private var uniformsVersion: UInt64 = 0
        /// What the view currently shows. Nil forces the next display tick to draw.
        private(set) var lastDrawn: ViewfinderDrawState?
        private var onTapToFocus: FocusHandler?
        private var onLongPressToLock: FocusHandler?

        init(frameBox: LiveFrameBox) {
            self.frameBox = frameBox
            super.init()
            CVMetalTextureCacheCreate(nil, nil, engine.device, nil, &textureCache)

            let center = NotificationCenter.default
            for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
                center.addObserver(self, selector: #selector(appDidBecomeInactive), name: name, object: nil)
            }
            center.addObserver(
                self,
                selector: #selector(appDidBecomeActive),
                name: UIApplication.didBecomeActiveNotification,
                object: nil
            )
        }

        isolated deinit {
            NotificationCenter.default.removeObserver(self)
            releaseCameraTextures()
        }

        // MARK: Pausing

        func attach(to view: MTKView, isPaused: Bool) {
            mtkView = view
            view.delegate = self
            view.isPaused = isPaused || !isAppActive
            desiredPaused = isPaused
        }

        func setPaused(_ isPaused: Bool) {
            desiredPaused = isPaused
            applyPause()
        }

        /// UIKit posts this on the main thread and waits for it, so the render loop has stopped before iOS
        /// takes GPU access away. SwiftUI's `scenePhase` update can arrive too late for that.
        @objc private func appDidBecomeInactive() {
            isAppActive = false
            applyPause()
        }

        @objc private func appDidBecomeActive() {
            isAppActive = true
            // A frame submitted on the way out may never have reached the display.
            lastDrawn = nil
            applyPause()
        }

        private func applyPause() {
            let isPaused = desiredPaused || !isAppActive
            guard let mtkView, mtkView.isPaused != isPaused else { return }
            mtkView.isPaused = isPaused
            lastDrawn = nil
            if isPaused {
                releaseCameraTextures()
            }
        }

        // MARK: Inputs

        fileprivate func update(
            inputs: PreviewInputs,
            onTapToFocus: FocusHandler?,
            onLongPressToLock: FocusHandler?
        ) {
            if inputs != self.inputs {
                self.inputs = inputs
                cachedUniforms = nil
            }
            self.onTapToFocus = onTapToFocus
            self.onLongPressToLock = onLongPressToLock
        }

        /// Returns the pixel buffers of finished frames to the camera, whose small pool the texture cache would
        /// otherwise keep occupied.
        private func releaseCameraTextures() {
            if let textureCache {
                CVMetalTextureCacheFlush(textureCache, 0)
            }
        }

        private func uniforms(screenHeadroom: Float) -> PrismUniforms {
            if let cachedUniforms, cachedUniforms.headroom == screenHeadroom {
                return cachedUniforms.uniforms
            }
            let uniforms = inputs.uniforms(screenHeadroom: screenHeadroom)
            cachedUniforms = (screenHeadroom, uniforms)
            uniformsVersion += 1
            return uniforms
        }

        // MARK: Gestures

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            notify(onTapToFocus, from: recognizer)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            notify(onLongPressToLock, from: recognizer)
        }

        private func notify(_ handler: FocusHandler?, from recognizer: UIGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let loc = recognizer.location(in: view)
            // Portrait camera coordinates: AVFoundation expects (y/h, 1 - x/w) in landscape-right sensor space
            let nx = max(0, min(1, loc.y / view.bounds.height))
            let ny = max(0, min(1, 1.0 - loc.x / view.bounds.width))
            handler?(CGPoint(x: nx, y: ny), loc)
        }

        // MARK: Drawing

        /// The textures of one camera frame, which keep its pixel buffer from being reused for a newer frame.
        /// Sendable because nothing touches them after encoding: the GPU's completion handler only lets go.
        private struct CameraTextures: @unchecked Sendable {
            let primary: CVMetalTexture
            let secondary: CVMetalTexture
            /// `PreviewTransformUniforms.inputType`.
            let inputType: Int32
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            // While the app leaves the foreground, iOS rejects GPU work and `currentDrawable` can block.
            guard isAppActive, !view.isPaused, UIApplication.shared.applicationState == .active else { return }
            releaseCameraTextures()

            guard let frame = frameBox.latest() else { return }
            var prismUniforms = uniforms(screenHeadroom: view.screenHeadroom)
            let drawState = ViewfinderDrawState(
                frameGeneration: frame.generation,
                uniformsVersion: uniformsVersion,
                drawableSize: view.drawableSize
            )
            // The camera delivers fewer frames than the display refreshes: skip ticks that would repeat one.
            guard drawState != lastDrawn else { return }

            let pixelBuffer = frame.buffer
            let pixW = CVPixelBufferGetWidth(pixelBuffer)
            let pixH = CVPixelBufferGetHeight(pixelBuffer)
            guard pixW > 0, pixH > 0,
                let textures = makeCameraTextures(from: pixelBuffer),
                let primaryTex = CVMetalTextureGetTexture(textures.primary),
                let secondaryTex = CVMetalTextureGetTexture(textures.secondary),
                let drawable = view.currentDrawable,
                let passDesc = view.currentRenderPassDescriptor,
                let cb = engine.commandQueue.makeCommandBuffer(),
                let enc = cb.makeRenderCommandEncoder(descriptor: passDesc)
            else {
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

            var xform = PreviewTransformUniforms(
                scale: scale,
                offset: .zero,
                rotation: 0,
                mirrorX: frame.isFrontCamera ? 1 : 0,
                inputType: textures.inputType,
                previewGain: 1.0
            )

            enc.setRenderPipelineState(engine.previewRenderPipeline)
            enc.setFragmentTexture(primaryTex, index: 0)
            enc.setFragmentTexture(secondaryTex, index: 1)
            enc.setFragmentBytes(&prismUniforms, length: MemoryLayout<PrismUniforms>.stride, index: 0)
            enc.setFragmentBytes(&xform, length: MemoryLayout<PreviewTransformUniforms>.stride, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            cb.addCompletedHandler { @Sendable _ in
                withExtendedLifetime(textures) {}
            }
            cb.present(drawable)
            cb.commit()
            lastDrawn = drawState
        }

        private func makeCameraTextures(from buffer: CVPixelBuffer) -> CameraTextures? {
            let lumaFormat: MTLPixelFormat
            let chromaFormat: MTLPixelFormat
            let inputType: Int32
            switch CVPixelBufferGetPixelFormatType(buffer) {
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
                (lumaFormat, chromaFormat, inputType) = (.r16Unorm, .rg16Unorm, 1)
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
                (lumaFormat, chromaFormat, inputType) = (.r8Unorm, .rg8Unorm, 2)
            default:  // BGRA sRGB
                guard let color = makeCVTexture(buffer: buffer, format: .bgra8Unorm, plane: 0) else { return nil }
                return CameraTextures(primary: color, secondary: color, inputType: 3)
            }
            guard let luma = makeCVTexture(buffer: buffer, format: lumaFormat, plane: 0),
                let chroma = makeCVTexture(buffer: buffer, format: chromaFormat, plane: 1)
            else {
                return nil
            }
            return CameraTextures(primary: luma, secondary: chroma, inputType: inputType)
        }

        private func makeCVTexture(buffer: CVPixelBuffer, format: MTLPixelFormat, plane: Int) -> CVMetalTexture? {
            guard let textureCache else { return nil }
            let w = CVPixelBufferGetWidthOfPlane(buffer, plane)
            let h = CVPixelBufferGetHeightOfPlane(buffer, plane)
            let width = w > 0 ? w : CVPixelBufferGetWidth(buffer)
            let height = h > 0 ? h : CVPixelBufferGetHeight(buffer)
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, buffer, nil, format, width, height, plane, &cvTex
            )
            return status == kCVReturnSuccess ? cvTex : nil
        }
    }
}

// MARK: - Static RAW Preview

/// Static Metal EDR Image View for the non-destructive RAW Lab (`DevelopView`).
/// Displays a linear BT.709 `MTLTexture` through Prism in true XDR HDR with live SDR/HDR split slider!
struct EDRStaticPreviewView: UIViewRepresentable {
    let linearTexture: MTLTexture?
    let settings: PrismSettings
    let resolvedMatrices: PrismResolvedMatrices
    let splitPosition: Float
    let showHDRHighlights: Bool
    let previewSDRMode: Bool
    let zoom: PhotoZoom

    private var inputs: PreviewInputs {
        PreviewInputs(
            settings: settings,
            resolved: resolvedMatrices,
            splitPosition: splitPosition,
            showHDRHighlights: showHDRHighlights,
            previewSDRMode: previewSDRMode
        )
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView.makeEDRPreview()
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.delegate = context.coordinator
        context.coordinator.update(texture: linearTexture, inputs: inputs, zoom: zoom)
        view.setNeedsDisplay()
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        let changed = context.coordinator.update(texture: linearTexture, inputs: inputs, zoom: zoom)
        // Skip redundant Metal redraws on unrelated SwiftUI updates (sheets, toasts, export state).
        if changed {
            uiView.setNeedsDisplay()
        }
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private let engine = PrismMetalEngine.shared
        private var texture: MTLTexture?
        private var inputs = PreviewInputs()
        private var zoom = PhotoZoom.identity
        /// Set when a draw was due in the background; it is made up for on return.
        private weak var undrawnView: MTKView?

        override init() {
            super.init()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(appDidBecomeActive),
                name: UIApplication.didBecomeActiveNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func appDidBecomeActive() {
            undrawnView?.setNeedsDisplay()
            undrawnView = nil
        }

        /// Stores the inputs and returns whether any of them changed since the last draw request.
        @discardableResult
        fileprivate func update(texture: MTLTexture?, inputs: PreviewInputs, zoom: PhotoZoom) -> Bool {
            guard texture !== self.texture || inputs != self.inputs || zoom != self.zoom else { return false }
            self.texture = texture
            self.inputs = inputs
            self.zoom = zoom
            return true
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay()
        }

        func draw(in view: MTKView) {
            // iOS rejects GPU work from the background, and `currentDrawable` can block there.
            guard UIApplication.shared.applicationState != .background else {
                undrawnView = view
                return
            }
            guard let tex = texture,
                let drawable = view.currentDrawable,
                let passDesc = view.currentRenderPassDescriptor,
                let cb = engine.commandQueue.makeCommandBuffer(),
                let enc = cb.makeRenderCommandEncoder(descriptor: passDesc)
            else {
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

            var prismUniforms = inputs.uniforms(screenHeadroom: view.screenHeadroom)

            var xform = PreviewTransformUniforms(
                scale: scale,
                offset: -pan * scale,
                rotation: 0,
                mirrorX: 0,
                inputType: 0,
                previewGain: 1.0
            )

            enc.setRenderPipelineState(engine.previewRenderPipeline)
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
