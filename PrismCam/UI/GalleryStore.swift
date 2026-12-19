import Foundation
import ImageIO
import UIKit

// MARK: - Records

struct CapturedPhotoRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let dngFileName: String?
    let thumbnailFileName: String
    /// Full-resolution Prism-encoded photo (HEIC/JPEG with Gamma 2.2 ICC + optional RGB gain map),
    /// stored byte-for-byte as written to Photos so sharing never re-encodes.
    /// Optional for backward compatibility with `index.json` records written before it existed.
    var exportedFileName: String?
    var settings: PrismSettings
    var peakStopsAboveSDR: Float
    var percentPixelsInHDR: Float

    /// True when the saved rendition carries meaningful HDR headroom.
    var hasHDR: Bool { peakStopsAboveSDR > 0.05 }
}

extension Array where Element == CapturedPhotoRecord {
    /// The most recent capture by date, independent of array order.
    var newest: CapturedPhotoRecord? {
        self.max { $0.date < $1.date }
    }

    /// Inserts (or replaces, by `id`) a record, keeping the list newest first.
    mutating func insertNewestFirst(_ record: CapturedPhotoRecord) {
        removeAll { $0.id == record.id }
        append(record)
        sort { $0.date > $1.date }
    }
}

// MARK: - Store

/// Persists recent captured DNGs, exported Prism photos, and thumbnails in Documents/PrismCaptures
/// for the grid gallery, sharing, and non-destructive re-developing in the RAW Lab.
final class GalleryStore: @unchecked Sendable {
    static let shared = GalleryStore()

    private let maxCachedCaptures = 25
    /// Longest thumbnail side in pixels (405×540 for 3:4 captures, sharp on 3× gallery tiles).
    private static let thumbnailMaxPixelSize = 540
    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.prismcam.gallerystore")
    /// In-memory, pre-decoded thumbnails so grid / filmstrip lookups never touch disk twice.
    private let thumbnailCache = ThumbnailCache()

    private let directoryURL: URL
    private let indexURL: URL

    init(directoryURL: URL = URL.documentsDirectory.appending(path: "PrismCaptures", directoryHint: .isDirectory)) {
        self.directoryURL = directoryURL
        self.indexURL = directoryURL.appending(path: "index.json", directoryHint: .notDirectory)
        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    // MARK: - Index

    func loadRecords() -> [CapturedPhotoRecord] {
        queue.sync { readIndex() }
    }

    /// Must be called on `queue`.
    private func readIndex() -> [CapturedPhotoRecord] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return Self.decodeIndex(data)
    }

    /// Decodes `index.json`, always newest first regardless of the order it was written in.
    static func decodeIndex(_ data: Data) -> [CapturedPhotoRecord] {
        guard var records = try? JSONDecoder().decode([CapturedPhotoRecord].self, from: data) else {
            return []
        }
        for index in records.indices {
            records[index].settings = records[index].settings.withStandardInputConditioning()
        }
        records.sort { $0.date > $1.date }
        return records
    }

    /// Must be called on `queue`.
    private func writeIndex(_ records: [CapturedPhotoRecord]) {
        if let encoded = try? JSONEncoder().encode(records) {
            try? encoded.write(to: indexURL, options: .atomic)
        }
    }

    /// Must be called on `queue`.
    private func removeFiles(of record: CapturedPhotoRecord) {
        var names = [record.thumbnailFileName]
        if let dng = record.dngFileName { names.append(dng) }
        if let exported = record.exportedFileName { names.append(exported) }
        for name in names {
            try? fileManager.removeItem(at: directoryURL.appendingPathComponent(name))
        }
        thumbnailCache.invalidate(record.thumbnailFileName)
    }

    // MARK: - Save / Update / Delete

    func saveCapture(
        rawDNGData: Data?,
        exportedData: Data,
        fileFormat: ExportFileFormat,
        settings: PrismSettings,
        metrics: HDRFrameMetrics
    ) -> CapturedPhotoRecord? {
        queue.sync {
            let id = UUID()
            var dngName: String?
            if let dng = rawDNGData {
                let name = "\(id.uuidString).dng"
                if (try? dng.write(to: directoryURL.appendingPathComponent(name), options: .atomic)) != nil {
                    dngName = name
                }
            }

            let exportedName = writeExportedFile(id: id, data: exportedData, fileFormat: fileFormat)

            let thumbName = "\(id.uuidString)_thumb.jpg"
            writeThumbnail(from: exportedData, named: thumbName)

            let record = CapturedPhotoRecord(
                id: id,
                date: Date(),
                dngFileName: dngName,
                thumbnailFileName: thumbName,
                exportedFileName: exportedName,
                settings: settings,
                peakStopsAboveSDR: metrics.peakStopsAboveSDR,
                percentPixelsInHDR: metrics.percentPixelsInHDR
            )

            var records = readIndex()
            records.insert(record, at: 0)

            // Prune oldest cached captures beyond limit
            if records.count > maxCachedCaptures {
                for old in records.suffix(from: maxCachedCaptures) {
                    removeFiles(of: old)
                }
                records = Array(records.prefix(maxCachedCaptures))
            }

            writeIndex(records)
            return record
        }
    }

    /// Replaces the saved exported photo, thumbnail, settings, and metrics of an existing record
    /// (e.g. after re-exporting from the RAW Lab). Returns nil if the record no longer exists.
    func update(
        record: CapturedPhotoRecord,
        exportedData: Data,
        fileFormat: ExportFileFormat,
        settings: PrismSettings,
        metrics: HDRFrameMetrics
    ) -> CapturedPhotoRecord? {
        queue.sync {
            var records = readIndex()
            guard let index = records.firstIndex(where: { $0.id == record.id }) else { return nil }
            var updated = records[index]

            let previousExported = updated.exportedFileName
            if let newName = writeExportedFile(id: updated.id, data: exportedData, fileFormat: fileFormat) {
                if let previousExported, previousExported != newName {
                    try? fileManager.removeItem(at: directoryURL.appendingPathComponent(previousExported))
                }
                updated.exportedFileName = newName
            }

            writeThumbnail(from: exportedData, named: updated.thumbnailFileName)

            updated.settings = settings
            updated.peakStopsAboveSDR = metrics.peakStopsAboveSDR
            updated.percentPixelsInHDR = metrics.percentPixelsInHDR
            records[index] = updated
            writeIndex(records)
            return updated
        }
    }

    /// Deletes the DNG, exported photo, and thumbnail of each record from disk and updates the index.
    /// Returns the remaining records (newest first).
    @discardableResult
    func delete(ids: Set<UUID>) -> [CapturedPhotoRecord] {
        queue.sync {
            var records = readIndex()
            for record in records where ids.contains(record.id) {
                removeFiles(of: record)
            }
            records.removeAll { ids.contains($0.id) }
            writeIndex(records)
            return records
        }
    }

    // MARK: - File Access

    func dngFileURL(for record: CapturedPhotoRecord) -> URL? {
        existingFileURL(named: record.dngFileName)
    }

    func exportedFileURL(for record: CapturedPhotoRecord) -> URL? {
        existingFileURL(named: record.exportedFileName)
    }

    func dngData(for record: CapturedPhotoRecord) -> Data? {
        guard let url = dngFileURL(for: record) else { return nil }
        return try? Data(contentsOf: url)
    }

    private func existingFileURL(named name: String?) -> URL? {
        guard let name else { return nil }
        let url = directoryURL.appendingPathComponent(name)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Thumbnails

    /// Memory-only thumbnail lookup (no disk I/O), safe to call from a SwiftUI `body`.
    func cachedThumbnail(for record: CapturedPhotoRecord) -> UIImage? {
        thumbnailCache.image(for: record.thumbnailFileName)
    }

    /// Returns the cached thumbnail, or reads + fully decodes it from disk and caches it.
    /// Performs synchronous file I/O on a miss: call off the main thread (see `loadThumbnail(for:)`).
    private func thumbnailImage(for record: CapturedPhotoRecord) -> UIImage? {
        let name = record.thumbnailFileName
        if let cached = thumbnailCache.image(for: name) {
            return cached
        }
        let generation = thumbnailCache.generation(for: name)
        let url = directoryURL.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
        // Decode the JPEG now (off-main) instead of lazily during the first on-screen render.
        let decoded = image.preparingForDisplay() ?? image
        thumbnailCache.store(decoded, for: name, generation: generation)
        return decoded
    }

    /// Async thumbnail load: instant on a cache hit, otherwise reads + decodes on a background task.
    func loadThumbnail(for record: CapturedPhotoRecord) async -> UIImage? {
        if let cached = cachedThumbnail(for: record) {
            return cached
        }
        return await Task.detached(priority: .utility) { [self] in
            thumbnailImage(for: record)
        }.value
    }

    // MARK: - Writing Helpers (call on `queue`)

    private func writeExportedFile(id: UUID, data: Data, fileFormat: ExportFileFormat) -> String? {
        let name = "\(id.uuidString).\(fileFormat.fileExtension)"
        do {
            try data.write(to: directoryURL.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    private func writeThumbnail(from exportedData: Data, named name: String) {
        let url = directoryURL.appendingPathComponent(name)
        if let thumb = Self.makeThumbnail(from: exportedData),
            let jpg = thumb.jpegData(compressionQuality: 0.85)
        {
            try? jpg.write(to: url, options: .atomic)
            // Drop any stale rendition, then seed the cache with the freshly decoded bitmap.
            thumbnailCache.invalidate(name)
            thumbnailCache.store(thumb, for: name, generation: thumbnailCache.generation(for: name))
        } else {
            try? exportedData.write(to: url, options: .atomic)
            thumbnailCache.invalidate(name)
        }
    }

    /// Decodes straight to thumbnail size, never holding the full-resolution bitmap in memory.
    private static func makeThumbnail(from imageData: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            return nil
        }
        return eightBitCopy(of: thumbnail).map { UIImage(cgImage: $0) }
    }

    /// 10-bit HEIC photos decode to 10-bit thumbnails, which the JPEG encoder rejects. Keeps the color space.
    private static func eightBitCopy(of image: CGImage) -> CGImage? {
        guard image.bitsPerComponent > 8 else { return image }
        guard let colorSpace = image.colorSpace,
            let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}

// MARK: - Thumbnail Cache

/// Thread-safe in-memory thumbnail cache. A per-file generation counter prevents a background load
/// that read the old file from re-caching a stale image after an update / delete invalidated it.
private final class ThumbnailCache: @unchecked Sendable {
    private let cache = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var generations: [String: Int] = [:]

    init() {
        cache.countLimit = 64
        // ~360 px thumbnails are ~0.5 MB decoded; cap well under the 6 GB device's Jetsam budget.
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func image(for name: String) -> UIImage? {
        cache.object(forKey: name as NSString)
    }

    func generation(for name: String) -> Int {
        lock.withLock { generations[name, default: 0] }
    }

    func store(_ image: UIImage, for name: String, generation: Int) {
        lock.withLock {
            guard generations[name, default: 0] == generation else { return }
            let pixels = image.size.width * image.size.height * image.scale * image.scale
            cache.setObject(image, forKey: name as NSString, cost: Int(pixels) * 4)
        }
    }

    func invalidate(_ name: String) {
        lock.withLock {
            generations[name, default: 0] += 1
            cache.removeObject(forKey: name as NSString)
        }
    }
}
