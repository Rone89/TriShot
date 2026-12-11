import Foundation
import CoreLocation
import ImageIO
import UIKit

/// Media category stored inside TriShot's local Darkroom archive.
enum DarkroomMediaType: String, Codable, Equatable, Hashable, Sendable {
    case photo
    case livePhoto
    case video

    var badgeText: String? {
        switch self {
        case .photo: return nil
        case .livePhoto: return "LIVE"
        case .video: return "视频"
        }
    }
}

/// Single archived work entry persisted inside `Application Support/TriShotDarkroom/records.json`.
struct DarkroomRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let createdAt: Date
    let mediaType: DarkroomMediaType
    let filmLabel: String
    let filmStockBadge: String
    let frameStyle: FrameStyle
    let layoutMode: LayoutMode
    let resolutionText: String
    let cityName: String?
    let syncDeltaMs: Double
    let mediaRelativePath: String
    let thumbnailRelativePath: String
    let originalRelativePath: String?
    let liveVideoRelativePath: String?
    let videoDuration: TimeInterval?
    let latitude: Double?
    let longitude: Double?
    let altitude: Double?

    var location: CLLocation? {
        guard let latitude, let longitude else { return nil }
        return CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude ?? 0,
            horizontalAccuracy: 10,
            verticalAccuracy: 10,
            timestamp: createdAt
        )
    }

    var hasOriginalComparison: Bool {
        originalRelativePath != nil
    }

    var formattedDuration: String? {
        guard let videoDuration, videoDuration > 0 else { return nil }
        let total = max(1, Int(videoDuration.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        }
        return String(format: "0:%02d", secs)
    }
}

/// Asynchronous, capacity-bounded local portfolio store persisted in `Application Support/TriShotDarkroom/`.
/// Writes media files, lightweight thumbnails, and ungraded original comparison JPEGs off the main thread
/// so shutter latency is never impacted.
@MainActor
final class DarkroomArchiveStore: ObservableObject {
    @Published private(set) var records: [DarkroomRecord] = []

    private let rootDirectoryURL: URL
    private let indexFileURL: URL
    private let ioQueue = DispatchQueue(label: "com.trishot.darkroom.io", qos: .utility)
    private let thumbCache = NSCache<NSUUID, UIImage>()

    nonisolated private static let maxRecordCount = 240
    nonisolated private static let maxTotalBytes: Int64 = 480 * 1024 * 1024 // 480 MB cap

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.rootDirectoryURL = appSupport.appendingPathComponent("TriShotDarkroom", isDirectory: true)
        self.indexFileURL = rootDirectoryURL.appendingPathComponent("records.json")
        self.thumbCache.countLimit = 140
        loadPersistedRecordsAsync()
    }

    // MARK: - URL & Image Helpers

    func mediaURL(for record: DarkroomRecord) -> URL {
        rootDirectoryURL.appendingPathComponent(record.mediaRelativePath)
    }

    func thumbnailURL(for record: DarkroomRecord) -> URL {
        rootDirectoryURL.appendingPathComponent(record.thumbnailRelativePath)
    }

    func originalURL(for record: DarkroomRecord) -> URL? {
        guard let rel = record.originalRelativePath else { return nil }
        let url = rootDirectoryURL.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func liveVideoURL(for record: DarkroomRecord) -> URL? {
        guard let rel = record.liveVideoRelativePath else { return nil }
        let url = rootDirectoryURL.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func cachedThumbnail(for record: DarkroomRecord) -> UIImage? {
        if let hit = thumbCache.object(forKey: record.id as NSUUID) {
            return hit
        }
        let url = thumbnailURL(for: record)
        if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            thumbCache.setObject(img, forKey: record.id as NSUUID)
            return img
        }
        // Fallback: generate from media file if thumbnail is missing
        if record.mediaType != .video {
            let mURL = mediaURL(for: record)
            if let src = CGImageSourceCreateWithURL(mURL as CFURL, nil) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 360
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                    let img = UIImage(cgImage: cg)
                    thumbCache.setObject(img, forKey: record.id as NSUUID)
                    return img
                }
            }
        }
        return nil
    }

    func loadFullImage(for record: DarkroomRecord) -> UIImage? {
        guard record.mediaType != .video else {
            return cachedThumbnail(for: record)
        }
        let url = mediaURL(for: record)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    func loadOriginalImage(for record: DarkroomRecord) -> UIImage? {
        guard let url = originalURL(for: record),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return UIImage(data: data)
    }

    // MARK: - Asynchronous Archiving Entry Points

    /// Archives a still photo or Live Photo (including paired `.mov` and optional ungraded comparison JPEG).
    func archivePhotoAsync(
        id: UUID = UUID(),
        createdAt: Date,
        isLivePhoto: Bool,
        jpegData: Data,
        originalJPEGData: Data?,
        liveVideoSourceURL: URL?,
        filmLabel: String,
        filmStockBadge: String,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        pixelWidth: Int,
        pixelHeight: Int,
        cityName: String?,
        syncDeltaMs: Double,
        location: CLLocation?
    ) {
        let root = rootDirectoryURL
        let indexURL = indexFileURL
        let lat = location?.coordinate.latitude
        let lon = location?.coordinate.longitude
        let alt = location?.altitude

        ioQueue.async { [weak self] in
            guard let self else { return }
            Self.ensureSubdirectories(at: root)

            let mediaRel = "media/\(id.uuidString).jpg"
            let thumbRel = "thumbs/\(id.uuidString)_thumb.jpg"
            let mediaDest = root.appendingPathComponent(mediaRel)
            let thumbDest = root.appendingPathComponent(thumbRel)

            do {
                try jpegData.write(to: mediaDest, options: .atomic)
            } catch {
                return
            }

            if let thumbData = Self.makeThumbnailJPEG(fromJPEGData: jpegData, maxDimension: 360) {
                try? thumbData.write(to: thumbDest, options: .atomic)
            }

            var origRel: String? = nil
            if let originalJPEGData {
                let candidateRel = "originals/\(id.uuidString)_orig.jpg"
                let origDest = root.appendingPathComponent(candidateRel)
                if (try? originalJPEGData.write(to: origDest, options: .atomic)) != nil {
                    origRel = candidateRel
                }
            }

            var liveRel: String? = nil
            if isLivePhoto, let liveVideoSourceURL, FileManager.default.fileExists(atPath: liveVideoSourceURL.path) {
                let candidateRel = "live/\(id.uuidString)_live.mov"
                let liveDest = root.appendingPathComponent(candidateRel)
                try? FileManager.default.removeItem(at: liveDest)
                if (try? FileManager.default.copyItem(at: liveVideoSourceURL, to: liveDest)) != nil {
                    liveRel = candidateRel
                }
            }

            let record = DarkroomRecord(
                id: id,
                createdAt: createdAt,
                mediaType: (isLivePhoto && liveRel != nil) ? .livePhoto : .photo,
                filmLabel: filmLabel,
                filmStockBadge: filmStockBadge,
                frameStyle: frameStyle,
                layoutMode: layoutMode,
                resolutionText: "\(pixelWidth) × \(pixelHeight)",
                cityName: cityName,
                syncDeltaMs: syncDeltaMs,
                mediaRelativePath: mediaRel,
                thumbnailRelativePath: thumbRel,
                originalRelativePath: origRel,
                liveVideoRelativePath: liveRel,
                videoDuration: nil,
                latitude: lat,
                longitude: lon,
                altitude: alt
            )

            self.commitNewRecordOnIOQueue(record, root: root, indexURL: indexURL)
        }
    }

    /// Archives a recorded 3-frame `.mov` video along with its cover thumbnail.
    func archiveVideoAsync(
        id: UUID = UUID(),
        createdAt: Date,
        videoSourceURL: URL,
        coverImage: UIImage,
        duration: TimeInterval,
        filmLabel: String,
        filmStockBadge: String,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        pixelWidth: Int,
        pixelHeight: Int,
        cityName: String?,
        location: CLLocation?
    ) {
        let root = rootDirectoryURL
        let indexURL = indexFileURL
        let lat = location?.coordinate.latitude
        let lon = location?.coordinate.longitude
        let alt = location?.altitude
        let thumbData = Self.makeThumbnailJPEG(fromImage: coverImage, maxDimension: 360)

        ioQueue.async { [weak self] in
            guard let self else { return }
            guard FileManager.default.fileExists(atPath: videoSourceURL.path) else { return }
            Self.ensureSubdirectories(at: root)

            let mediaRel = "media/\(id.uuidString).mov"
            let thumbRel = "thumbs/\(id.uuidString)_thumb.jpg"
            let mediaDest = root.appendingPathComponent(mediaRel)
            let thumbDest = root.appendingPathComponent(thumbRel)

            try? FileManager.default.removeItem(at: mediaDest)
            do {
                try FileManager.default.copyItem(at: videoSourceURL, to: mediaDest)
            } catch {
                return
            }

            if let thumbData {
                try? thumbData.write(to: thumbDest, options: .atomic)
            }

            let record = DarkroomRecord(
                id: id,
                createdAt: createdAt,
                mediaType: .video,
                filmLabel: filmLabel,
                filmStockBadge: filmStockBadge,
                frameStyle: frameStyle,
                layoutMode: layoutMode,
                resolutionText: "\(pixelWidth) × \(pixelHeight)",
                cityName: cityName,
                syncDeltaMs: 0,
                mediaRelativePath: mediaRel,
                thumbnailRelativePath: thumbRel,
                originalRelativePath: nil,
                liveVideoRelativePath: nil,
                videoDuration: duration,
                latitude: lat,
                longitude: lon,
                altitude: alt
            )

            self.commitNewRecordOnIOQueue(record, root: root, indexURL: indexURL)
        }
    }

    /// Deletes one or multiple archived works and cleans up their on-disk files.
    func deleteRecords(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removed = records.filter { ids.contains($0.id) }
        records.removeAll { ids.contains($0.id) }
        for id in ids {
            thumbCache.removeObject(forKey: id as NSUUID)
        }

        let remainingSnapshot = records
        let root = rootDirectoryURL
        let indexURL = indexFileURL
        ioQueue.async {
            for rec in removed {
                Self.removeFiles(for: rec, at: root)
            }
            Self.writeIndex(remainingSnapshot, to: indexURL)
        }
    }

    // MARK: - Internal Disk IO & Capacity Protection

    private func loadPersistedRecordsAsync() {
        let root = rootDirectoryURL
        let indexURL = indexFileURL
        ioQueue.async { [weak self] in
            Self.ensureSubdirectories(at: root)
            let loaded = Self.readIndex(from: indexURL, root: root)
            Task { @MainActor [weak self] in
                self?.records = loaded
            }
        }
    }

    private nonisolated func commitNewRecordOnIOQueue(
        _ newRecord: DarkroomRecord,
        root: URL,
        indexURL: URL
    ) {
        var list = Self.readIndex(from: indexURL, root: root)
        if !list.contains(where: { $0.id == newRecord.id }) {
            list.insert(newRecord, at: 0)
            list.sort { $0.createdAt > $1.createdAt }
        }
        list = Self.enforceCapacityLimits(on: list, root: root)
        Self.writeIndex(list, to: indexURL)

        let updatedList = list
        Task { @MainActor [weak self] in
            self?.records = updatedList
        }
    }

    private nonisolated static func ensureSubdirectories(at root: URL) {
        let fm = FileManager.default
        for sub in ["media", "thumbs", "originals", "live"] {
            try? fm.createDirectory(at: root.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    private nonisolated static func readIndex(from indexURL: URL, root: URL) -> [DarkroomRecord] {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([DarkroomRecord].self, from: data) else {
            return []
        }
        let fm = FileManager.default
        return decoded
            .filter { fm.fileExists(atPath: root.appendingPathComponent($0.mediaRelativePath).path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private nonisolated static func writeIndex(_ records: [DarkroomRecord], to indexURL: URL) {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private nonisolated static func enforceCapacityLimits(on records: [DarkroomRecord], root: URL) -> [DarkroomRecord] {
        var kept = records

        // 1. Prune by maximum record count
        while kept.count > maxRecordCount {
            let oldest = kept.removeLast()
            removeFiles(for: oldest, at: root)
        }

        // 2. Prune oldest records if total storage exceeds budget
        var totalBytes = kept.reduce(Int64(0)) { $0 + fileSizeBytes(for: $1, at: root) }
        while totalBytes > maxTotalBytes && kept.count > 12 {
            let oldest = kept.removeLast()
            totalBytes -= fileSizeBytes(for: oldest, at: root)
            removeFiles(for: oldest, at: root)
        }

        return kept
    }

    private nonisolated static func fileSizeBytes(for record: DarkroomRecord, at root: URL) -> Int64 {
        let fm = FileManager.default
        var paths = [record.mediaRelativePath, record.thumbnailRelativePath]
        if let orig = record.originalRelativePath { paths.append(orig) }
        if let live = record.liveVideoRelativePath { paths.append(live) }
        return paths.reduce(Int64(0)) { sum, rel in
            let url = root.appendingPathComponent(rel)
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return sum + size
        }
    }

    private nonisolated static func removeFiles(for record: DarkroomRecord, at root: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: root.appendingPathComponent(record.mediaRelativePath))
        try? fm.removeItem(at: root.appendingPathComponent(record.thumbnailRelativePath))
        if let orig = record.originalRelativePath {
            try? fm.removeItem(at: root.appendingPathComponent(orig))
        }
        if let live = record.liveVideoRelativePath {
            try? fm.removeItem(at: root.appendingPathComponent(live))
        }
    }

    private nonisolated static func makeThumbnailJPEG(fromJPEGData data: Data, maxDimension: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: 0.78)
    }

    private nonisolated static func makeThumbnailJPEG(fromImage image: UIImage, maxDimension: CGFloat) -> Data? {
        let size = image.size
        let scale = min(maxDimension / max(1, size.width), maxDimension / max(1, size.height))
        let target = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        let thumb = UIGraphicsImageRenderer(size: target).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return thumb.jpegData(compressionQuality: 0.78)
    }
}
