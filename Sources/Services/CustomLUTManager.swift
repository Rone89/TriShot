import Foundation
import SwiftUI

/// Lightweight immutable reference passed into render settings & Metal uniform selection.
struct CustomLUTSelection: Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let name: String
    let fileName: String

    /// Uppercase safe badge text printed onto film borders (e.g., `MYFILM`).
    var borderBadgeName: String {
        Self.makeBorderBadge(from: name)
    }

    static func makeBorderBadge(from rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let upper = collapsed.uppercased()
        if upper.isEmpty {
            return "CUSTOM LUT"
        }
        return String(upper.prefix(14))
    }
}

/// Persisted metadata entry for one imported external `.cube` 3D LUT.
struct CustomLUTItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    let size: Int
    let fileName: String
    let createdAt: Date

    var selection: CustomLUTSelection {
        CustomLUTSelection(id: id, name: name, fileName: fileName)
    }

    var shortTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 9 {
            return trimmed
        }
        return String(trimmed.prefix(8)) + "…"
    }

    var sizeBadge: String {
        "\(size)³"
    }
}

/// Persists imported `.cube` 3D LUT files inside `Application Support/TriShotCustomLUTs/`
/// and maintains their metadata list (`luts.json`) across app launches.
@MainActor
final class CustomLUTManager: ObservableObject {
    @Published private(set) var items: [CustomLUTItem] = []

    private let directoryURL: URL
    private let metadataURL: URL

    nonisolated static var sharedDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("TriShotCustomLUTs", isDirectory: true)
    }

    nonisolated static func fileURL(forFileName fileName: String) -> URL {
        sharedDirectoryURL.appendingPathComponent(fileName)
    }

    init() {
        self.directoryURL = Self.sharedDirectoryURL
        self.metadataURL = directoryURL.appendingPathComponent("luts.json")
        ensureDirectoryExists()
        loadItems()
    }

    func item(for id: UUID) -> CustomLUTItem? {
        items.first(where: { $0.id == id })
    }

    func selection(for id: UUID?) -> CustomLUTSelection? {
        guard let id, let found = item(for: id) else { return nil }
        return found.selection
    }

    /// Validates, parses, copies, and registers an external `.cube` file selected from iOS Files.
    func importCubeFile(from sourceURL: URL) throws -> CustomLUTItem {
        let didStartScope = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartScope {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: sourceURL)
        } catch {
            throw CubeLUTError.unreadableFile
        }

        let fallbackName = sourceURL.deletingPathExtension().lastPathComponent
        let parsed = try CubeLUTParser.parse(data: rawData, fallbackName: fallbackName)

        ensureDirectoryExists()
        let newID = UUID()
        let fileName = "\(newID.uuidString).cube"
        let destURL = directoryURL.appendingPathComponent(fileName)

        do {
            try rawData.write(to: destURL, options: .atomic)
        } catch {
            throw CubeLUTError.unreadableFile
        }

        let uniqueName = deduplicatedName(base: parsed.title)
        let item = CustomLUTItem(
            id: newID,
            name: uniqueName,
            size: parsed.size,
            fileName: fileName,
            createdAt: Date()
        )
        items.append(item)
        persistItems()
        return item
    }

    func delete(_ item: CustomLUTItem) {
        items.removeAll { $0.id == item.id }
        let fileURL = directoryURL.appendingPathComponent(item.fileName)
        try? FileManager.default.removeItem(at: fileURL)
        persistItems()
    }

    private func deduplicatedName(base: String) -> String {
        let existingNames = Set(items.map(\.name))
        if !existingNames.contains(base) {
            return base
        }
        var suffix = 2
        while existingNames.contains("\(base) \(suffix)") {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }

    private func ensureDirectoryExists() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    private func loadItems() {
        guard let data = try? Data(contentsOf: metadataURL),
              let decoded = try? JSONDecoder().decode([CustomLUTItem].self, from: data) else {
            items = []
            return
        }
        let fm = FileManager.default
        items = decoded.filter { item in
            fm.fileExists(atPath: directoryURL.appendingPathComponent(item.fileName).path)
        }
    }

    private func persistItems() {
        ensureDirectoryExists()
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: metadataURL, options: .atomic)
        }
    }
}
