import CoreImage
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// MARK: - Result

/// Output of linear RAW demosaicing + dual SDR/HDR Prism tonemapping.
struct ProcessedRAWResult {
    /// Linear BT.709 SDR rendition (Prism peak = 1.0), ready for Gamma 2.2 ICC / sRGB encoding.
    let sdrImage: CIImage
    /// Linear BT.709 HDR rendition (Prism peak = exp2(hdrPeakStops)), nil for SDR exports and 0 EV peaks.
    let hdrImage: CIImage?
    /// Measured peak & HDR coverage of the HDR output.
    let hdrMetrics: HDRFrameMetrics
}

// MARK: - Processor

/// Decodes Bayer RAW or Linear ProRAW DNG data into pure scene-linear BT.709 floats
/// with ALL Apple tone curves, local tone mapping, gamut mapping, and sharpening disabled,
/// then applies Prism v1.1.0 in Metal for both SDR and restrained HDR renditions.
final class RAWProcessor: @unchecked Sendable {
    enum ProcessingError: LocalizedError {
        case invalidRAWData
        case rawOutputUnavailable
        case emptyImageExtent

        var errorDescription: String? {
            switch self {
            case .invalidRAWData: return "Could not initialize CIRAWFilter from captured DNG data."
            case .rawOutputUnavailable: return "RAW demosaic produced no output image."
            case .emptyImageExtent: return "RAW image has empty dimensions."
            }
        }
    }

    private let engine: PrismMetalEngine

    init(engine: PrismMetalEngine = .shared) {
        self.engine = engine
    }

    // MARK: - Linear Demosaic

    /// Demosaics a DNG into an unbounded float linear BT.709 Metal texture.
    /// Re-usable in the RAW Lab so adjusting Prism sliders doesn't re-demosaic the DNG!
    /// - Parameter pixelFormat: `.rgba32Float` (default) for full-fidelity export; the interactive RAW Lab
    ///   preview passes `.rgba16Float` (still unbounded: negatives and values up to 65504) to cut GPU memory 2×.
    func decodeLinearRAWToTexture(
        dngData: Data,
        settings: PrismSettings,
        scaleFactor: Float = 1.0,
        pixelFormat: MTLPixelFormat = .rgba32Float
    ) throws -> (texture: MTLTexture, metadata: [String: Any]) {
        guard let rawFilter = CIRAWFilter(imageData: dngData, identifierHint: UTType.rawImage.identifier) else {
            throw ProcessingError.invalidRAWData
        }

        // 1. Disable ALL Apple computational tone curves, local tone mapping, gamut mapping, and sharpening.
        rawFilter.boostAmount = 0.0
        rawFilter.boostShadowAmount = 0.0
        if rawFilter.isLocalToneMapSupported {
            rawFilter.localToneMapAmount = 0.0
        }
        rawFilter.isGamutMappingEnabled = false
        rawFilter.extendedDynamicRangeAmount = 2.0

        if rawFilter.isSharpnessSupported {
            rawFilter.sharpnessAmount = 0.0
        }
        if rawFilter.isContrastSupported {
            rawFilter.contrastAmount = 0.0
        }
        if rawFilter.isDetailSupported {
            rawFilter.detailAmount = 0.0
        }
        if rawFilter.isMoireReductionSupported {
            rawFilter.moireReductionAmount = 0.0
        }

        // 2. User-controlled optical / denoise parameters
        if rawFilter.isLuminanceNoiseReductionSupported {
            rawFilter.luminanceNoiseReductionAmount = settings.luminanceNoiseReduction
        }
        if rawFilter.isColorNoiseReductionSupported {
            rawFilter.colorNoiseReductionAmount = settings.colorNoiseReduction
        }
        if rawFilter.isLensCorrectionSupported {
            rawFilter.isLensCorrectionEnabled = settings.lensCorrectionEnabled
        }
        if rawFilter.isHighlightRecoverySupported {
            rawFilter.isHighlightRecoveryEnabled = settings.highlightRecoveryEnabled
        }

        rawFilter.scaleFactor = max(0.1, min(1.0, scaleFactor))

        // 3. Always demosaic at the camera's as-shot white balance. User temp / tint trims are applied
        // on the GPU (`PrismWhiteBalance`), so `neutralTemperature` / `neutralTint` are never written here.

        // Read metadata and ensure upright orientation is baked into the pixels
        var metadata = (rawFilter.properties as? [String: Any]) ?? [:]
        if let rawOrient = metadata[kCGImagePropertyOrientation as String] as? UInt32,
            let orient = CGImagePropertyOrientation(rawValue: rawOrient)
        {
            rawFilter.orientation = orient
        }
        // Clear orientation keys because CIRAWFilter now outputs upright pixels
        metadata[kCGImagePropertyOrientation as String] = 1
        if var tiff = metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            metadata[kCGImagePropertyTIFFDictionary as String] = tiff
        }

        guard let linearCI = rawFilter.outputImage else {
            throw ProcessingError.rawOutputUnavailable
        }
        let linearTex = try renderLinearTexture(from: linearCI, pixelFormat: pixelFormat)
        return (linearTex, metadata)
    }

    /// Renders `image`, shifted to the origin, into an unbounded linear BT.709 float texture
    /// (preserving negative wide-gamut & >1.0 HDR values!).
    private func renderLinearTexture(from image: CIImage, pixelFormat: MTLPixelFormat) throws -> MTLTexture {
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0 else {
            throw ProcessingError.emptyImageExtent
        }
        let originNormalized = image.transformed(
            by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
        )
        let texture = try engine.makeFloatTexture(
            width: Int(extent.width),
            height: Int(extent.height),
            pixelFormat: pixelFormat
        )
        guard let cb = engine.commandQueue.makeCommandBuffer() else {
            throw PrismMetalEngine.EngineError.commandBufferFailed("Could not create command buffer for linear render")
        }
        engine.ciContext.render(
            originNormalized,
            to: texture,
            commandBuffer: cb,
            bounds: CGRect(origin: .zero, size: extent.size),
            colorSpace: ColorSpaceFactory.extendedLinearBT709
        )
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw PrismMetalEngine.EngineError.commandBufferFailed(err.localizedDescription)
        }
        return texture
    }

    // MARK: - Prism Passes

    /// Runs full RAW decode + the Prism tonemapping passes that `range` needs for export.
    func processRAWForExport(
        dngData: Data,
        settings: PrismSettings,
        range: ExportDynamicRange = .hdr
    ) throws -> ProcessedRAWResult {
        let decoded = try decodeLinearRAWToTexture(dngData: dngData, settings: settings, scaleFactor: 1.0)
        return try runDualPrismPasses(
            linearTexture: decoded.texture,
            metadata: decoded.metadata,
            settings: settings,
            range: range
        )
    }

    /// Runs the same passes on an already-rendered photo (HEIC / JPEG), for cameras without RAW capture.
    func processImageForExport(
        imageData: Data,
        settings: PrismSettings,
        range: ExportDynamicRange = .hdr
    ) throws -> ProcessedRAWResult {
        guard let image = CIImage(data: imageData, options: [.applyOrientationProperty: true]) else {
            throw ProcessingError.invalidRAWData
        }
        return try runDualPrismPasses(
            linearTexture: renderLinearTexture(from: image, pixelFormat: .rgba32Float),
            metadata: image.properties,
            settings: settings,
            range: range
        )
    }

    /// Runs the SDR (peak = 1.0) and, when `range` calls for a gain map, HDR (peak = exp2(hdrPeakStops))
    /// Prism passes on an already-demosaiced linear texture. SDR exports skip the HDR pass and its statistics.
    func runDualPrismPasses(
        linearTexture: MTLTexture,
        metadata: [String: Any],
        settings: PrismSettings,
        range: ExportDynamicRange = .hdr
    ) throws -> ProcessedRAWResult {
        let resolved = PrismPrimaryAuthoring.resolve(settings.flight)

        // 1. SDR rendition (tone_map_peak = 1.0)
        // If user chose `gamma22RawSRGBTag`, transfer mode 3 pre-compensates linear values so sRGB/P3
        // encoding writes exact L^(1/2.2) bytes.
        let sdrTransferMode: Int32 = (settings.sdrTransferFunction == .gamma22RawSRGBTag) ? 3 : 0
        let sdrUniforms = PrismUniforms(
            settings: settings,
            resolved: resolved,
            peakLinear: 1.0,
            outputGamut: settings.sdrOutputGamut,
            outputTransferMode: sdrTransferMode
        )

        // 2. Restrained HDR rendition, always linear BT.709 for the ISO gain map calculation
        let hdrUniforms =
            settings.includesHDRGainMap(for: range)
            ? PrismUniforms(
                settings: settings,
                resolved: resolved,
                peakLinear: settings.hdrPeakLinear,
                outputGamut: settings.hdrOutputGamut,
                outputTransferMode: 0
            )
            : nil

        let output = try engine.runDualPrismCompute(
            inputTexture: linearTexture,
            sdrUniforms: sdrUniforms,
            hdrUniforms: hdrUniforms
        )
        let imageOptions: [CIImageOption: Any] = [.colorSpace: ColorSpaceFactory.extendedLinearBT709]
        guard let sdrCI = CIImage(mtlTexture: output.sdrTexture, options: imageOptions) else {
            throw ProcessingError.rawOutputUnavailable
        }
        let hdrCI = output.hdrTexture.flatMap { CIImage(mtlTexture: $0, options: imageOptions) }

        // Attach EXIF/TIFF/GPS metadata to primary SDR image
        var taggedMetadata = metadata
        if var tiff = taggedMetadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFSoftware as String] = "PrismCam (Prism v1.1.0)"
            taggedMetadata[kCGImagePropertyTIFFDictionary as String] = tiff
        } else {
            taggedMetadata[kCGImagePropertyTIFFDictionary as String] = [
                kCGImagePropertyTIFFSoftware as String: "PrismCam (Prism v1.1.0)"
            ]
        }
        let sdrWithMeta = sdrCI.settingProperties(taggedMetadata)

        return ProcessedRAWResult(
            sdrImage: sdrWithMeta,
            hdrImage: hdrCI,
            hdrMetrics: output.hdrMetrics
        )
    }
}
