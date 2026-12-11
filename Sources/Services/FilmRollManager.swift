import Foundation
import CoreLocation
import ImageIO
import UIKit

/// Single undeveloped film frame stored safely inside `Application Support/TriShotFilmRoll/`.
struct FilmRollExposure: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let frameIndex: Int
    let fileName: String
    let originalFileName: String?
    let capturedAt: Date
    let latitude: Double?
    let longitude: Double?
    let altitude: Double?
    let cityName: String?
    let syncDeltaMs: Double?
    let pixelWidth: Int
    let pixelHeight: Int
    let filmPresetRaw: String
    let customLUTName: String?
    let frameStyleRaw: String
    let layoutModeRaw: String

    var location: CLLocation? {
        guard let latitude, let longitude else { return nil }
        return CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude ?? 0,
            horizontalAccuracy: 10,
            verticalAccuracy: 10,
            timestamp: capturedAt
        )
    }

    var filmPreset: FilmPreset {
        FilmPreset(rawValue: filmPresetRaw) ?? .portra400
    }

    var filmDisplayLabel: String {
        if let customLUTName, !customLUTName.isEmpty {
            return customLUTName
        }
        return filmPreset.shortTitle
    }

    var filmStockBadge: String {
        if let customLUTName, !customLUTName.isEmpty {
            return CustomLUTSelection.makeBorderBadge(from: customLUTName)
        }
        return filmPreset.stockBadge
    }

    var frameStyle: FrameStyle {
        FrameStyle(rawValue: frameStyleRaw) ?? .classicFilm
    }

    var layoutMode: LayoutMode {
        LayoutMode(rawValue: layoutModeRaw) ?? .verticalTri
    }

    var frameCode: String {
        String(format: "%02dA", frameIndex)
    }
}

/// Active film canister state persisted across app launches.
struct FilmRollState: Codable, Equatable, Sendable {
    let id: UUID
    let capacity: Int // 12 or 24
    let createdAt: Date
    var exposures: [FilmRollExposure]
}

/// Persistent manager for TriShot's Blind Film Roll mode (`Application Support/TriShotFilmRoll/`).
/// Retains canister count and all undeveloped JPEGs (with embedded EXIF/GPS) safely across app kills.
@MainActor
final class FilmRollManager: ObservableObject {
    @Published private(set) var activeRoll: FilmRollState?

    private let rollDirectoryURL: URL
    private let stateFileURL: URL

    var isBlindModeActive: Bool {
        activeRoll != nil
    }

    var shotCount: Int {
        activeRoll?.exposures.count ?? 0
    }

    var capacity: Int {
        activeRoll?.capacity ?? 0
    }

    var isRollFull: Bool {
        guard let roll = activeRoll else { return false }
        return roll.exposures.count >= roll.capacity
    }

    var counterText: String {
        String(format: "%02d / %02d", shotCount, capacity)
    }

    var progressFraction: Double {
        guard capacity > 0 else { return 0 }
        return min(1.0, Double(shotCount) / Double(capacity))
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.rollDirectoryURL = appSupport.appendingPathComponent("TriShotFilmRoll", isDirectory: true)
        self.stateFileURL = rollDirectoryURL.appendingPathComponent("roll_state.json")
        ensureDirectoryExists()
        loadPersistedRoll()
    }

    /// Loads a fresh 12-exposure or 24-exposure film canister, clearing any stale files.
    func loadNewRoll(capacity: Int) {
        let safeCap = (capacity == 24) ? 24 : 12
        clearDiskStorage()
        ensureDirectoryExists()

        let fresh = FilmRollState(
            id: UUID(),
            capacity: safeCap,
            createdAt: Date(),
            exposures: []
        )
        activeRoll = fresh
        persistState(fresh)
    }

    /// Appends one shot into the dark canister on disk without writing to the system Photos library.
    func appendExposure(
        jpegData: Data,
        originalJPEGData: Data? = nil,
        width: Int,
        height: Int,
        capturedAt: Date,
        location: CLLocation?,
        cityName: String? = nil,
        syncDeltaMs: Double = 0,
        preset: FilmPreset,
        customLUTName: String? = nil,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode
    ) -> (count: Int, capacity: Int, isFull: Bool)? {
        guard var roll = activeRoll else { return nil }
        ensureDirectoryExists()

        let nextIndex = roll.exposures.count + 1
        let exposureID = UUID()
        let fileName = String(format: "frame_%02d_%@.jpg", nextIndex, exposureID.uuidString)
        let fileURL = rollDirectoryURL.appendingPathComponent(fileName)

        do {
            try jpegData.write(to: fileURL, options: .atomic)
        } catch {
            return nil
        }

        var origFileName: String? = nil
        if let originalJPEGData {
            let candidate = String(format: "orig_%02d_%@.jpg", nextIndex, exposureID.uuidString)
            let origURL = rollDirectoryURL.appendingPathComponent(candidate)
            if (try? originalJPEGData.write(to: origURL, options: .atomic)) != nil {
                origFileName = candidate
            }
        }

        let exposure = FilmRollExposure(
            id: exposureID,
            frameIndex: nextIndex,
            fileName: fileName,
            originalFileName: origFileName,
            capturedAt: capturedAt,
            latitude: location?.coordinate.latitude,
            longitude: location?.coordinate.longitude,
            altitude: location?.altitude,
            cityName: cityName,
            syncDeltaMs: syncDeltaMs,
            pixelWidth: width,
            pixelHeight: height,
            filmPresetRaw: preset.rawValue,
            customLUTName: customLUTName,
            frameStyleRaw: frameStyle.rawValue,
            layoutModeRaw: layoutMode.rawValue
        )

        roll.exposures.append(exposure)
        activeRoll = roll
        persistState(roll)

        let count = roll.exposures.count
        return (count, roll.capacity, count >= roll.capacity)
    }

    /// Ejects and empties the canister, removing all stored darkroom files and exiting blind mode.
    func ejectAndClearRoll() {
        activeRoll = nil
        clearDiskStorage()
    }

    func fileURL(for exposure: FilmRollExposure) -> URL {
        rollDirectoryURL.appendingPathComponent(exposure.fileName)
    }

    func loadJPEGData(for exposure: FilmRollExposure) -> Data? {
        try? Data(contentsOf: fileURL(for: exposure))
    }

    func loadOriginalJPEGData(for exposure: FilmRollExposure) -> Data? {
        guard let origName = exposure.originalFileName else { return nil }
        return try? Data(contentsOf: rollDirectoryURL.appendingPathComponent(origName))
    }

    func loadFullImage(for exposure: FilmRollExposure) -> UIImage? {
        guard let data = loadJPEGData(for: exposure) else { return nil }
        return UIImage(data: data)
    }

    func loadThumbnail(for exposure: FilmRollExposure, maxDimension: CGFloat = 340) -> UIImage? {
        let url = fileURL(for: exposure)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension)
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Disk Persistence Helpers

    private func ensureDirectoryExists() {
        try? FileManager.default.createDirectory(at: rollDirectoryURL, withIntermediateDirectories: true)
    }

    private func loadPersistedRoll() {
        guard let data = try? Data(contentsOf: stateFileURL),
              var decoded = try? JSONDecoder().decode(FilmRollState.self, from: data) else {
            activeRoll = nil
            return
        }
        // Keep only exposures whose JPEG file still exists on disk
        let fm = FileManager.default
        decoded.exposures = decoded.exposures.filter { exp in
            fm.fileExists(atPath: rollDirectoryURL.appendingPathComponent(exp.fileName).path)
        }
        activeRoll = decoded
    }

    private func persistState(_ state: FilmRollState) {
        ensureDirectoryExists()
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
    }

    private func clearDiskStorage() {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(at: rollDirectoryURL, includingPropertiesForKeys: nil) {
            for item in items {
                try? fm.removeItem(at: item)
            }
        }
    }
}
