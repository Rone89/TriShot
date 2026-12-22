import Foundation
import CoreVideo
import CoreMedia
import CoreLocation
import UIKit
import SwiftUI
import simd

/// Hardware capture tier automatically negotiated at session startup or layout switch.
enum CaptureTier: Equatable, Sendable {
    /// iPhone Pro: simultaneous UltraWide + Wide + Telephoto via AVCaptureMultiCamSession.
    case tripleCam
    /// Dual-camera iPhone: 2 simultaneous back lenses.
    case dualCam
    /// Simultaneous Rear Wide + Front Selfie MultiCam session for `dualFrontBack` layout.
    case dualFrontBack
    /// Single-lens capture session (either user-selected single mode or hardware fallback).
    case singleCam

    var displayBadge: String {
        switch self {
        case .tripleCam: return "三摄同步"
        case .dualCam: return "双摄同步"
        case .dualFrontBack: return "前后同框"
        case .singleCam: return "单摄兜底"
        }
    }

    func displayBadge(for shootingMode: CameraShootingMode) -> String {
        switch (shootingMode, self) {
        case (.single, .singleCam):
            return "单摄模式"
        case (.dual, .dualCam):
            return "双摄同步"
        case (.dual, .dualFrontBack):
            return "前后双摄"
        case (.dual, .singleCam):
            return "单摄裁切"
        case (.triple, .tripleCam):
            return "三摄同步"
        case (.triple, .dualCam):
            return "双摄补位"
        default:
            return displayBadge
        }
    }
}

/// User-selected camera shooting mode (configured inside Settings, never on the main viewfinder).
enum CameraShootingMode: String, CaseIterable, Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Single rear camera shooting (1 lens, 1 full frame).
    case single = "single"
    /// Dual simultaneous camera shooting (2 lenses, 2 frames).
    case dual = "dual"
    /// Triple simultaneous camera shooting (3 lenses, 3 frames; gracefully degrades on dual/single hardware).
    case triple = "triple"

    var id: String { rawValue }

    var lensCount: Int {
        switch self {
        case .single: return 1
        case .dual: return 2
        case .triple: return 3
        }
    }

    var shortTitle: String {
        switch self {
        case .single: return "单摄"
        case .dual: return "双摄"
        case .triple: return "三摄"
        }
    }

    var fullTitle: String {
        switch self {
        case .single: return "单摄像头拍摄"
        case .dual: return "双摄像头同步"
        case .triple: return "三摄像头同步"
        }
    }

    var subtitle: String {
        switch self {
        case .single: return "单画幅 · 1×主摄"
        case .dual: return "双画幅 · 2镜头同步"
        case .triple: return "三画幅 · 3镜头同步"
        }
    }

    var systemIcon: String {
        switch self {
        case .single: return "camera"
        case .dual: return "rectangle.split.1x2"
        case .triple: return "rectangle.grid.1x2"
        }
    }

    /// Layout templates compatible with this camera shooting mode.
    var availableLayouts: [LayoutMode] {
        switch self {
        case .single:
            return [.singleFrame]
        case .dual:
            return [.verticalDual, .horizontalDual, .dualFrontBack]
        case .triple:
            return [.verticalTri, .horizontalTri, .magazineSplit]
        }
    }

    var defaultLayout: LayoutMode {
        switch self {
        case .single: return .singleFrame
        case .dual: return .verticalDual
        case .triple: return .verticalTri
        }
    }

    // MARK: - UserDefaults Persistence

    private static let defaultsKey = "com.trishot.cameraShootingMode.v1"

    static func loadSaved() -> CameraShootingMode {
        if let raw = UserDefaults.standard.string(forKey: defaultsKey),
           let mode = CameraShootingMode(rawValue: raw) {
            return mode
        }
        return LayoutMode.loadSaved().cameraShootingMode
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Hardware session profile requested by the active `(CameraShootingMode, LayoutMode)`.
enum CaptureSessionProfile: Equatable, Sendable {
    /// Dedicated single rear Wide camera (`AVCaptureSession`).
    case singleRear
    /// Two simultaneous rear cameras (`AVCaptureMultiCamSession`: Wide + UltraWide, or Wide + Tele).
    case dualRear
    /// Simultaneous rear Wide + front Selfie (`AVCaptureMultiCamSession`).
    case dualFrontBack
    /// Three simultaneous rear cameras (`AVCaptureMultiCamSession`, auto-degrades if hardware lacks lenses).
    case tripleRear
}

/// Composition layouts supported identically across live preview, still capture,
/// Live Photo, synchronized video, and lossless post-capture editing.
enum LayoutMode: String, CaseIterable, Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Single full-frame portrait photo (1-camera mode).
    case singleFrame = "singleFrame"
    /// 1×2 vertical stacked dual-lens film diptych (2-camera mode).
    case verticalDual = "verticalDual"
    /// 2×1 horizontal gallery diptych (2-camera mode).
    case horizontalDual = "horizontalDual"
    /// Simultaneous rear scenery + front selfie dual story frame (2-camera mode).
    case dualFrontBack = "dualFrontBack"
    /// Classic 1×3 vertical stacked three-lens film strip (3-camera default).
    case verticalTri = "verticalTri"
    /// 3×1 horizontal gallery triptych (3-camera wide landscape high-res export).
    case horizontalTri = "horizontalTri"
    /// Magazine cover split: top hero 1× frame + bottom side-by-side detail pair (~3:4, 3-camera mode).
    case magazineSplit = "magazineSplit"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .singleFrame: return "单画幅"
        case .verticalDual: return "竖排双格"
        case .horizontalDual: return "横排双联"
        case .dualFrontBack: return "前后同框"
        case .verticalTri: return "竖排三格"
        case .horizontalTri: return "横排三联"
        case .magazineSplit: return "杂志排版"
        }
    }

    var fullTitle: String {
        switch self {
        case .singleFrame: return "经典单画幅"
        case .verticalDual: return "经典竖排双格"
        case .horizontalDual: return "横排双联画廊"
        case .dualFrontBack: return "前后镜头同框"
        case .verticalTri: return "经典竖排三格"
        case .horizontalTri: return "横排三联画廊"
        case .magazineSplit: return "一大两小杂志风"
        }
    }

    var systemIcon: String {
        switch self {
        case .singleFrame: return "rectangle.portrait"
        case .verticalDual: return "rectangle.split.1x2"
        case .horizontalDual: return "rectangle.split.2x1"
        case .dualFrontBack: return "arrow.triangle.2.circlepath.camera"
        case .verticalTri: return "rectangle.grid.1x2"
        case .horizontalTri: return "rectangle.split.3x1"
        case .magazineSplit: return "rectangle.split.2x2"
        }
    }

    /// Number of active photo windows in this layout (1 for single, 2 for dual, 3 for triple).
    var slotCount: Int {
        switch self {
        case .singleFrame: return 1
        case .verticalDual, .horizontalDual, .dualFrontBack: return 2
        case .verticalTri, .horizontalTri, .magazineSplit: return 3
        }
    }

    /// Corresponding camera count mode for this layout.
    var cameraShootingMode: CameraShootingMode {
        switch self {
        case .singleFrame: return .single
        case .verticalDual, .horizontalDual, .dualFrontBack: return .dual
        case .verticalTri, .horizontalTri, .magazineSplit: return .triple
        }
    }

    /// Hardware session profile required to capture this layout.
    var sessionProfile: CaptureSessionProfile {
        switch self {
        case .singleFrame: return .singleRear
        case .verticalDual, .horizontalDual: return .dualRear
        case .dualFrontBack: return .dualFrontBack
        case .verticalTri, .horizontalTri, .magazineSplit: return .tripleRear
        }
    }

    var isDualFrontBack: Bool {
        self == .dualFrontBack
    }

    var isTwoSlotRearDual: Bool {
        self == .verticalDual || self == .horizontalDual
    }

    var supportsSlotReversal: Bool {
        slotCount >= 2
    }

    /// Descriptive hint for the current slot order in the settings page.
    func orderSummary(reversed: Bool) -> String {
        switch self {
        case .singleFrame:
            return "主摄单画幅全屏取景"
        case .verticalDual:
            return reversed ? "上副摄 · 下主摄" : "上主摄 · 下副摄"
        case .horizontalDual:
            return reversed ? "左副摄 · 右主摄" : "左主摄 · 右副摄"
        case .dualFrontBack:
            return reversed ? "上前摄自拍 · 下后置风景" : "上后置风景 · 下前摄自拍"
        case .verticalTri:
            return reversed ? "上超广 · 中主摄 · 下长焦" : "上长焦 · 中主摄 · 下超广"
        case .horizontalTri:
            return reversed ? "左超广 · 中主摄 · 右长焦" : "左长焦 · 中主摄 · 右超广"
        case .magazineSplit:
            return reversed ? "上主摄 · 左长焦 · 右超广" : "上主摄 · 左超广 · 右长焦"
        }
    }

    // MARK: - UserDefaults Persistence

    private static let defaultsKey = "com.trishot.layoutMode.v1"

    static func loadSaved() -> LayoutMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = LayoutMode(rawValue: raw) else {
            return .verticalTri
        }
        return mode
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Five procedural border templates shared across live preview, Live Photo, video, and 3-tier still export.
enum FrameStyle: String, CaseIterable, Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Matte black film frame + darkroom gate inner vignettes + amber film typography.
    case classicFilm = "classicFilm"
    /// Warm museum gallery white border (#F6F4EF) + hairline inner strokes + refined footer.
    case galleryWhite = "galleryWhite"
    /// Pure black cinema letterbox with widescreen crop windows.
    case cinemaWide = "cinemaWide"
    /// Warm white narrow border + extended Polaroid signature footer with typewriter text.
    case polaroidStrip = "polaroidStrip"
    /// Minimalist thin black seam split with optional subtle corner stamps.
    case minimalSplit = "minimalSplit"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .classicFilm: return "黑框"
        case .galleryWhite: return "白边"
        case .cinemaWide: return "电影宽屏"
        case .polaroidStrip: return "复古留白"
        case .minimalSplit: return "无边框"
        }
    }

    var fullTitle: String {
        switch self {
        case .classicFilm: return "经典黑框"
        case .galleryWhite: return "画廊白边"
        case .cinemaWide: return "电影宽屏 2.35:1"
        case .polaroidStrip: return "复古留白"
        case .minimalSplit: return "极简无框"
        }
    }

    /// True when this style draws a visible physical border around the frames.
    var hasBorderFrame: Bool {
        self != .minimalSplit
    }

    /// Canvas background color matching each border theme for Metal clearColor & preview chrome.
    var clearColorRGB: (r: Double, g: Double, b: Double) {
        switch self {
        case .classicFilm: return (0.075, 0.074, 0.078)
        case .galleryWhite: return (0.965, 0.957, 0.937)
        case .cinemaWide: return (0.020, 0.020, 0.024)
        case .polaroidStrip: return (0.957, 0.945, 0.918)
        case .minimalSplit: return (0.035, 0.035, 0.038)
        }
    }

    // MARK: - UserDefaults Persistence (with legacy boolean compatibility)

    private static let defaultsKey = "com.trishot.frameStyle.v1"
    private static let legacyBoolKey = "com.trishot.filmFrameEnabled"

    static func loadSaved() -> FrameStyle {
        if let raw = UserDefaults.standard.string(forKey: defaultsKey),
           let style = FrameStyle(rawValue: raw) {
            return style
        }
        if UserDefaults.standard.object(forKey: legacyBoolKey) != nil {
            return UserDefaults.standard.bool(forKey: legacyBoolKey) ? .classicFilm : .minimalSplit
        }
        return .classicFilm
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Self-timer countdown options for hands-free capture.
enum TimerOption: Int, CaseIterable, Identifiable, Equatable, Sendable {
    case off = 0
    case three = 3
    case ten = 10

    var id: Int { rawValue }

    var next: TimerOption {
        switch self {
        case .off: return .three
        case .three: return .ten
        case .ten: return .off
        }
    }

    var badgeText: String? {
        switch self {
        case .off: return nil
        case .three: return "3s"
        case .ten: return "10s"
        }
    }

    var toastTitle: String {
        switch self {
        case .off: return "倒计时：关闭"
        case .three: return "倒计时：3 秒"
        case .ten: return "倒计时：10 秒"
        }
    }
}

/// Helper converting real optical camera hardware into authentic 35mm equivalent focal lengths.
enum FocalLengthHelper {
    static func equivalent35mm(forZoom zoom: Float) -> Int {
        switch zoom {
        case ..<0.7:
            return 13
        case 0.7..<1.3:
            return 24
        case 1.3..<1.75:
            return 35
        case 1.75..<2.25:
            return 48
        case 2.25..<2.75:
            return 65
        case 2.75..<3.45:
            return 77
        case 3.45..<4.45:
            return 100
        case 4.45..<5.5:
            return 120
        default:
            return max(24, Int((24.0 * zoom).rounded()))
        }
    }

    static func stampText(
        tier: CaptureTier,
        dualHasUltraWide: Bool,
        dualHasTele: Bool,
        nativeTeleZoom: Float,
        layoutMode: LayoutMode = .verticalTri,
        reversedSlotOrder: Bool = false
    ) -> String {
        if layoutMode == .singleFrame {
            return "24mm"
        }

        if layoutMode == .dualFrontBack {
            if tier == .dualFrontBack {
                return reversedSlotOrder ? "FRONT · 24mm" : "24mm · FRONT"
            }
            return "24mm · DUAL"
        }

        let teleMM = equivalent35mm(forZoom: nativeTeleZoom)

        if layoutMode.isTwoSlotRearDual {
            let pair: [String]
            switch tier {
            case .dualCam, .tripleCam:
                if dualHasUltraWide {
                    pair = ["24mm", "13mm"]
                } else if dualHasTele {
                    pair = ["\(teleMM)mm", "24mm"]
                } else {
                    pair = ["48mm", "24mm"]
                }
            default:
                pair = ["48mm", "24mm"]
            }
            let ordered = reversedSlotOrder ? Array(pair.reversed()) : pair
            return ordered.joined(separator: " · ")
        }

        let components: [String]
        switch tier {
        case .tripleCam:
            if layoutMode == .magazineSplit {
                // Hero=Wide(24), bottom pair = UltraWide(13) + Tele
                components = reversedSlotOrder ? ["24mm", "\(teleMM)mm", "13mm"] : ["24mm", "13mm", "\(teleMM)mm"]
                return components.joined(separator: " · ")
            }
            components = ["\(teleMM)mm", "24mm", "13mm"]
        case .dualCam:
            if dualHasUltraWide {
                components = layoutMode == .magazineSplit
                    ? (reversedSlotOrder ? ["24mm", "77mm", "13mm"] : ["24mm", "13mm", "77mm"])
                    : ["77mm", "24mm", "13mm"]
                if layoutMode == .magazineSplit { return components.joined(separator: " · ") }
            } else if dualHasTele {
                components = layoutMode == .magazineSplit
                    ? (reversedSlotOrder ? ["35mm", "\(teleMM)mm", "24mm"] : ["35mm", "24mm", "\(teleMM)mm"])
                    : ["\(teleMM)mm", "35mm", "24mm"]
                if layoutMode == .magazineSplit { return components.joined(separator: " · ") }
            } else {
                components = ["96mm", "48mm", "24mm"]
            }
        case .dualFrontBack:
            return reversedSlotOrder ? "FRONT · 24mm" : "24mm · FRONT"
        case .singleCam:
            components = ["96mm", "48mm", "24mm"]
        }
        let ordered = reversedSlotOrder ? Array(components.reversed()) : components
        return ordered.joined(separator: " · ")
    }

    /// Compact slash-joined focal summary ideal for pairing with city stamp (e.g. `SHANGHAI · 13/24/100mm`).
    static func compactSlashFocalText(from focalStampText: String) -> String {
        let parts = focalStampText
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2 else { return focalStampText }
        let allMM = parts.allSatisfy { $0.hasSuffix("mm") }
        if allMM {
            let nums = parts.map { $0.replacingOccurrences(of: "mm", with: "") }
            return nums.joined(separator: "/") + "mm"
        }
        return parts.joined(separator: " / ")
    }

    /// Combines optional city stamp and optional focal stamp cleanly for border footers.
    static func combinedLocationFocalStamp(cityText: String?, focalText: String?) -> String? {
        let cleanCity = cityText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validCity = (cleanCity?.isEmpty == false) ? cleanCity : nil
        let cleanFocal = focalText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validFocal = (cleanFocal?.isEmpty == false) ? cleanFocal : nil

        switch (validCity, validFocal) {
        case let (city?, focal?):
            return "\(city)  ·  \(compactSlashFocalText(from: focal))"
        case let (city?, nil):
            return city
        case let (nil, focal?):
            return focal
        case (nil, nil):
            return nil
        }
    }

    /// Formats a 90s quartz date stamp string such as `'26 12 11`.
    static func quartzDateString(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "''yy MM dd"
        return formatter.string(from: date)
    }
}

/// Six original film color presets (5 classic film stocks + clean original) shared by
/// live Metal preview, Live Photo, video recording, offscreen JPEG export, and border typography.
enum FilmPreset: String, CaseIterable, Identifiable, Codable, Equatable, Sendable {
    case portra400 = "portra400"
    case superia = "superia"
    case cinestill800T = "800t"
    case gold200 = "gold200"
    case hp5 = "hp5"
    case original = "original"

    var id: String { rawValue }

    /// Numeric index passed to `TriShotUniforms.filmPreset` in Metal.
    var shaderIndex: UInt32 {
        switch self {
        case .portra400: return 0
        case .superia: return 1
        case .cinestill800T: return 2
        case .gold200: return 3
        case .hp5: return 4
        case .original: return 5
        }
    }

    /// Short label for the horizontal film selector strip.
    var shortTitle: String {
        switch self {
        case .portra400: return "Portra"
        case .superia: return "Superia"
        case .cinestill800T: return "800T"
        case .gold200: return "Gold"
        case .hp5: return "黑白"
        case .original: return "原色"
        }
    }

    /// Compact technical stock badge shown in status/preview metadata.
    var stockBadge: String {
        switch self {
        case .portra400: return "PORTRA 400"
        case .superia: return "SUPERIA 400"
        case .cinestill800T: return "800T"
        case .gold200: return "GOLD 200"
        case .hp5: return "HP5 400"
        case .original: return "RAW"
        }
    }

    /// Subtle accent dot color on the horizontal preset selector.
    var swatchColor: Color {
        switch self {
        case .portra400: return Color(red: 0.91, green: 0.62, blue: 0.34)
        case .superia: return Color(red: 0.42, green: 0.80, blue: 0.72)
        case .cinestill800T: return Color(red: 0.90, green: 0.36, blue: 0.32)
        case .gold200: return Color(red: 0.96, green: 0.76, blue: 0.26)
        case .hp5: return Color(red: 0.76, green: 0.76, blue: 0.78)
        case .original: return Color(red: 0.92, green: 0.92, blue: 0.94)
        }
    }

    // MARK: - Procedural Film Border Edge Typography

    var borderPrimaryStamp: String {
        switch self {
        case .portra400: return "TRISHOT PORTRA 400"
        case .superia: return "TRISHOT SUPERIA 400"
        case .cinestill800T: return "TRISHOT 800T"
        case .gold200: return "TRISHOT GOLD 200"
        case .hp5: return "TRISHOT HP5 400"
        case .original: return "TRISHOT RAW"
        }
    }

    var borderSecondaryStamp: String {
        switch self {
        case .portra400: return "TRISHOT 400"
        case .superia: return "SUPERIA 400"
        case .cinestill800T: return "TUNGSTEN 800T"
        case .gold200: return "TRISHOT 200"
        case .hp5: return "B&W 400"
        case .original: return "TRISHOT STD"
        }
    }

    var borderLowerStamp: String {
        switch self {
        case .portra400: return "PORTRA 400-3"
        case .superia: return "SUPERIA 400-3"
        case .cinestill800T: return "800T CINE-3"
        case .gold200: return "GOLD 200-3"
        case .hp5: return "HP5 400-3"
        case .original: return "RAW COLOR-3"
        }
    }

    var borderRightStamp: String {
        switch self {
        case .portra400: return "SAFETY FILM 5040"
        case .superia: return "SAFETY FILM 400S"
        case .cinestill800T: return "TUNGSTEN 5219"
        case .gold200: return "SAFETY FILM 5094"
        case .hp5: return "PANCHRO FILM 400"
        case .original: return "NATURAL COLOR"
        }
    }

    var borderFooterStamp: String {
        "TRISHOT  ·  \(stockBadge)  ·  TRI-SYNC"
    }

    // MARK: - UserDefaults Persistence

    private static let defaultsKey = "com.trishot.selectedFilmPreset"

    static func loadSaved() -> FilmPreset {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let preset = FilmPreset(rawValue: raw) else {
            return .portra400
        }
        return preset
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// User-selectable composite export resolution tiers, persisted in UserDefaults.
enum ExportSizeOption: String, CaseIterable, Identifiable, Codable, Equatable, Hashable, Sendable {
    case compact = "compact"
    case standard = "standard"
    case ultra = "ultra"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .compact: return "轻巧"
        case .standard: return "标准"
        case .ultra: return "超清"
        }
    }

    var subtitle: String {
        switch self {
        case .compact: return "分享省流"
        case .standard: return "高清默认"
        case .ultra: return "细节收藏"
        }
    }

    func pixelDimensions(frameStyle: FrameStyle, layoutMode: LayoutMode = .verticalTri) -> (width: Int, height: Int) {
        let size = TriShotLayoutSpec.canvasSize(for: self, frameStyle: frameStyle, layoutMode: layoutMode)
        return (Int(size.width), Int(size.height))
    }

    func dimensionText(frameStyle: FrameStyle, layoutMode: LayoutMode = .verticalTri, spaced: Bool = false) -> String {
        let dims = pixelDimensions(frameStyle: frameStyle, layoutMode: layoutMode)
        return spaced ? "\(dims.width) × \(dims.height)" : "\(dims.width)×\(dims.height)"
    }

    // MARK: - UserDefaults Persistence

    private static let defaultsKey = "com.trishot.selectedExportSize"

    static func loadSaved() -> ExportSizeOption {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let option = ExportSizeOption(rawValue: raw) else {
            return .standard
        }
        return option
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// One-tap personal favorite film & layout recipe persisted as JSON in UserDefaults.
struct FilmRecipe: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var filmPreset: FilmPreset
    var customLUTID: UUID? = nil
    var customLUTName: String? = nil
    var filterIntensity: Float
    var frameStyle: FrameStyle
    var layoutMode: LayoutMode
    var blackMistStrength: Float
    var lightLeakEnabled: Bool
    var dateStampEnabled: Bool
    var focalStampEnabled: Bool
    var cityStampEnabled: Bool
    var reversedSlotOrder: Bool

    init(
        id: UUID = UUID(),
        name: String,
        filmPreset: FilmPreset,
        customLUTID: UUID? = nil,
        customLUTName: String? = nil,
        filterIntensity: Float,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        blackMistStrength: Float,
        lightLeakEnabled: Bool,
        dateStampEnabled: Bool,
        focalStampEnabled: Bool,
        cityStampEnabled: Bool,
        reversedSlotOrder: Bool
    ) {
        self.id = id
        self.name = name
        self.filmPreset = filmPreset
        self.customLUTID = customLUTID
        self.customLUTName = customLUTName
        self.filterIntensity = max(0.0, min(1.0, filterIntensity))
        self.frameStyle = frameStyle
        self.layoutMode = layoutMode
        self.blackMistStrength = max(0.0, min(1.0, blackMistStrength))
        self.lightLeakEnabled = lightLeakEnabled
        self.dateStampEnabled = dateStampEnabled
        self.focalStampEnabled = focalStampEnabled
        self.cityStampEnabled = cityStampEnabled
        self.reversedSlotOrder = reversedSlotOrder
    }

    var summaryBadge: String {
        let filmTitle = customLUTName ?? filmPreset.shortTitle
        var parts = [filmTitle, frameStyle.shortTitle]
        if blackMistStrength > 0.05 {
            parts.append("黑柔\(Int(round(blackMistStrength * 100)))%")
        }
        if lightLeakEnabled {
            parts.append("漏光")
        }
        return parts.joined(separator: "·")
    }
}

/// The three physical lens roles in TriShot.
/// In `dualFrontBack` mode: `.wide` carries the rear main camera and `.tele` carries the front selfie camera.
enum LensSlot: Int, CaseIterable, Hashable, Sendable {
    case tele = 0       // Close-up / telephoto (or front selfie in dualFrontBack)
    case wide = 1       // Main / standard (rear wide in dualFrontBack)
    case ultraWide = 2  // Wide landscape / ultra-wide (unused in dualFrontBack)

    /// Maps visual slot position to the physical lens displayed there for any `LayoutMode`.
    static func physicalLens(
        atVisualIndex index: Int,
        layoutMode: LayoutMode = .verticalTri,
        reversedSlotOrder: Bool
    ) -> LensSlot {
        switch layoutMode {
        case .singleFrame:
            return .wide
        case .verticalDual, .horizontalDual:
            switch (index, reversedSlotOrder) {
            case (0, false), (1, true): return .wide
            default: return .ultraWide
            }
        case .verticalTri, .horizontalTri:
            switch (index, reversedSlotOrder) {
            case (0, false), (2, true): return .tele
            case (1, _): return .wide
            default: return .ultraWide
            }
        case .magazineSplit:
            switch index {
            case 0: return .wide
            case 1: return reversedSlotOrder ? .tele : .ultraWide
            default: return reversedSlotOrder ? .ultraWide : .tele
            }
        case .dualFrontBack:
            switch (index, reversedSlotOrder) {
            case (0, false), (1, true): return .wide
            default: return .tele
            }
        }
    }

    /// Maps this physical lens to its visual window index, or `nil` if inactive in the given layout.
    func visualIndex(
        layoutMode: LayoutMode = .verticalTri,
        reversedSlotOrder: Bool
    ) -> Int? {
        switch layoutMode {
        case .singleFrame:
            return self == .wide ? 0 : nil
        case .verticalDual, .horizontalDual:
            switch self {
            case .wide: return reversedSlotOrder ? 1 : 0
            case .ultraWide: return reversedSlotOrder ? 0 : 1
            case .tele: return nil
            }
        case .verticalTri, .horizontalTri:
            switch (self, reversedSlotOrder) {
            case (.tele, false), (.ultraWide, true): return 0
            case (.wide, _): return 1
            case (.ultraWide, false), (.tele, true): return 2
            }
        case .magazineSplit:
            switch self {
            case .wide: return 0
            case .ultraWide: return reversedSlotOrder ? 2 : 1
            case .tele: return reversedSlotOrder ? 1 : 2
            }
        case .dualFrontBack:
            switch self {
            case .wide: return reversedSlotOrder ? 1 : 0
            case .tele: return reversedSlotOrder ? 0 : 1
            case .ultraWide: return nil
            }
        }
    }

    static func visualSlotDisplayName(visualIndex: Int, layoutMode: LayoutMode = .verticalTri) -> String {
        switch layoutMode {
        case .singleFrame:
            return "单画幅"
        case .verticalDual:
            return visualIndex == 0 ? "上格" : "下格"
        case .horizontalDual:
            return visualIndex == 0 ? "左格" : "右格"
        case .verticalTri:
            switch visualIndex {
            case 0: return "上格"
            case 1: return "中格"
            default: return "下格"
            }
        case .horizontalTri:
            switch visualIndex {
            case 0: return "左格"
            case 1: return "中格"
            default: return "右格"
            }
        case .magazineSplit:
            switch visualIndex {
            case 0: return "主图"
            case 1: return "左下"
            default: return "右下"
            }
        case .dualFrontBack:
            return visualIndex == 0 ? "上格" : "下格"
        }
    }
}

/// Per-slot independent framing adjustment for lossless post-capture reframing.
/// `offsetX` / `offsetY` are normalized upright UV offsets clamped strictly inside `[0, 1]`.
/// `extraZoom` is clamped to `1.0 ... 2.0` (default `1.0`).
struct SlotCropAdjustment: Equatable, Hashable, Sendable {
    var offsetX: Float = 0.0
    var offsetY: Float = 0.0
    var extraZoom: Float = 1.0

    static let identity = SlotCropAdjustment()
    static let minZoom: Float = 1.0
    static let maxZoom: Float = 2.0

    var isIdentity: Bool {
        abs(offsetX) < 0.0005 && abs(offsetY) < 0.0005 && abs(extraZoom - 1.0) < 0.0005
    }
}

/// Independent crop adjustments keyed by physical lens so reversing slot order carries
/// each lens's custom framing cleanly with it.
struct TriShotCropAdjustments: Equatable, Hashable, Sendable {
    var tele: SlotCropAdjustment = .identity
    var wide: SlotCropAdjustment = .identity
    var ultraWide: SlotCropAdjustment = .identity

    static let identity = TriShotCropAdjustments()

    var isIdentity: Bool {
        tele.isIdentity && wide.isIdentity && ultraWide.isIdentity
    }

    subscript(lens: LensSlot) -> SlotCropAdjustment {
        get {
            switch lens {
            case .tele: return tele
            case .wide: return wide
            case .ultraWide: return ultraWide
            }
        }
        set {
            switch lens {
            case .tele: tele = newValue
            case .wide: wide = newValue
            case .ultraWide: ultraWide = newValue
            }
        }
    }
}

/// Shared CPU/GPU UV crop-scale and strict boundary clamping math matching `TriShotShaders.metal`.
enum TriShotCropMath {
    static func cropScale(
        rawWidth: Float,
        rawHeight: Float,
        rawIsLandscape: Bool,
        windowNormRect: CGRect,
        canvasSize: CGSize,
        baseZoomFactor: Float,
        extraZoom: Float
    ) -> SIMD2<Float> {
        let dstW = max(1.0, Float(windowNormRect.width * canvasSize.width))
        let dstH = max(1.0, Float(windowNormRect.height * canvasSize.height))
        let dstAspect = dstW / dstH

        let rW = max(1.0, rawWidth)
        let rH = max(1.0, rawHeight)
        let srcAspect = rawIsLandscape ? (rH / rW) : (rW / rH)

        let baseScale: SIMD2<Float>
        if dstAspect > srcAspect {
            baseScale = SIMD2<Float>(1.0, srcAspect / dstAspect)
        } else {
            baseScale = SIMD2<Float>(dstAspect / srcAspect, 1.0)
        }

        let clampedExtra = max(SlotCropAdjustment.minZoom, min(SlotCropAdjustment.maxZoom, extraZoom))
        let totalZoom = max(1.0, baseZoomFactor) * clampedExtra
        return baseScale / totalZoom
    }

    static func maxOffset(for cropScale: SIMD2<Float>) -> SIMD2<Float> {
        SIMD2<Float>(
            max(0.0, 0.5 - 0.5 * cropScale.x),
            max(0.0, 0.5 - 0.5 * cropScale.y)
        )
    }

    static func clampedAdjustment(
        _ adjustment: SlotCropAdjustment,
        rawWidth: Float,
        rawHeight: Float,
        rawIsLandscape: Bool,
        windowNormRect: CGRect,
        canvasSize: CGSize,
        baseZoomFactor: Float
    ) -> SlotCropAdjustment {
        guard windowNormRect.width > 0.0001 && windowNormRect.height > 0.0001 else {
            return .identity
        }
        let clampedZoom = max(SlotCropAdjustment.minZoom, min(SlotCropAdjustment.maxZoom, adjustment.extraZoom))
        let scale = cropScale(
            rawWidth: rawWidth,
            rawHeight: rawHeight,
            rawIsLandscape: rawIsLandscape,
            windowNormRect: windowNormRect,
            canvasSize: canvasSize,
            baseZoomFactor: baseZoomFactor,
            extraZoom: clampedZoom
        )
        let limit = maxOffset(for: scale)
        let clampedX = max(-limit.x, min(limit.x, adjustment.offsetX))
        let clampedY = max(-limit.y, min(limit.y, adjustment.offsetY))
        return SlotCropAdjustment(offsetX: clampedX, offsetY: clampedY, extraZoom: clampedZoom)
    }
}

/// Shooting mode persisted in UserDefaults.
enum CaptureMode: String, CaseIterable, Identifiable, Equatable, Sendable {
    /// Zero-shutter-lag simultaneous multi-cam capture with Live Photo & temporal denoise.
    case actionSnap = "actionSnap"
    /// Sequential full-resolution AVCapturePhotoOutput per physical lens (Photonic Engine / Deep Fusion).
    case highQuality = "highQuality"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .actionSnap: return "抓拍"
        case .highQuality: return "高画质"
        }
    }

    private static let defaultsKey = "com.trishot.captureMode.v1"

    static func loadSaved() -> CaptureMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = CaptureMode(rawValue: raw) else {
            return .actionSnap
        }
        return mode
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Progress indicator displayed during sequential high-quality capture.
struct HighQualityCaptureProgress: Equatable {
    let currentStep: Int
    let totalSteps: Int
    let lensTitle: String

    var headline: String {
        "高画质拍摄 \(currentStep)/\(totalSteps) · \(lensTitle)"
    }
}

/// User-controlled rendering and capture toggles.
struct TriShotRenderSettings: Equatable, Sendable {
    private static let antiBlurDefaultsKey = "com.trishot.antiBlurFallbackEnabled.v2"
    private static let livePhotoDefaultsKey = "com.trishot.livePhotoEnabled.v1"
    private static let dateStampDefaultsKey = "com.trishot.dateStampEnabled.v1"
    private static let focalStampDefaultsKey = "com.trishot.focalStampEnabled.v1"
    private static let cityStampDefaultsKey = "com.trishot.cityStampEnabled.v1"
    private static let cinemaSubtitleDefaultsKey = "com.trishot.cinemaSubtitle.v1"
    private static let horizonLevelDefaultsKey = "com.trishot.horizonLevelEnabled.v1"
    private static let filterIntensityDefaultsKey = "com.trishot.filterIntensity.v1"
    private static let blackMistStrengthDefaultsKey = "com.trishot.blackMistStrength.v1"
    private static let lightLeakEnabledDefaultsKey = "com.trishot.lightLeakEnabled.v1"
    private static let reversedSlotOrderDefaultsKey = "com.trishot.reversedSlotOrder.v1"
    private static let videoMuteDefaultsKey = "com.trishot.videoMuteEnabled.v1"
    private static let customLUTIDDefaultsKey = "com.trishot.activeCustomLUTID.v1"

    var captureMode: CaptureMode = CaptureMode.loadSaved()
    var cameraShootingMode: CameraShootingMode = CameraShootingMode.loadSaved()
    var livePhotoEnabled: Bool = TriShotRenderSettings.loadSavedLivePhotoEnabled()
    var filmPreset: FilmPreset = FilmPreset.loadSaved()
    var customLUT: CustomLUTSelection? = nil
    var filterIntensity: Float = TriShotRenderSettings.loadSavedFilterIntensity()
    var exportSize: ExportSizeOption = ExportSizeOption.loadSaved()
    var layoutMode: LayoutMode = {
        let savedCamMode = CameraShootingMode.loadSaved()
        let savedLayout = LayoutMode.loadSaved()
        return savedCamMode.availableLayouts.contains(savedLayout) ? savedLayout : savedCamMode.defaultLayout
    }()
    var frameStyle: FrameStyle = FrameStyle.loadSaved()
    var blackMistStrength: Float = TriShotRenderSettings.loadSavedBlackMistStrength()
    var lightLeakEnabled: Bool = TriShotRenderSettings.loadSavedLightLeakEnabled()
    var lightLeakSeed: Float = 0.37
    var dateStampEnabled: Bool = TriShotRenderSettings.loadSavedDateStampEnabled()
    var focalStampEnabled: Bool = TriShotRenderSettings.loadSavedFocalStampEnabled()
    var cityStampEnabled: Bool = TriShotRenderSettings.loadSavedCityStampEnabled()
    var cinemaSubtitle: String = TriShotRenderSettings.loadSavedCinemaSubtitle()
    var horizonLevelEnabled: Bool = TriShotRenderSettings.loadSavedHorizonLevelEnabled()
    var reversedSlotOrder: Bool = TriShotRenderSettings.loadSavedReversedSlotOrder()
    var videoMuteEnabled: Bool = TriShotRenderSettings.loadSavedVideoMuteEnabled()
    var timerOption: TimerOption = .off
    var antiBlurFallbackEnabled: Bool = TriShotRenderSettings.loadSavedAntiBlurFallbackEnabled()

    // Dynamic stamp payloads refreshed from real hardware, reverse-geocoded location & current clock
    var focalStampText: String = "77mm · 24mm · 13mm"
    var cityStampText: String? = nil
    var dateStampText: String = FocalLengthHelper.quartzDateString()

    /// True when the active color pipeline can be blended via `filterIntensity` (any film preset except Original, or any custom LUT).
    var isFilterIntensityApplicable: Bool {
        customLUT != nil || filmPreset != .original
    }

    /// Display label for darkroom filtering & UI badges (custom LUT name if active, otherwise built-in short title).
    var effectiveFilmLabel: String {
        customLUT?.name ?? filmPreset.shortTitle
    }

    /// Uppercase stock badge printed on film borders & EXIF comments.
    var effectiveFilmStockBadge: String {
        customLUT?.borderBadgeName ?? filmPreset.stockBadge
    }

    /// Live Photo is only active while in Action Snap mode.
    var isLivePhotoEffectivelyActive: Bool {
        captureMode == .actionSnap && livePhotoEnabled
    }

    var effectiveSubtitle: String? {
        let trimmed = cinemaSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var effectiveDateStamp: String? {
        dateStampEnabled ? dateStampText : nil
    }

    var effectiveFocalStamp: String? {
        focalStampEnabled ? focalStampText : nil
    }

    var effectiveCityStamp: String? {
        guard cityStampEnabled, let city = cityStampText?.trimmingCharacters(in: .whitespacesAndNewlines), !city.isEmpty else {
            return nil
        }
        return city
    }

    var combinedLocationFocalStamp: String? {
        FocalLengthHelper.combinedLocationFocalStamp(
            cityText: effectiveCityStamp,
            focalText: effectiveFocalStamp
        )
    }

    /// True if any border frame, stamp, city label, or subtitle overlay needs to be rasterized and composited.
    var needsOverlayTexture: Bool {
        frameStyle.hasBorderFrame ||
        dateStampEnabled ||
        combinedLocationFocalStamp != nil ||
        effectiveSubtitle != nil
    }

    static func loadSavedAntiBlurFallbackEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: antiBlurDefaultsKey) != nil else { return false }
        return UserDefaults.standard.bool(forKey: antiBlurDefaultsKey)
    }

    static func saveAntiBlurFallbackEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: antiBlurDefaultsKey)
    }

    static func loadSavedLivePhotoEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: livePhotoDefaultsKey) != nil else { return false }
        return UserDefaults.standard.bool(forKey: livePhotoDefaultsKey)
    }

    static func saveLivePhotoEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: livePhotoDefaultsKey)
    }

    static func loadSavedDateStampEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: dateStampDefaultsKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: dateStampDefaultsKey)
    }

    static func saveDateStampEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: dateStampDefaultsKey)
    }

    static func loadSavedFocalStampEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: focalStampDefaultsKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: focalStampDefaultsKey)
    }

    static func saveFocalStampEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: focalStampDefaultsKey)
    }

    static func loadSavedCityStampEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: cityStampDefaultsKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: cityStampDefaultsKey)
    }

    static func saveCityStampEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: cityStampDefaultsKey)
    }

    static func loadSavedCinemaSubtitle() -> String {
        UserDefaults.standard.string(forKey: cinemaSubtitleDefaultsKey) ?? ""
    }

    static func saveCinemaSubtitle(_ text: String) {
        UserDefaults.standard.set(text, forKey: cinemaSubtitleDefaultsKey)
    }

    static func loadSavedHorizonLevelEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: horizonLevelDefaultsKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: horizonLevelDefaultsKey)
    }

    static func saveHorizonLevelEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: horizonLevelDefaultsKey)
    }

    static func loadSavedFilterIntensity() -> Float {
        guard UserDefaults.standard.object(forKey: filterIntensityDefaultsKey) != nil else { return 1.0 }
        return max(0.0, min(1.0, UserDefaults.standard.float(forKey: filterIntensityDefaultsKey)))
    }

    static func saveFilterIntensity(_ value: Float) {
        UserDefaults.standard.set(max(0.0, min(1.0, value)), forKey: filterIntensityDefaultsKey)
    }

    static func loadSavedBlackMistStrength() -> Float {
        guard UserDefaults.standard.object(forKey: blackMistStrengthDefaultsKey) != nil else { return 0.0 }
        return max(0.0, min(1.0, UserDefaults.standard.float(forKey: blackMistStrengthDefaultsKey)))
    }

    static func saveBlackMistStrength(_ value: Float) {
        UserDefaults.standard.set(max(0.0, min(1.0, value)), forKey: blackMistStrengthDefaultsKey)
    }

    static func loadSavedLightLeakEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: lightLeakEnabledDefaultsKey) != nil else { return false }
        return UserDefaults.standard.bool(forKey: lightLeakEnabledDefaultsKey)
    }

    static func saveLightLeakEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: lightLeakEnabledDefaultsKey)
    }

    static func loadSavedReversedSlotOrder() -> Bool {
        guard UserDefaults.standard.object(forKey: reversedSlotOrderDefaultsKey) != nil else { return false }
        return UserDefaults.standard.bool(forKey: reversedSlotOrderDefaultsKey)
    }

    static func saveReversedSlotOrder(_ reversed: Bool) {
        UserDefaults.standard.set(reversed, forKey: reversedSlotOrderDefaultsKey)
    }

    static func loadSavedVideoMuteEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: videoMuteDefaultsKey) != nil else { return false }
        return UserDefaults.standard.bool(forKey: videoMuteDefaultsKey)
    }

    static func saveVideoMuteEnabled(_ muted: Bool) {
        UserDefaults.standard.set(muted, forKey: videoMuteDefaultsKey)
    }

    static func loadSavedCustomLUTID() -> UUID? {
        guard let raw = UserDefaults.standard.string(forKey: customLUTIDDefaultsKey) else { return nil }
        return UUID(uuidString: raw)
    }

    static func saveCustomLUTID(_ id: UUID?) {
        if let id {
            UserDefaults.standard.set(id.uuidString, forKey: customLUTIDDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: customLUTIDDefaultsKey)
        }
    }
}

/// Complete EXIF / TIFF / GPS / MakerApple metadata bundle embedded into exported JPEGs.
struct ExportMetadata: @unchecked Sendable {
    let captureDate: Date
    let location: CLLocation?
    let filmPreset: FilmPreset
    let customLUTName: String?
    let filterIntensity: Float
    let frameStyle: FrameStyle
    let layoutMode: LayoutMode
    let captureMode: CaptureMode
    let focalStampText: String
    let livePhotoAssetIdentifier: String?

    init(
        captureDate: Date,
        location: CLLocation?,
        filmPreset: FilmPreset,
        customLUTName: String? = nil,
        filterIntensity: Float,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        captureMode: CaptureMode,
        focalStampText: String,
        livePhotoAssetIdentifier: String?
    ) {
        self.captureDate = captureDate
        self.location = location
        self.filmPreset = filmPreset
        self.customLUTName = customLUTName
        self.filterIntensity = filterIntensity
        self.frameStyle = frameStyle
        self.layoutMode = layoutMode
        self.captureMode = captureMode
        self.focalStampText = focalStampText
        self.livePhotoAssetIdentifier = livePhotoAssetIdentifier
    }

    var effectiveFilmStockBadge: String {
        if let customLUTName, !customLUTName.isEmpty {
            return CustomLUTSelection.makeBorderBadge(from: customLUTName)
        }
        return filmPreset.stockBadge
    }
}

/// Lightweight YUV frame sample used for multi-frame temporal denoise bursts.
struct RawYUVFrameSample: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let pts: CMTime
    let isBT601: Bool
    let iso: Float
}

/// Per-slot frame payload bound zero-copy into the Metal shader.
struct SlotFramePacket: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let pts: CMTime
    let isBT601: Bool
    let zoomFactor: Float
    let exposureGain: Float
    let colorBalance: SIMD3<Float>
    let isCroppedFallback: Bool
    let iso: Float
    let mirrorX: Bool

    init(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        isBT601: Bool,
        zoomFactor: Float,
        exposureGain: Float,
        colorBalance: SIMD3<Float>,
        isCroppedFallback: Bool,
        iso: Float,
        mirrorX: Bool = false
    ) {
        self.pixelBuffer = pixelBuffer
        self.pts = pts
        self.isBT601 = isBT601
        self.zoomFactor = zoomFactor
        self.exposureGain = exposureGain
        self.colorBalance = colorBalance
        self.isCroppedFallback = isCroppedFallback
        self.iso = iso
        self.mirrorX = mirrorX
    }
}

/// A PTS-aligned triplet (or rear+front pair) of frames ready for live preview or high-resolution export.
struct SynchronizedFrameSet: @unchecked Sendable {
    let tele: SlotFramePacket
    let wide: SlotFramePacket
    let ultraWide: SlotFramePacket
    let deltaMs: Double
    let captureTime: Date

    var usedTeleFallback: Bool {
        tele.isCroppedFallback
    }
}

/// Primary PTS-aligned triplet paired with recent per-lens history frames (~100-130ms)
/// for anti-ghosting multi-frame temporal denoising on still capture.
struct SynchronizedBurstFrameSet: @unchecked Sendable {
    let primary: SynchronizedFrameSet
    let teleHistory: [RawYUVFrameSample]
    let wideHistory: [RawYUVFrameSample]
    let ultraWideHistory: [RawYUVFrameSample]
}

/// High-resolution single-lens still photo payload captured in High Quality mode.
struct HighQualitySlotImage: @unchecked Sendable {
    let cgImage: CGImage
    let zoomFactor: Float
    let exposureGain: Float
    let colorBalance: SIMD3<Float>
    let iso: Float
    let isCroppedFallback: Bool
}

/// Three full-resolution still images ready for unified Metal film compositing.
struct HighQualityTriplet: @unchecked Sendable {
    let tele: HighQualitySlotImage
    let wide: HighQualitySlotImage
    let ultraWide: HighQualitySlotImage
    let captureTime: Date
    let tier: CaptureTier
    let usedFallback: Bool
}

/// Unfiltered, borderless upright per-lens source image retained for lossless post-capture editing.
struct EditableSlotImage: @unchecked Sendable {
    let cgImage: CGImage
    let zoomFactor: Float
    let exposureGain: Float
    let colorBalance: SIMD3<Float>
    let iso: Float
    let enableChromaDenoise: Bool
    let mirrorX: Bool

    init(
        cgImage: CGImage,
        zoomFactor: Float,
        exposureGain: Float,
        colorBalance: SIMD3<Float>,
        iso: Float,
        enableChromaDenoise: Bool,
        mirrorX: Bool = false
    ) {
        self.cgImage = cgImage
        self.zoomFactor = zoomFactor
        self.exposureGain = exposureGain
        self.colorBalance = colorBalance
        self.iso = iso
        self.enableChromaDenoise = enableChromaDenoise
        self.mirrorX = mirrorX
    }
}

/// Lossless 3-lens source bundle retained exclusively for the most recently captured photo
/// (released automatically when replaced by a newer capture).
struct EditableTriShotSource: @unchecked Sendable {
    let id: UUID
    let tele: EditableSlotImage
    let wide: EditableSlotImage
    let ultraWide: EditableSlotImage
    let capturedAt: Date
    let location: CLLocation?
    let cityName: String?
    let tier: CaptureTier
    let dualHasUltraWide: Bool
    let dualHasTele: Bool
    let nativeTeleZoom: Float
    let captureMode: CaptureMode
    let syncDeltaMs: Double
    let usedTeleFallback: Bool

    func slotImage(for lens: LensSlot) -> EditableSlotImage {
        switch lens {
        case .tele: return tele
        case .wide: return wide
        case .ultraWide: return ultraWide
        }
    }

    func focalStampText(layoutMode: LayoutMode, reversedSlotOrder: Bool) -> String {
        FocalLengthHelper.stampText(
            tier: tier,
            dualHasUltraWide: dualHasUltraWide,
            dualHasTele: dualHasTele,
            nativeTeleZoom: nativeTeleZoom,
            layoutMode: layoutMode,
            reversedSlotOrder: reversedSlotOrder
        )
    }
}

/// Complete non-destructive post-capture editing state applied cleanly onto `EditableTriShotSource`.
struct TriShotEditState: Equatable, Sendable {
    var filmPreset: FilmPreset
    var customLUT: CustomLUTSelection? = nil
    var filterIntensity: Float
    var frameStyle: FrameStyle
    var layoutMode: LayoutMode
    var blackMistStrength: Float
    var lightLeakEnabled: Bool
    var lightLeakSeed: Float
    var dateStampEnabled: Bool
    var focalStampEnabled: Bool
    var cityStampEnabled: Bool
    var cinemaSubtitle: String
    var reversedSlotOrder: Bool
    var cropAdjustments: TriShotCropAdjustments = .identity
    var exportSize: ExportSizeOption

    var isFilterIntensityApplicable: Bool {
        customLUT != nil || filmPreset != .original
    }

    var effectiveFilmLabel: String {
        customLUT?.name ?? filmPreset.shortTitle
    }

    var effectiveFilmStockBadge: String {
        customLUT?.borderBadgeName ?? filmPreset.stockBadge
    }

    func toRenderSettings(source: EditableTriShotSource) -> TriShotRenderSettings {
        var s = TriShotRenderSettings()
        s.captureMode = source.captureMode
        s.cameraShootingMode = layoutMode.cameraShootingMode
        s.filmPreset = filmPreset
        s.customLUT = customLUT
        s.filterIntensity = filterIntensity
        s.frameStyle = frameStyle
        s.layoutMode = layoutMode
        s.blackMistStrength = blackMistStrength
        s.lightLeakEnabled = lightLeakEnabled
        s.lightLeakSeed = lightLeakSeed
        s.exportSize = exportSize
        s.dateStampEnabled = dateStampEnabled
        s.focalStampEnabled = focalStampEnabled
        s.cityStampEnabled = cityStampEnabled
        s.cityStampText = source.cityName
        s.cinemaSubtitle = cinemaSubtitle
        s.reversedSlotOrder = reversedSlotOrder
        s.dateStampText = FocalLengthHelper.quartzDateString(for: source.capturedAt)
        s.focalStampText = source.focalStampText(layoutMode: layoutMode, reversedSlotOrder: reversedSlotOrder)
        return s
    }
}

/// Live telemetry exposed by the capture engine to SwiftUI.
struct CaptureStatusSnapshot: Equatable {
    var tier: CaptureTier = .tripleCam
    var dualHasUltraWide: Bool = false
    var dualHasTele: Bool = false
    var lensSummary: String = "0.5× · 1× · --"
    var nativeTeleZoom: Float = 3.0
    var focalStampText: String = "77mm · 24mm · 13mm"
    var currentFPS: Int = 30
    var hardwareCost: Float = 0
    var systemPressureCost: Float = 0
    var isTeleFallbackActive: Bool = false
    var isThermalThrottled: Bool = false
    var isTorchSupported: Bool = false
    var isTorchEnabled: Bool = false
    var isAEAFLocked: Bool = false
    var authorizationDenied: Bool = false
    var isSessionRunning: Bool = false
    var errorMessage: String? = nil
}

/// Media type for the latest captured item shown in the thumbnail & PhotoPreviewSheet.
enum CapturedMediaKind: Equatable, Sendable {
    case photo
    case livePhoto
    case video
}

/// Captured composite photo, Live Photo, or synchronized video kept in memory for quick preview and sharing.
struct CapturedPhotoItem: Identifiable {
    let id = UUID()
    let mediaKind: CapturedMediaKind
    let thumbnail: UIImage
    let fullImage: UIImage
    let jpegData: Data?
    let livePhotoVideoURL: URL?
    let videoURL: URL?
    let videoDuration: TimeInterval?
    let pixelWidth: Int
    let pixelHeight: Int
    let exportSize: ExportSizeOption
    let frameStyle: FrameStyle
    let layoutMode: LayoutMode
    let syncDeltaMs: Double
    let capturedAt: Date
    let savedToLibrary: Bool
    let tier: CaptureTier
    let usedTeleFallback: Bool
    let filmPreset: FilmPreset
    let customLUTName: String?
    let captureMode: CaptureMode
    let editableSource: EditableTriShotSource?
    let editState: TriShotEditState?

    var filmStockBadge: String {
        if let customLUTName, !customLUTName.isEmpty {
            return CustomLUTSelection.makeBorderBadge(from: customLUTName)
        }
        return filmPreset.stockBadge
    }

    var filmDisplayLabel: String {
        if let customLUTName, !customLUTName.isEmpty {
            return customLUTName
        }
        return filmPreset.shortTitle
    }

    var isLivePhoto: Bool {
        mediaKind == .livePhoto
    }

    var isVideo: Bool {
        mediaKind == .video
    }

    var canEditLosslessly: Bool {
        !isVideo && editableSource != nil
    }
}

/// Layout geometry engine shared identically by the Metal shader, CoreGraphics border generator,
/// tap/long-press focus coordinate converter, and post-capture gesture reframer across all 4 `LayoutMode`s.
enum TriShotLayoutSpec {
    struct LayoutGeometry {
        let width: Int
        let height: Int
        let marginX: CGFloat
        let windows: [CGRect]   // 3 windows for tri-lens layouts, 2 windows for dualFrontBack
    }

    // Standard reference width for verticalTri typography scaling
    static let standardReferenceWidth: Int = 1800

    /// Resolution scale factor relative to standard tier.
    static func sizeScaleFactor(for option: ExportSizeOption) -> CGFloat {
        switch option {
        case .compact: return 2.0 / 3.0
        case .standard: return 1.0
        case .ultra: return 4.0 / 3.0
        }
    }

    /// Reference typography scale factor so fonts, stroke widths, and glow radii remain visually harmonious across all layouts.
    static func typographyScale(for option: ExportSizeOption, layoutMode: LayoutMode) -> CGFloat {
        let base = sizeScaleFactor(for: option)
        switch layoutMode {
        case .singleFrame: return base * 1.00
        case .verticalDual: return base * 1.00
        case .horizontalDual: return base * 1.08
        case .dualFrontBack: return base * 1.00
        case .verticalTri: return base
        case .horizontalTri: return base * 1.12
        case .magazineSplit: return base * 1.08
        }
    }

    /// Returns exact pixel canvas size and pixel window rects (top-left origin) for any
    /// `(ExportSizeOption, FrameStyle, LayoutMode)`.
    static func geometry(
        for option: ExportSizeOption = .standard,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode = .verticalTri
    ) -> LayoutGeometry {
        switch layoutMode {
        case .singleFrame:
            return singleFrameGeometry(option: option, frameStyle: frameStyle)
        case .verticalDual:
            return verticalDualGeometry(option: option, frameStyle: frameStyle)
        case .horizontalDual:
            return horizontalDualGeometry(option: option, frameStyle: frameStyle)
        case .dualFrontBack:
            return dualFrontBackGeometry(option: option, frameStyle: frameStyle)
        case .verticalTri:
            return verticalTriGeometry(option: option, frameStyle: frameStyle)
        case .horizontalTri:
            return horizontalTriGeometry(option: option, frameStyle: frameStyle)
        case .magazineSplit:
            return magazineSplitGeometry(option: option, frameStyle: frameStyle)
        }
    }

    // MARK: - 0A. Single Full-Frame Portrait (~1800 × 2400 standard)

    private static func singleFrameGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let s = sizeScaleFactor(for: option)
        func px(_ v: CGFloat) -> CGFloat { (v * s).rounded() }
        func evenInt(_ v: CGFloat) -> Int {
            let n = Int((v * s).rounded())
            return n % 2 == 0 ? n : n + 1
        }

        let width: Int
        let height: Int
        let marginX: CGFloat
        let topMargin: CGFloat
        let winH: CGFloat

        switch frameStyle {
        case .classicFilm:
            width = evenInt(1800)
            height = evenInt(2400)
            marginX = px(84)
            topMargin = px(124)
            winH = px(2084)
        case .galleryWhite:
            width = evenInt(1800)
            height = evenInt(2400)
            marginX = px(108)
            topMargin = px(120)
            winH = px(2004)
        case .cinemaWide:
            width = evenInt(1800)
            height = evenInt(1560)
            marginX = px(60)
            topMargin = px(330)
            winH = px(716)
        case .polaroidStrip:
            width = evenInt(1800)
            height = evenInt(2360)
            marginX = px(96)
            topMargin = px(96)
            winH = px(1856)
        case .minimalSplit:
            width = evenInt(1800)
            height = evenInt(2400)
            marginX = 0
            topMargin = 0
            winH = CGFloat(height)
        }

        let winW = CGFloat(width) - 2.0 * marginX
        let rect = CGRect(x: marginX, y: topMargin, width: winW, height: winH)
        return LayoutGeometry(width: width, height: height, marginX: marginX, windows: [rect])
    }

    // MARK: - 0B. Vertical 1x2 Dual Diptych (~1800 × 2740 standard)

    private static func verticalDualGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let s = sizeScaleFactor(for: option)
        func px(_ v: CGFloat) -> CGFloat { (v * s).rounded() }
        func evenInt(_ v: CGFloat) -> Int {
            let n = Int((v * s).rounded())
            return n % 2 == 0 ? n : n + 1
        }

        let width: Int
        let height: Int
        let marginX: CGFloat
        let topMargin: CGFloat
        let gapY: CGFloat
        let winH: CGFloat

        switch frameStyle {
        case .classicFilm:
            width = evenInt(1800)
            height = evenInt(2740)
            marginX = px(72)
            topMargin = px(124)
            gapY = px(76)
            winH = px(1160)
        case .galleryWhite:
            width = evenInt(1800)
            height = evenInt(2760)
            marginX = px(90)
            topMargin = px(120)
            gapY = px(84)
            winH = px(1140)
        case .cinemaWide:
            width = evenInt(1800)
            height = evenInt(2400)
            marginX = px(54)
            topMargin = px(300)
            gapY = px(108)
            winH = px(720)
        case .polaroidStrip:
            width = evenInt(1800)
            height = evenInt(2920)
            marginX = px(81)
            topMargin = px(84)
            gapY = px(60)
            winH = px(1140)
        case .minimalSplit:
            width = evenInt(1800)
            height = evenInt(2660)
            marginX = 0
            topMargin = 0
            gapY = px(20)
            winH = ((CGFloat(height) - gapY) / 2.0).rounded()
        }

        let winW = CGFloat(width) - 2.0 * marginX
        let topRect = CGRect(x: marginX, y: topMargin, width: winW, height: winH)
        let botRect = CGRect(x: marginX, y: topMargin + winH + gapY, width: winW, height: winH)
        return LayoutGeometry(width: width, height: height, marginX: marginX, windows: [topRect, botRect])
    }

    // MARK: - 0C. Horizontal 2x1 Dual Gallery Diptych (~2880 × 1920 standard)

    private static func horizontalDualGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let s = sizeScaleFactor(for: option)
        func px(_ v: CGFloat) -> CGFloat { (v * s).rounded() }
        func evenInt(_ v: CGFloat) -> Int {
            let n = Int((v * s).rounded())
            return n % 2 == 0 ? n : n + 1
        }

        let width: Int
        let height: Int
        let marginX: CGFloat
        let gapX: CGFloat
        let topMargin: CGFloat
        let winH: CGFloat

        switch frameStyle {
        case .classicFilm:
            width = evenInt(2880)
            height = evenInt(1920)
            marginX = px(96)
            gapX = px(56)
            topMargin = px(136)
            winH = px(1560)
        case .galleryWhite:
            width = evenInt(2880)
            height = evenInt(1980)
            marginX = px(120)
            gapX = px(64)
            topMargin = px(120)
            winH = px(1540)
        case .cinemaWide:
            width = evenInt(2880)
            height = evenInt(1800)
            marginX = px(72)
            gapX = px(40)
            topMargin = px(300)
            winH = px(1060)
        case .polaroidStrip:
            width = evenInt(2880)
            height = evenInt(2100)
            marginX = px(96)
            gapX = px(56)
            topMargin = px(90)
            winH = px(1540)
        case .minimalSplit:
            width = evenInt(2880)
            height = evenInt(1800)
            marginX = 0
            gapX = px(20)
            topMargin = 0
            winH = CGFloat(height)
        }

        let winW = ((CGFloat(width) - 2.0 * marginX - gapX) / 2.0).rounded()
        let totalInner = winW * 2.0 + gapX
        let startX = ((CGFloat(width) - totalInner) / 2.0).rounded()

        let rects = (0..<2).map { idx in
            CGRect(x: startX + CGFloat(idx) * (winW + gapX), y: topMargin, width: winW, height: winH)
        }
        return LayoutGeometry(width: width, height: height, marginX: marginX, windows: rects)
    }

    // MARK: - 1. Vertical 1x3 Classic Tri-Strip

    private static func verticalTriGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let (w, h, mX, winW, winH, topM, gapY): (Int, Int, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
        switch (frameStyle, option) {
        case (.classicFilm, .compact):
            (w, h, mX, winW, winH, topM, gapY) = (1200, 2484, 48, 1104, 736, 83, 55)
        case (.classicFilm, .standard):
            (w, h, mX, winW, winH, topM, gapY) = (1800, 3725, 72, 1656, 1104, 125, 82)
        case (.classicFilm, .ultra):
            (w, h, mX, winW, winH, topM, gapY) = (2400, 4968, 96, 2208, 1472, 166, 110)

        case (.galleryWhite, .compact):
            (w, h, mX, winW, winH, topM, gapY) = (1200, 2484, 60, 1080, 720, 84, 60)
        case (.galleryWhite, .standard):
            (w, h, mX, winW, winH, topM, gapY) = (1800, 3726, 90, 1620, 1080, 126, 90)
        case (.galleryWhite, .ultra):
            (w, h, mX, winW, winH, topM, gapY) = (2400, 4968, 120, 2160, 1440, 168, 120)

        case (.cinemaWide, .compact):
            (w, h, mX, winW, winH, topM, gapY) = (1200, 2134, 36, 1128, 480, 228, 86)
        case (.cinemaWide, .standard):
            (w, h, mX, winW, winH, topM, gapY) = (1800, 3200, 54, 1692, 720, 342, 129)
        case (.cinemaWide, .ultra):
            (w, h, mX, winW, winH, topM, gapY) = (2400, 4268, 72, 2256, 960, 456, 172)

        case (.polaroidStrip, .compact):
            (w, h, mX, winW, winH, topM, gapY) = (1200, 2640, 54, 1092, 728, 56, 40)
        case (.polaroidStrip, .standard):
            (w, h, mX, winW, winH, topM, gapY) = (1800, 3960, 81, 1638, 1092, 84, 60)
        case (.polaroidStrip, .ultra):
            (w, h, mX, winW, winH, topM, gapY) = (2400, 5280, 108, 2184, 1456, 112, 80)

        case (.minimalSplit, .compact):
            (w, h, mX, winW, winH, topM, gapY) = (1200, 2426, 0, 1200, 800, 0, 13)
        case (.minimalSplit, .standard):
            (w, h, mX, winW, winH, topM, gapY) = (1800, 3640, 0, 1800, 1200, 0, 20)
        case (.minimalSplit, .ultra):
            (w, h, mX, winW, winH, topM, gapY) = (2400, 4854, 0, 2400, 1600, 0, 27)
        }

        let rects = (0..<3).map { idx in
            CGRect(x: mX, y: topM + CGFloat(idx) * (winH + gapY), width: winW, height: winH)
        }
        return LayoutGeometry(width: w, height: h, marginX: mX, windows: rects)
    }

    // MARK: - 2. Horizontal 3x1 Gallery Triptych (~3600 × 1760 standard)

    private static func horizontalTriGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let s = sizeScaleFactor(for: option)
        func px(_ v: CGFloat) -> CGFloat { (v * s).rounded() }
        func evenInt(_ v: CGFloat) -> Int {
            let n = Int((v * s).rounded())
            return n % 2 == 0 ? n : n + 1
        }

        let width: Int
        let height: Int
        let marginX: CGFloat
        let gapX: CGFloat
        let topMargin: CGFloat
        let winH: CGFloat

        switch frameStyle {
        case .classicFilm:
            width = evenInt(3600)
            height = evenInt(1760)
            marginX = px(96)
            gapX = px(48)
            topMargin = px(136)
            winH = px(1472)
        case .galleryWhite:
            width = evenInt(3600)
            height = evenInt(1820)
            marginX = px(120)
            gapX = px(60)
            topMargin = px(120)
            winH = px(1440)
        case .cinemaWide:
            width = evenInt(3600)
            height = evenInt(1680)
            marginX = px(72)
            gapX = px(36)
            topMargin = px(290)
            winH = px(980)
        case .polaroidStrip:
            width = evenInt(3600)
            height = evenInt(1960)
            marginX = px(96)
            gapX = px(48)
            topMargin = px(90)
            winH = px(1440)
        case .minimalSplit:
            width = evenInt(3600)
            height = evenInt(1600)
            marginX = 0
            gapX = px(18)
            topMargin = 0
            winH = CGFloat(height)
        }

        let winW = ((CGFloat(width) - 2.0 * marginX - 2.0 * gapX) / 3.0).rounded()
        let totalInner = winW * 3.0 + gapX * 2.0
        let startX = ((CGFloat(width) - totalInner) / 2.0).rounded()

        let rects = (0..<3).map { idx in
            CGRect(x: startX + CGFloat(idx) * (winW + gapX), y: topMargin, width: winW, height: winH)
        }
        return LayoutGeometry(width: width, height: height, marginX: marginX, windows: rects)
    }

    // MARK: - 3. Magazine Split (Hero Top + Two Detail Frames Bottom, ~2160 × 2880 standard)

    private static func magazineSplitGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let s = sizeScaleFactor(for: option)
        func px(_ v: CGFloat) -> CGFloat { (v * s).rounded() }
        func evenInt(_ v: CGFloat) -> Int {
            let n = Int((v * s).rounded())
            return n % 2 == 0 ? n : n + 1
        }

        let width: Int
        let height: Int
        let marginX: CGFloat
        let topMargin: CGFloat
        let gap: CGFloat
        let heroH: CGFloat
        let subH: CGFloat

        switch frameStyle {
        case .classicFilm:
            width = evenInt(2160)
            height = evenInt(2880)
            marginX = px(84)
            topMargin = px(120)
            gap = px(54)
            heroH = px(1494)
            subH = px(1044)
        case .galleryWhite:
            width = evenInt(2160)
            height = evenInt(2880)
            marginX = px(108)
            topMargin = px(120)
            gap = px(60)
            heroH = px(1404)
            subH = px(1044)
        case .cinemaWide:
            width = evenInt(2160)
            height = evenInt(2880)
            marginX = px(66)
            topMargin = px(250)
            gap = px(60)
            heroH = px(1140)
            subH = px(970)
        case .polaroidStrip:
            width = evenInt(2160)
            height = evenInt(2980)
            marginX = px(90)
            topMargin = px(90)
            gap = px(48)
            heroH = px(1440)
            subH = px(1010)
        case .minimalSplit:
            width = evenInt(2160)
            height = evenInt(2880)
            marginX = 0
            topMargin = 0
            gap = px(18)
            heroH = px(1620)
            subH = CGFloat(height) - heroH - gap
        }

        let heroW = CGFloat(width) - 2.0 * marginX
        let subW = ((heroW - gap) / 2.0).rounded()
        let heroRect = CGRect(x: marginX, y: topMargin, width: heroW, height: heroH)
        let subY = topMargin + heroH + gap
        let subLeft = CGRect(x: marginX, y: subY, width: subW, height: subH)
        let subRight = CGRect(x: marginX + heroW - subW, y: subY, width: subW, height: subH)

        return LayoutGeometry(width: width, height: height, marginX: marginX, windows: [heroRect, subLeft, subRight])
    }

    // MARK: - 4. Dual Front & Back Story Frame (Upper Hero Rear + Lower Selfie, ~1800 × 2880 standard)

    private static func dualFrontBackGeometry(option: ExportSizeOption, frameStyle: FrameStyle) -> LayoutGeometry {
        let s = sizeScaleFactor(for: option)
        func px(_ v: CGFloat) -> CGFloat { (v * s).rounded() }
        func evenInt(_ v: CGFloat) -> Int {
            let n = Int((v * s).rounded())
            return n % 2 == 0 ? n : n + 1
        }

        let width: Int
        let height: Int
        let marginX: CGFloat
        let topMargin: CGFloat
        let gapY: CGFloat
        let topH: CGFloat
        let botH: CGFloat

        switch frameStyle {
        case .classicFilm:
            width = evenInt(1800)
            height = evenInt(2880)
            marginX = px(72)
            topMargin = px(120)
            gapY = px(66)
            topH = px(1560)
            botH = px(960)
        case .galleryWhite:
            width = evenInt(1800)
            height = evenInt(2880)
            marginX = px(90)
            topMargin = px(120)
            gapY = px(72)
            topH = px(1512)
            botH = px(936)
        case .cinemaWide:
            width = evenInt(1800)
            height = evenInt(2700)
            marginX = px(54)
            topMargin = px(250)
            gapY = px(82)
            topH = px(1128)
            botH = px(740)
        case .polaroidStrip:
            width = evenInt(1800)
            height = evenInt(2960)
            marginX = px(81)
            topMargin = px(84)
            gapY = px(54)
            topH = px(1520)
            botH = px(940)
        case .minimalSplit:
            width = evenInt(1800)
            height = evenInt(2800)
            marginX = 0
            topMargin = 0
            gapY = px(18)
            topH = px(1722)
            botH = CGFloat(height) - topH - gapY
        }

        let winW = CGFloat(width) - 2.0 * marginX
        let topRect = CGRect(x: marginX, y: topMargin, width: winW, height: topH)
        let botRect = CGRect(x: marginX, y: topMargin + topH + gapY, width: winW, height: botH)

        return LayoutGeometry(width: width, height: height, marginX: marginX, windows: [topRect, botRect])
    }

    /// 16-aligned H.264 video & Live Photo dimensions matching each `(FrameStyle, LayoutMode)` exact aspect ratio.
    static func videoDimensions(for frameStyle: FrameStyle, layoutMode: LayoutMode = .verticalTri) -> (width: Int, height: Int) {
        if layoutMode == .verticalTri {
            switch frameStyle {
            case .classicFilm, .galleryWhite:
                return (720, 1488)
            case .cinemaWide:
                return (720, 1280)
            case .polaroidStrip:
                return (720, 1584)
            case .minimalSplit:
                return (720, 1456)
            }
        }

        let ratio = aspectRatio(for: .standard, frameStyle: frameStyle, layoutMode: layoutMode)
        let baseWidth: CGFloat = (layoutMode == .horizontalTri || layoutMode == .horizontalDual) ? 1280.0 : 720.0
        let rawH = baseWidth / max(0.25, ratio)
        let alignedH = max(320, Int((rawH / 16.0).rounded()) * 16)
        return (Int(baseWidth), alignedH)
    }

    static func canvasSize(
        for option: ExportSizeOption = .standard,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode = .verticalTri
    ) -> CGSize {
        let g = geometry(for: option, frameStyle: frameStyle, layoutMode: layoutMode)
        return CGSize(width: g.width, height: g.height)
    }

    static func aspectRatio(
        for option: ExportSizeOption = .standard,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode = .verticalTri
    ) -> CGFloat {
        let s = canvasSize(for: option, frameStyle: frameStyle, layoutMode: layoutMode)
        return s.width / max(1.0, s.height)
    }

    /// Returns the pixel rect (top-left origin) of a visual window index.
    static func windowRect(
        visualIndex: Int,
        option: ExportSizeOption = .standard,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode = .verticalTri
    ) -> CGRect {
        let g = geometry(for: option, frameStyle: frameStyle, layoutMode: layoutMode)
        guard visualIndex >= 0 && visualIndex < g.windows.count else {
            return .zero
        }
        return g.windows[visualIndex]
    }

    /// Returns normalized rect [x, y, w, h] in [0, 1] top-left UV coordinates for a visual slot.
    static func normalizedWindowRect(
        visualIndex: Int,
        option: ExportSizeOption = .standard,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode = .verticalTri
    ) -> CGRect {
        let g = geometry(for: option, frameStyle: frameStyle, layoutMode: layoutMode)
        guard visualIndex >= 0 && visualIndex < g.windows.count else {
            return .zero
        }
        let r = g.windows[visualIndex]
        let cw = CGFloat(max(1, g.width))
        let ch = CGFloat(max(1, g.height))
        return CGRect(
            x: r.origin.x / cw,
            y: r.origin.y / ch,
            width: r.size.width / cw,
            height: r.size.height / ch
        )
    }

    /// Returns normalized rect [x, y, w, h] in [0, 1] top-left UV coordinates for a physical lens slot.
    /// Returns `.zero` when the lens slot is unused in the current layout (e.g. `.ultraWide` in `dualFrontBack`).
    static func normalizedWindowRect(
        for slot: LensSlot,
        option: ExportSizeOption = .standard,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode = .verticalTri,
        reversedSlotOrder: Bool = false
    ) -> CGRect {
        guard let vIdx = slot.visualIndex(layoutMode: layoutMode, reversedSlotOrder: reversedSlotOrder) else {
            return .zero
        }
        return normalizedWindowRect(
            visualIndex: vIdx,
            option: option,
            frameStyle: frameStyle,
            layoutMode: layoutMode
        )
    }
}
