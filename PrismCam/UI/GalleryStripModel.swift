import Foundation
import UIKit

public struct CapturedPhotoRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let dngFileName: String?
    public let thumbnailFileName: String
    public var settings: PrismSettings
    public var peakStopsAboveSDR: Float
    public var percentPixelsInHDR: Float
}

/// Persists recent captured DNGs and thumbnails in Documents/PrismCaptures
/// for instant non-destructive re-developing in the RAW Lab.
public final class GalleryStore: @unchecked Sendable {
    public static let shared = GalleryStore()

    private let maxCachedCaptures = 25
    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.prismcam.gallerystore")

    private var directoryURL: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("PrismCaptures", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var indexURL: URL {
        directoryURL.appendingPathComponent("index.json")
    }

    public func loadRecords() -> [CapturedPhotoRecord] {
        queue.sync {
            guard let data = try? Data(contentsOf: indexURL),
                  let records = try? JSONDecoder().decode([CapturedPhotoRecord].self, from: data) else {
                return []
            }
            return records
        }
    }

    public func saveCapture(
        rawDNGData: Data?,
        exportedData: Data,
        settings: PrismSettings,
        metrics: HDRFrameMetrics
    ) -> CapturedPhotoRecord? {
        queue.sync {
            let id = UUID()
            var dngName: String? = nil
            if let dng = rawDNGData {
                let name = "\(id.uuidString).dng"
                let url = directoryURL.appendingPathComponent(name)
                try? dng.write(to: url, options: .atomic)
                dngName = name
            }

            let thumbName = "\(id.uuidString)_thumb.jpg"
            let thumbURL = directoryURL.appendingPathComponent(thumbName)
            if let img = UIImage(data: exportedData),
               let thumb = makeThumbnail(img, maxDimension: 360),
               let jpg = thumb.jpegData(compressionQuality: 0.85) {
                try? jpg.write(to: thumbURL, options: .atomic)
            } else {
                try? exportedData.write(to: thumbURL, options: .atomic)
            }

            let record = CapturedPhotoRecord(
                id: id,
                date: Date(),
                dngFileName: dngName,
                thumbnailFileName: thumbName,
                settings: settings,
                peakStopsAboveSDR: metrics.peakStopsAboveSDR,
                percentPixelsInHDR: metrics.percentPixelsInHDR
            )

            var records = (try? Data(contentsOf: indexURL))
                .flatMap { try? JSONDecoder().decode([CapturedPhotoRecord].self, from: $0) } ?? []
            records.insert(record, at: 0)

            // Prune oldest cached captures beyond limit
            if records.count > maxCachedCaptures {
                let removed = records.suffix(from: maxCachedCaptures)
                for old in removed {
                    if let oldDNG = old.dngFileName {
                        try? fileManager.removeItem(at: directoryURL.appendingPathComponent(oldDNG))
                    }
                    try? fileManager.removeItem(at: directoryURL.appendingPathComponent(old.thumbnailFileName))
                }
                records = Array(records.prefix(maxCachedCaptures))
            }

            if let encoded = try? JSONEncoder().encode(records) {
                try? encoded.write(to: indexURL, options: .atomic)
            }
            return record
        }
    }

    public func dngData(for record: CapturedPhotoRecord) -> Data? {
        guard let name = record.dngFileName else { return nil }
        return try? Data(contentsOf: directoryURL.appendingPathComponent(name))
    }

    public func thumbnailImage(for record: CapturedPhotoRecord) -> UIImage? {
        let url = directoryURL.appendingPathComponent(record.thumbnailFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    private func makeThumbnail(_ image: UIImage, maxDimension: CGFloat) -> UIImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let ratio = min(maxDimension / size.width, maxDimension / size.height, 1.0)
        let target = CGSize(width: floor(size.width * ratio), height: floor(size.height * ratio))
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
