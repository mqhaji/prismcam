import CoreImage
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Encodes Prism SDR + HDR outputs into HEIC 10-bit or JPEG with Pure Gamma 2.2 ICC
/// and an ISO 21496-1 RGB Gain Map, then saves to the user's Photos library.
public final class PhotoExporter: @unchecked Sendable {
    public enum ExportError: LocalizedError {
        case encodingFailed
        case photosPermissionDenied
        case saveFailed(String)

        public var errorDescription: String? {
            switch self {
            case .encodingFailed: return "Failed to encode processed image."
            case .photosPermissionDenied: return "Photos library permission is required to save photos."
            case .saveFailed(let msg): return "Failed to save to Photos: \(msg)"
            }
        }
    }

    private let engine: PrismMetalEngine

    public init(engine: PrismMetalEngine = .shared) {
        self.engine = engine
    }

    /// Encodes the processed dual-rendition result to HEIC or JPEG bytes.
    public func encode(result: ProcessedRAWResult, settings: PrismSettings) throws -> (data: Data, fileExtension: String, utType: UTType) {
        let sdrColorSpace = ColorSpaceFactory.sdrColorSpace(
            gamut: settings.sdrOutputGamut,
            transfer: settings.sdrTransferFunction
        )

        var options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): settings.compressionQuality
        ]

        // Attach HDR rendition with exact GPU-measured headroom (bounded by user's hdrPeakLinear)
        // for ISO 21496-1 RGB Gain Map generation. Using explicit `settingContentHeadroom(_:)` ensures
        // restrained specular-only HDR photos (e.g. 1–10% highlight pixels) never get stripped by
        // CoreImage's average-light-level stats heuristic.
        if settings.exportFormat.includesHDRGainMap, let hdrCI = result.hdrImage {
            let measuredHeadroom = min(settings.hdrPeakLinear, max(result.hdrMetrics.peakLinear, 1.0))
            if measuredHeadroom > 1.02 {
                options[.hdrImage] = hdrCI.settingContentHeadroom(measuredHeadroom)
                options[.hdrGainMapAsRGB] = true
            }
        }

        let encodedData: Data?
        let fileExt: String
        let utType: UTType

        switch settings.exportFormat {
        case .heic10GainMap, .heic10SDR:
            encodedData = try engine.ciContext.heif10Representation(
                of: result.sdrImage,
                colorSpace: sdrColorSpace,
                options: options
            )
            fileExt = "heic"
            utType = .heic
        case .jpegGainMap, .jpegSDR:
            encodedData = engine.ciContext.jpegRepresentation(
                of: result.sdrImage,
                colorSpace: sdrColorSpace,
                options: options
            )
            fileExt = "jpg"
            utType = .jpeg
        }

        guard let data = encodedData else {
            throw ExportError.encodingFailed
        }
        return (data, fileExt, utType)
    }

    /// Encodes and saves the photo (plus optional original DNG) directly into the iOS Photos library.
    public func exportToPhotos(
        result: ProcessedRAWResult,
        rawDNGData: Data?,
        settings: PrismSettings
    ) async throws -> Data {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw ExportError.photosPermissionDenied
        }

        let encoded = try encode(result: result, settings: settings)

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let photoOptions = PHAssetResourceCreationOptions()
            photoOptions.uniformTypeIdentifier = encoded.utType.identifier
            request.addResource(with: .photo, data: encoded.data, options: photoOptions)

            if settings.saveRawDNGToPhotos, let dng = rawDNGData {
                let rawOptions = PHAssetResourceCreationOptions()
                rawOptions.uniformTypeIdentifier = UTType.rawImage.identifier
                request.addResource(with: .alternatePhoto, data: dng, options: rawOptions)
            }
        }

        return encoded.data
    }
}
