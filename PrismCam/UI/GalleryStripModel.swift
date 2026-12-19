import Foundation
import UIKit

public struct CapturedPhotoRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let dngFileName: String?
    public let thumbnailFileName: String
    /// Full-resolution Prism-encoded photo (HEIC/JPEG with Gamma 2.2 ICC + optional RGB gain map),
    /// stored byte-for-byte as written to Photos so sharing never re-encodes.
    /// Optional for backward compatibility with `index.json` records written before it existed.
    public var exportedFileName: String?
    public var settings: PrismSettings
    public var peakStopsAboveSDR: Float
    public var percentPixelsInHDR: Float

    /// True when the saved rendition carries meaningful HDR headroom.
    public var hasHDR: Bool { peakStopsAboveSDR > 0.05 }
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

/// Persists recent captured DNGs, exported Prism photos, and thumbnails in Documents/PrismCaptures
/// for the grid gallery, sharing, and non-destructive re-developing in the RAW Lab.
public final class GalleryStore: @unchecked Sendable {
    public static let shared = GalleryStore()

    private let maxCachedCaptures = 25
    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.prismcam.gallerystore")
    /// In-memory, pre-decoded thumbnails so grid / filmstrip lookups never touch disk twice.
    private let thumbnailCache = ThumbnailCache()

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

    // MARK: - Index

    public func loadRecords() -> [CapturedPhotoRecord] {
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
        let dir = directoryURL
        var names = [record.thumbnailFileName]
        if let dng = record.dngFileName { names.append(dng) }
        if let exported = record.exportedFileName { names.append(exported) }
        for name in names {
            try? fileManager.removeItem(at: dir.appendingPathComponent(name))
        }
        thumbnailCache.invalidate(record.thumbnailFileName)
    }

    // MARK: - Save / Update / Delete

    public func saveCapture(
        rawDNGData: Data?,
        exportedData: Data,
        settings: PrismSettings,
        metrics: HDRFrameMetrics
    ) -> CapturedPhotoRecord? {
        queue.sync {
            let id = UUID()
            let dir = directoryURL
            var dngName: String? = nil
            if let dng = rawDNGData {
                let name = "\(id.uuidString).dng"
                if (try? dng.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil {
                    dngName = name
                }
            }

            let exportedName = writeExportedFile(id: id, data: exportedData, settings: settings)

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
    public func update(
        record: CapturedPhotoRecord,
        exportedData: Data,
        settings: PrismSettings,
        metrics: HDRFrameMetrics
    ) -> CapturedPhotoRecord? {
        queue.sync {
            var records = readIndex()
            guard let index = records.firstIndex(where: { $0.id == record.id }) else { return nil }
            var updated = records[index]
            let dir = directoryURL

            let previousExported = updated.exportedFileName
            if let newName = writeExportedFile(id: updated.id, data: exportedData, settings: settings) {
                if let previousExported, previousExported != newName {
                    try? fileManager.removeItem(at: dir.appendingPathComponent(previousExported))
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
    public func delete(ids: Set<UUID>) -> [CapturedPhotoRecord] {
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

    public func dngFileURL(for record: CapturedPhotoRecord) -> URL? {
        existingFileURL(named: record.dngFileName)
    }

    public func exportedFileURL(for record: CapturedPhotoRecord) -> URL? {
        existingFileURL(named: record.exportedFileName)
    }

    public func dngData(for record: CapturedPhotoRecord) -> Data? {
        guard let url = dngFileURL(for: record) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Memory-only thumbnail lookup (no disk I/O), safe to call from a SwiftUI `body`.
    public func cachedThumbnail(for record: CapturedPhotoRecord) -> UIImage? {
        thumbnailCache.image(for: record.thumbnailFileName)
    }

    /// Returns the cached thumbnail, or reads + fully decodes it from disk and caches it.
    /// Performs synchronous file I/O on a miss: call off the main thread (see `loadThumbnail(for:)`).
    public func thumbnailImage(for record: CapturedPhotoRecord) -> UIImage? {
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
    public func loadThumbnail(for record: CapturedPhotoRecord) async -> UIImage? {
        if let cached = cachedThumbnail(for: record) {
            return cached
        }
        return await Task.detached(priority: .utility) { [self] in
            thumbnailImage(for: record)
        }.value
    }

    private func existingFileURL(named name: String?) -> URL? {
        guard let name else { return nil }
        let url = directoryURL.appendingPathComponent(name)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Writing Helpers (call on `queue`)

    private func writeExportedFile(id: UUID, data: Data, settings: PrismSettings) -> String? {
        let ext = settings.exportFormat.isHEIC ? "heic" : "jpg"
        let name = "\(id.uuidString).\(ext)"
        do {
            try data.write(to: directoryURL.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    private func writeThumbnail(from exportedData: Data, named name: String) {
        let url = directoryURL.appendingPathComponent(name)
        if let img = UIImage(data: exportedData),
           let thumb = makeThumbnail(img, maxDimension: 360),
           let jpg = thumb.jpegData(compressionQuality: 0.85) {
            try? jpg.write(to: url, options: .atomic)
            // Drop any stale rendition, then seed the cache with the freshly rendered bitmap.
            thumbnailCache.invalidate(name)
            thumbnailCache.store(thumb, for: name, generation: thumbnailCache.generation(for: name))
        } else {
            try? exportedData.write(to: url, options: .atomic)
            thumbnailCache.invalidate(name)
        }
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
