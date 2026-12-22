import SwiftUI
import ImageIO
import UIKit

/// Darkroom developing ritual (~1.2s) followed by a vintage film contact sheet revealing
/// the entire blind-shot film roll at once, with batch Photos export and single-frame lightbox.
struct FilmRollDevelopSheet: View {
    @ObservedObject var rollManager: FilmRollManager
    let darkroomStore: DarkroomArchiveStore
    let onRollCompleted: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var isDeveloping = true
    @State private var developProgress: CGFloat = 0.0
    @State private var developStageText = "药液显影中..."
    @State private var pulseSafelight = false
    @State private var reelSpinAngle: Double = 0.0

    @State private var exposures: [FilmRollExposure] = []
    @State private var rollCapacity: Int = 12
    @State private var thumbnails: [UUID: UIImage] = [:]
    @State private var selectedExposure: FilmRollExposure? = nil

    @State private var isSavingAll = false
    @State private var savedCount = 0
    @State private var didFinishBatchSave = false
    @State private var sheetToast: String? = nil

    private let filmAmber = Color(red: 0.88, green: 0.58, blue: 0.28)
    private let darkroomCrimson = Color(red: 0.78, green: 0.16, blue: 0.12)
    private let bgDark = Color(red: 0.035, green: 0.035, blue: 0.04)

    private let impactHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let notifyHaptic = UINotificationFeedbackGenerator()

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            if isDeveloping {
                darkroomRitualView
                    .transition(.opacity)
            } else {
                contactSheetView
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }

            if let toast = sheetToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .background(Color.black.opacity(0.45), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(filmAmber.opacity(0.45), lineWidth: 0.9)
                        )
                        .padding(.bottom, 86)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(isSavingAll)
        .onAppear {
            impactHaptic.prepare()
            notifyHaptic.prepare()
            prepareContactSheetData()
            runDevelopingRitual()
        }
        .sheet(item: $selectedExposure) { exposure in
            RollFrameLightboxView(
                exposure: exposure,
                rollManager: rollManager
            )
        }
    }

    // MARK: - Phase 1: ~1.2s Darkroom Safelight Developing Ritual

    private var darkroomRitualView: some View {
        ZStack {
            RadialGradient(
                colors: [
                    darkroomCrimson.opacity(pulseSafelight ? 0.34 : 0.16),
                    filmAmber.opacity(0.08),
                    Color.clear
                ],
                center: .center,
                startRadius: 20,
                endRadius: 280
            )
            .ignoresSafeArea()

            VStack(spacing: 24) {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.08), lineWidth: 3)
                        .frame(width: 96, height: 96)

                    Circle()
                        .trim(from: 0, to: developProgress)
                        .stroke(
                            LinearGradient(
                                colors: [darkroomCrimson, filmAmber],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                        )
                        .frame(width: 96, height: 96)
                        .rotationEffect(.degrees(-90))

                    Image(systemName: "film.circle.fill")
                        .font(.system(size: 40, weight: .light))
                        .foregroundColor(filmAmber)
                        .rotationEffect(.degrees(reelSpinAngle))
                }

                VStack(spacing: 8) {
                    Text("暗房显影中...")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(.white)

                    Text(developStageText)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundColor(filmAmber.opacity(0.90))

                    Text("共 \(exposures.count) 张潜影 · 即将揭晓接触印相表")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.48))
                        .padding(.top, 2)
                }
            }
        }
    }

    // MARK: - Phase 2: Vintage Film Contact Sheet

    private var contactSheetView: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(isSavingAll)

                Spacer()

                VStack(spacing: 2) {
                    Text("暗房接触印相表")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                    Text("TRISHOT ROLL · \(exposures.count) / \(rollCapacity) EXP")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(filmAmber)
                }

                Spacer()

                Color.clear.frame(width: 34, height: 34)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            // Film sprocket decorative rail
            sprocketRail
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            // Contact Sheet Grid
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 14) {
                    ForEach(exposures) { exposure in
                        Button {
                            selectedExposure = exposure
                        } label: {
                            contactSheetTile(for: exposure)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }

            // Bottom Batch Action Bar
            VStack(spacing: 10) {
                Divider().overlay(Color.white.opacity(0.10))

                if didFinishBatchSave {
                    Button {
                        rollManager.ejectAndClearRoll()
                        onRollCompleted("胶卷已冲洗完毕并清空暗盒")
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15, weight: .bold))
                            Text("完成并清空暗盒")
                                .font(.system(size: 14.5, weight: .bold))
                        }
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color(red: 0.42, green: 0.85, blue: 0.56), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 10) {
                        Button {
                            rollManager.ejectAndClearRoll()
                            onRollCompleted("已退出盲拍并清空暗盒")
                            dismiss()
                        } label: {
                            Text("清空暗盒")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white.opacity(0.76))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .background(Color.white.opacity(0.09), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingAll)

                        Button {
                            saveAllExposuresToPhotos()
                        } label: {
                            HStack(spacing: 7) {
                                if isSavingAll {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                        .tint(.black)
                                    Text("正在保存 \(savedCount)/\(exposures.count)...")
                                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                                } else {
                                    Image(systemName: "square.and.arrow.down.on.square.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                    Text("全部保存到相册 (\(exposures.count) 张)")
                                        .font(.system(size: 14, weight: .bold))
                                }
                            }
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(filmAmber, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingAll || exposures.isEmpty)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            .background(Color(red: 0.05, green: 0.05, blue: 0.056))
        }
    }

    private var sprocketRail: some View {
        HStack(spacing: 8) {
            ForEach(0..<14, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.white.opacity(0.14))
                    .frame(maxWidth: .infinity)
                    .frame(height: 6)
            }
        }
    }

    private func contactSheetTile(for exposure: FilmRollExposure) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("▸ \(exposure.frameCode)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(filmAmber)
                Spacer()
                Text(exposure.filmDisplayLabel)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(.white.opacity(0.50))
                    .lineLimit(1)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))

                if let thumb = thumbnails[exposure.id] {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .aspectRatio(0.75, contentMode: .fill)
                        .clipped()
                } else {
                    ProgressView()
                        .tint(filmAmber)
                        .frame(height: 120)
                }
            }
            .aspectRatio(0.75, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
            )
        }
        .padding(6)
        .background(Color(red: 0.085, green: 0.085, blue: 0.095), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.7)
        )
    }

    // MARK: - Ritual & Batch Save Logic

    private func prepareContactSheetData() {
        let roll = rollManager.activeRoll
        let list = roll?.exposures ?? []
        exposures = list
        rollCapacity = roll?.capacity ?? 12

        let managerRef = rollManager
        DispatchQueue.global(qos: .userInitiated).async {
            var loaded: [UUID: UIImage] = [:]
            for exp in list {
                let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                    .appendingPathComponent("TriShotFilmRoll", isDirectory: true)
                    .appendingPathComponent(exp.fileName)
                if let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 360
                    ]
                    if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                        loaded[exp.id] = UIImage(cgImage: cg)
                    }
                }
            }
            Task { @MainActor in
                _ = managerRef
                self.thumbnails = loaded
            }
        }
    }

    private func runDevelopingRitual() {
        withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
            pulseSafelight = true
        }
        withAnimation(.linear(duration: 1.25)) {
            developProgress = 1.0
            reelSpinAngle = 360.0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            developStageText = "定影水洗中..."
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.88) {
            developStageText = "正在生成接触印相表..."
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.22) {
            impactHaptic.impactOccurred()
            archiveDevelopedRollToDarkroom()
            withAnimation(.easeInOut(duration: 0.35)) {
                isDeveloping = false
            }
        }
    }

    private func archiveDevelopedRollToDarkroom() {
        for exp in exposures {
            guard let jpegData = rollManager.loadJPEGData(for: exp) else { continue }
            let origData = rollManager.loadOriginalJPEGData(for: exp)
            darkroomStore.archivePhotoAsync(
                id: exp.id,
                createdAt: exp.capturedAt,
                isLivePhoto: false,
                jpegData: jpegData,
                originalJPEGData: origData,
                liveVideoSourceURL: nil,
                filmLabel: exp.filmDisplayLabel,
                filmStockBadge: exp.filmStockBadge,
                frameStyle: exp.frameStyle,
                layoutMode: exp.layoutMode,
                pixelWidth: exp.pixelWidth,
                pixelHeight: exp.pixelHeight,
                cityName: exp.cityName,
                syncDeltaMs: exp.syncDeltaMs ?? 0,
                location: exp.location
            )
        }
    }

    private func saveAllExposuresToPhotos() {
        guard !isSavingAll, !exposures.isEmpty else { return }
        isSavingAll = true
        savedCount = 0

        let itemsToSave = exposures
        saveNext(at: 0, in: itemsToSave, failedCount: 0)
    }

    private func saveNext(at index: Int, in list: [FilmRollExposure], failedCount: Int) {
        if index >= list.count {
            isSavingAll = false
            if failedCount == 0 {
                didFinishBatchSave = true
                notifyHaptic.notificationOccurred(.success)
                rollManager.ejectAndClearRoll()
                onRollCompleted("整卷 \(list.count) 张作品已全部保存到相册，暗盒已清空")
                showSheetToast("已全部保存 \(list.count) 张到相册 · 暗盒已清空")
            } else {
                notifyHaptic.notificationOccurred(.warning)
                showSheetToast("已保存 \(list.count - failedCount)/\(list.count) 张（请检查相册权限）")
            }
            return
        }

        let exposure = list[index]
        guard let jpegData = rollManager.loadJPEGData(for: exposure) else {
            saveNext(at: index + 1, in: list, failedCount: failedCount + 1)
            return
        }

        PhotoLibraryService.saveJPEG(
            jpegData,
            creationDate: exposure.capturedAt,
            location: exposure.location
        ) { result in
            switch result {
            case .success:
                self.savedCount = index + 1
                self.saveNext(at: index + 1, in: list, failedCount: failedCount)
            case .failure:
                self.saveNext(at: index + 1, in: list, failedCount: failedCount + 1)
            }
        }
    }

    private func showSheetToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            sheetToast = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            withAnimation(.easeOut(duration: 0.25)) {
                sheetToast = nil
            }
        }
    }
}

/// Full-screen single-frame viewer & share sheet launched when tapping a tile in the contact sheet.
private struct RollFrameLightboxView: View {
    let exposure: FilmRollExposure
    let rollManager: FilmRollManager

    @Environment(\.dismiss) private var dismiss
    @State private var fullImage: UIImage?
    @State private var jpegData: Data?
    @State private var showShare = false
    @State private var zoomScale: CGFloat = 1.0

    private let filmAmber = Color(red: 0.88, green: 0.58, blue: 0.28)

    private var timeLabel: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        return fmt.string(from: exposure.capturedAt)
    }

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.035, blue: 0.04).ignoresSafeArea()

            VStack(spacing: 14) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    VStack(spacing: 2) {
                        Text("第 \(exposure.frameIndex) 帧 · \(exposure.frameCode)")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(.white)
                        Text("\(exposure.filmStockBadge) · \(exposure.layoutMode.shortTitle) · \(timeLabel)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(filmAmber)
                    }

                    Spacer()

                    Button {
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.black)
                            .frame(width: 34, height: 34)
                            .background(filmAmber, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(fullImage == nil)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)

                ZStack(alignment: .topTrailing) {
                    if let img = fullImage {
                        ZoomablePhotoView(
                            image: img,
                            onZoomScaleChanged: { scale in
                                zoomScale = scale
                            }
                        )
                        .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
                    } else {
                        ProgressView()
                            .tint(filmAmber)
                    }

                    if zoomScale > 1.04 {
                        Text(String(format: "%.1f× · 双击复原", zoomScale))
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(Color.black.opacity(0.65), in: Capsule())
                            .padding(10)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Text("\(exposure.pixelWidth) × \(exposure.pixelHeight) · \(exposure.frameStyle.shortTitle)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.68))
                    .padding(.bottom, 16)
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(zoomScale > 1.02)
        .onAppear {
            jpegData = rollManager.loadJPEGData(for: exposure)
            if let jpegData {
                fullImage = UIImage(data: jpegData)
            }
        }
        .sheet(isPresented: $showShare) {
            if let jpegData {
                ShareSheet(items: [jpegData])
            } else if let fullImage {
                ShareSheet(items: [fullImage])
            }
        }
    }
}
