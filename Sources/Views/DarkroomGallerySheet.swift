import SwiftUI
import AVFoundation
import UIKit

private enum DarkroomFilter: Equatable, Hashable {
    case all
    case livePhoto
    case video
    case film(String)

    var title: String {
        switch self {
        case .all: return "全部"
        case .livePhoto: return "实况"
        case .video: return "视频"
        case .film(let name): return name
        }
    }
}

private struct DarkroomDateSection: Identifiable {
    let id: String
    let title: String
    let records: [DarkroomRecord]
}

/// Built-in minimalist film darkroom portfolio displaying all locally archived
/// photos, Live Photos, videos, edited renders, and developed blind-roll frames.
struct DarkroomGallerySheet: View {
    @ObservedObject var archiveStore: DarkroomArchiveStore

    @Environment(\.dismiss) private var dismiss

    @State private var activeFilter: DarkroomFilter = .all
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var detailRecord: DarkroomRecord? = nil

    @State private var isBatchSaving = false
    @State private var batchSavedCount = 0
    @State private var batchTotalCount = 0
    @State private var showBatchDeleteConfirm = false
    @State private var showBatchShareSheet = false
    @State private var batchShareItems: [Any] = []

    @State private var toastMessage: String? = nil
    @State private var toastWorkItem: DispatchWorkItem? = nil

    private let filmAmber = Color(red: 0.88, green: 0.58, blue: 0.28)
    private let recordRed = Color(red: 0.94, green: 0.26, blue: 0.25)
    private let bgDark = Color(red: 0.035, green: 0.035, blue: 0.04)

    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let notifyHaptic = UINotificationFeedbackGenerator()

    private let columns = [
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7)
    ]

    private var availableFilters: [DarkroomFilter] {
        var result: [DarkroomFilter] = [.all]
        var seenFilms: Set<String> = []
        var filmOrder: [String] = []
        var hasLive = false
        var hasVideo = false

        for rec in archiveStore.records {
            if rec.mediaType == .livePhoto { hasLive = true }
            if rec.mediaType == .video { hasVideo = true }
            if !rec.filmLabel.isEmpty && !seenFilms.contains(rec.filmLabel) {
                seenFilms.insert(rec.filmLabel)
                filmOrder.append(rec.filmLabel)
            }
        }

        for film in filmOrder {
            result.append(.film(film))
        }
        if hasLive {
            result.append(.livePhoto)
        }
        if hasVideo {
            result.append(.video)
        }
        return result
    }

    private var filteredRecords: [DarkroomRecord] {
        switch activeFilter {
        case .all:
            return archiveStore.records
        case .livePhoto:
            return archiveStore.records.filter { $0.mediaType == .livePhoto }
        case .video:
            return archiveStore.records.filter { $0.mediaType == .video }
        case .film(let name):
            return archiveStore.records.filter { $0.filmLabel == name }
        }
    }

    private var dateSections: [DarkroomDateSection] {
        let cal = Calendar.current
        let nowYear = cal.component(.year, from: Date())
        let dayKeyFmt = DateFormatter()
        dayKeyFmt.locale = Locale(identifier: "en_US_POSIX")
        dayKeyFmt.dateFormat = "yyyy-MM-dd"

        let sameYearFmt = DateFormatter()
        sameYearFmt.locale = Locale(identifier: "zh_CN")
        sameYearFmt.dateFormat = "M月d日"

        let otherYearFmt = DateFormatter()
        otherYearFmt.locale = Locale(identifier: "zh_CN")
        otherYearFmt.dateFormat = "yyyy年M月d日"

        var groupedOrder: [String] = []
        var groupedTitle: [String: String] = [:]
        var groupedItems: [String: [DarkroomRecord]] = [:]

        for rec in filteredRecords {
            let key = dayKeyFmt.string(from: rec.createdAt)
            if groupedItems[key] == nil {
                groupedOrder.append(key)
                if cal.isDateInToday(rec.createdAt) {
                    groupedTitle[key] = "今天"
                } else if cal.isDateInYesterday(rec.createdAt) {
                    groupedTitle[key] = "昨天"
                } else if cal.component(.year, from: rec.createdAt) == nowYear {
                    groupedTitle[key] = sameYearFmt.string(from: rec.createdAt)
                } else {
                    groupedTitle[key] = otherYearFmt.string(from: rec.createdAt)
                }
            }
            groupedItems[key, default: []].append(rec)
        }

        return groupedOrder.map { key in
            DarkroomDateSection(
                id: key,
                title: groupedTitle[key] ?? key,
                records: groupedItems[key] ?? []
            )
        }
    }

    var body: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                if !archiveStore.records.isEmpty {
                    filterBar
                        .padding(.bottom, 10)
                }

                if filteredRecords.isEmpty {
                    emptyStateView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(dateSections) { section in
                                VStack(alignment: .leading, spacing: 9) {
                                    HStack {
                                        Text(section.title)
                                            .font(.system(size: 13.5, weight: .bold))
                                            .foregroundColor(.white.opacity(0.88))
                                        Spacer()
                                        Text("\(section.records.count) 件")
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundColor(.white.opacity(0.42))
                                    }
                                    .padding(.horizontal, 2)

                                    LazyVGrid(columns: columns, spacing: 7) {
                                        ForEach(section.records) { record in
                                            DarkroomGridTile(
                                                record: record,
                                                archiveStore: archiveStore,
                                                isSelecting: isSelecting,
                                                isSelected: selectedIDs.contains(record.id),
                                                filmAmber: filmAmber,
                                                recordRed: recordRed
                                            )
                                            .onTapGesture {
                                                handleTileTap(record)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                        .padding(.bottom, isSelecting ? 24 : 28)
                    }
                }

                if isSelecting {
                    batchSelectionBar
                }
            }

            if let toast = toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .background(Color.black.opacity(0.48), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(filmAmber.opacity(0.48), lineWidth: 0.9)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
                        .padding(.bottom, isSelecting ? 94 : 28)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            lightHaptic.prepare()
            selectionHaptic.prepare()
            notifyHaptic.prepare()
        }
        .onDisappear {
            toastWorkItem?.cancel()
        }
        .onChange(of: archiveStore.records) { _ in
            // If active film filter has no records left, reset smoothly to .all
            if activeFilter != .all && filteredRecords.isEmpty {
                activeFilter = .all
            }
            let validIDs = Set(archiveStore.records.map(\.id))
            selectedIDs = selectedIDs.intersection(validIDs)
        }
        .sheet(item: $detailRecord) { record in
            DarkroomRecordDetailSheet(
                record: record,
                archiveStore: archiveStore,
                onDeleted: { deletedID in
                    archiveStore.deleteRecords(ids: [deletedID])
                    showToast("已从暗房移除该作品")
                }
            )
        }
        .sheet(isPresented: $showBatchShareSheet) {
            ShareSheet(items: batchShareItems)
        }
        .alert("删除选中的 \(selectedIDs.count) 件作品？", isPresented: $showBatchDeleteConfirm) {
            Button("删除", role: .destructive) {
                let ids = selectedIDs
                archiveStore.deleteRecords(ids: ids)
                selectedIDs.removeAll()
                isSelecting = false
                notifyHaptic.notificationOccurred(.success)
                showToast("已删除 \(ids.count) 件暗房作品")
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("仅从应用内暗房作品集移除，不会删除已存入系统相册的照片或视频。")
        }
    }

    // MARK: - Header & Filter Strip

    private var headerBar: some View {
        HStack {
            if isSelecting {
                Button {
                    lightHaptic.impactOccurred()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSelecting = false
                        selectedIDs.removeAll()
                    }
                } label: {
                    Text("取消")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.86))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBatchSaving)
            } else {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
            }

            Spacer()

            VStack(spacing: 2) {
                Text(isSelecting ? "已选 \(selectedIDs.count) 项" : "胶片暗房")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(.white)
                Text("DARKROOM · \(filteredRecords.count) WORKS")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(filmAmber)
            }

            Spacer()

            if isSelecting {
                let allSelected = !filteredRecords.isEmpty && filteredRecords.allSatisfy { selectedIDs.contains($0.id) }
                Button {
                    selectionHaptic.selectionChanged()
                    if allSelected {
                        selectedIDs.removeAll()
                    } else {
                        selectedIDs = Set(filteredRecords.map(\.id))
                    }
                } label: {
                    Text(allSelected ? "全不选" : "全选")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(filmAmber)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(filmAmber.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBatchSaving)
            } else {
                Button {
                    guard !filteredRecords.isEmpty else { return }
                    lightHaptic.impactOccurred()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSelecting = true
                        selectedIDs.removeAll()
                    }
                } label: {
                    Text("选择")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(filteredRecords.isEmpty ? .white.opacity(0.30) : .white.opacity(0.90))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(filteredRecords.isEmpty ? 0.04 : 0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(filteredRecords.isEmpty)
            }
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(availableFilters, id: \.self) { filter in
                    let isActive = (activeFilter == filter)
                    Button {
                        selectionHaptic.selectionChanged()
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            activeFilter = filter
                        }
                    } label: {
                        Text(filter.title)
                            .font(.system(size: 12, weight: isActive ? .bold : .medium))
                            .foregroundColor(isActive ? .black : .white.opacity(0.75))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                isActive ? filmAmber : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isActive ? filmAmber : Color.white.opacity(0.10),
                                    lineWidth: 0.8
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.stack")
                .font(.system(size: 38, weight: .light))
                .foregroundColor(filmAmber.opacity(0.85))
            Text("暗房暂无作品")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white.opacity(0.90))
            Text("拍摄照片、实况、三格视频或冲洗胶卷后，作品将自动归档到这里，并支持随时对比原色。")
                .font(.system(size: 12.5))
                .foregroundColor(.white.opacity(0.52))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
    }

    // MARK: - Multi-Select Bottom Action Bar

    private var batchSelectionBar: some View {
        let count = selectedIDs.count
        let disabled = (count == 0 || isBatchSaving)

        return VStack(spacing: 0) {
            Divider().overlay(Color.white.opacity(0.12))

            HStack(spacing: 10) {
                Button {
                    performBatchSaveToPhotos()
                } label: {
                    HStack(spacing: 5) {
                        if isBatchSaving {
                            ProgressView()
                                .scaleEffect(0.75)
                                .tint(.black)
                            Text("存入 \(batchSavedCount)/\(batchTotalCount)")
                                .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        } else {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("批量存入相册")
                                .font(.system(size: 12.5, weight: .bold))
                        }
                    }
                    .foregroundColor(disabled ? .white.opacity(0.36) : .black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(
                        disabled ? Color.white.opacity(0.08) : filmAmber,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(disabled)

                Button {
                    prepareBatchShare()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("分享")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundColor(disabled ? .white.opacity(0.32) : .white.opacity(0.92))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(disabled ? 0.05 : 0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(disabled)

                Button {
                    showBatchDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(disabled ? .white.opacity(0.30) : recordRed)
                        .frame(width: 42, height: 40)
                        .background(
                            disabled ? Color.white.opacity(0.05) : recordRed.opacity(0.16),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(disabled)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(red: 0.055, green: 0.055, blue: 0.062))
        }
    }

    // MARK: - Actions

    private func handleTileTap(_ record: DarkroomRecord) {
        if isSelecting {
            selectionHaptic.selectionChanged()
            if selectedIDs.contains(record.id) {
                selectedIDs.remove(record.id)
            } else {
                selectedIDs.insert(record.id)
            }
        } else {
            lightHaptic.impactOccurred()
            detailRecord = record
        }
    }

    private func prepareBatchShare() {
        let chosen = archiveStore.records.filter { selectedIDs.contains($0.id) }
        var urls: [Any] = []
        for rec in chosen {
            let url = archiveStore.mediaURL(for: rec)
            if FileManager.default.fileExists(atPath: url.path) {
                urls.append(url)
            }
        }
        guard !urls.isEmpty else {
            showToast("所选作品文件不可用")
            return
        }
        batchShareItems = urls
        showBatchShareSheet = true
    }

    private func performBatchSaveToPhotos() {
        let chosen = archiveStore.records.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty, !isBatchSaving else { return }
        isBatchSaving = true
        batchSavedCount = 0
        batchTotalCount = chosen.count
        saveBatchRecord(at: 0, in: chosen, failed: 0)
    }

    private func saveBatchRecord(at index: Int, in list: [DarkroomRecord], failed: Int) {
        if index >= list.count {
            isBatchSaving = false
            let okCount = list.count - failed
            if failed == 0 {
                notifyHaptic.notificationOccurred(.success)
                showToast("已将 \(okCount) 件作品存入系统相册")
                isSelecting = false
                selectedIDs.removeAll()
            } else {
                notifyHaptic.notificationOccurred(.warning)
                showToast("已存入 \(okCount)/\(list.count) 件（请检查相册权限）")
            }
            return
        }

        let rec = list[index]
        let mediaURL = archiveStore.mediaURL(for: rec)

        switch rec.mediaType {
        case .video:
            PhotoLibraryService.saveVideo(
                at: mediaURL,
                creationDate: rec.createdAt,
                location: rec.location
            ) { result in
                let isOK = (try? result.get()) != nil
                if isOK { self.batchSavedCount += 1 }
                self.saveBatchRecord(at: index + 1, in: list, failed: failed + (isOK ? 0 : 1))
            }

        case .livePhoto:
            if let jpegData = try? Data(contentsOf: mediaURL),
               let liveURL = archiveStore.liveVideoURL(for: rec) {
                PhotoLibraryService.saveLivePhoto(
                    jpegData: jpegData,
                    videoURL: liveURL,
                    creationDate: rec.createdAt,
                    location: rec.location,
                    keepVideoForPreview: true
                ) { result in
                    let isOK = (try? result.get()) != nil
                    if isOK { self.batchSavedCount += 1 }
                    self.saveBatchRecord(at: index + 1, in: list, failed: failed + (isOK ? 0 : 1))
                }
            } else if let jpegData = try? Data(contentsOf: mediaURL) {
                PhotoLibraryService.saveJPEG(
                    jpegData,
                    creationDate: rec.createdAt,
                    location: rec.location
                ) { result in
                    let isOK = (try? result.get()) != nil
                    if isOK { self.batchSavedCount += 1 }
                    self.saveBatchRecord(at: index + 1, in: list, failed: failed + (isOK ? 0 : 1))
                }
            } else {
                saveBatchRecord(at: index + 1, in: list, failed: failed + 1)
            }

        case .photo:
            if let jpegData = try? Data(contentsOf: mediaURL) {
                PhotoLibraryService.saveJPEG(
                    jpegData,
                    creationDate: rec.createdAt,
                    location: rec.location
                ) { result in
                    let isOK = (try? result.get()) != nil
                    if isOK { self.batchSavedCount += 1 }
                    self.saveBatchRecord(at: index + 1, in: list, failed: failed + (isOK ? 0 : 1))
                }
            } else {
                saveBatchRecord(at: index + 1, in: list, failed: failed + 1)
            }
        }
    }

    private func showToast(_ text: String) {
        toastWorkItem?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = text
        }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) {
                toastMessage = nil
            }
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }
}

// MARK: - Grid Tile

private struct DarkroomGridTile: View {
    let record: DarkroomRecord
    let archiveStore: DarkroomArchiveStore
    let isSelecting: Bool
    let isSelected: Bool
    let filmAmber: Color
    let recordRed: Color

    @State private var thumbImage: UIImage? = nil

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.06))

            if let thumbImage {
                Image(uiImage: thumbImage)
                    .resizable()
                    .scaledToFill()
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .aspectRatio(0.76, contentMode: .fill)
                    .clipped()
            } else {
                Image(systemName: record.mediaType == .video ? "video" : "photo")
                    .font(.system(size: 16, weight: .light))
                    .foregroundColor(.white.opacity(0.24))
            }

            // Bottom subtle dark gradient for legibility
            VStack {
                Spacer()
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.72)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 36)
            }

            // Overlays: badges & selection circle
            VStack {
                HStack {
                    if record.mediaType == .livePhoto {
                        HStack(spacing: 2.5) {
                            Image(systemName: "livephoto")
                                .font(.system(size: 8, weight: .bold))
                            Text("LIVE")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2.5)
                        .background(filmAmber, in: Capsule())
                    } else if record.mediaType == .video {
                        HStack(spacing: 3) {
                            Image(systemName: "video.fill")
                                .font(.system(size: 7.5, weight: .bold))
                            Text(record.formattedDuration ?? "视频")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2.5)
                        .background(recordRed.opacity(0.92), in: Capsule())
                    }

                    Spacer()

                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(isSelected ? filmAmber : .white.opacity(0.78))
                            .background(Color.black.opacity(0.45), in: Circle())
                    }
                }
                .padding(5)

                Spacer()

                HStack(spacing: 4) {
                    Text(record.filmLabel)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer()
                    if record.hasOriginalComparison {
                        Image(systemName: "circle.lefthalf.filled")
                            .font(.system(size: 8.5))
                            .foregroundColor(filmAmber.opacity(0.90))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
            }
        }
        .aspectRatio(0.76, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isSelected ? filmAmber : Color.white.opacity(0.12),
                    lineWidth: isSelected ? 2.0 : 0.8
                )
        )
        .onAppear {
            if thumbImage == nil {
                thumbImage = archiveStore.cachedThumbnail(for: record)
            }
        }
    }
}

// MARK: - Darkroom Record Detail Sheet (Original Comparison / Live Photo / Video + GIF)

private struct DarkroomInlinePlayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.backgroundColor = .clear
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

private struct DarkroomRecordDetailSheet: View {
    let record: DarkroomRecord
    let archiveStore: DarkroomArchiveStore
    let onDeleted: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var fullImage: UIImage? = nil
    @State private var originalImage: UIImage? = nil
    @State private var isHoldingOriginal = false
    @State private var isLockedOriginal = false
    @State private var zoomScale: CGFloat = 1.0

    // Video / Live Photo player
    @State private var player: AVPlayer? = nil
    @State private var endObserver: NSObjectProtocol? = nil
    @State private var isVideoPlaying = true
    @State private var isVideoMuted = false
    @State private var isPlayingLiveMotion = false
    @State private var isPressingLive = false
    @State private var liveHoldWorkItem: DispatchWorkItem? = nil

    // GIF Export state (Video)
    @State private var isExportingGIF = false
    @State private var exportedGIFURL: URL? = nil
    @State private var exportedGIFSizeText: String? = nil

    // Share / Save / Delete
    @State private var showShareSheet = false
    @State private var shareItems: [Any] = []
    @State private var showDeleteConfirm = false
    @State private var detailToast: String? = nil
    @State private var toastWorkItem: DispatchWorkItem? = nil

    private let filmAmber = Color(red: 0.88, green: 0.58, blue: 0.28)
    private let recordRed = Color(red: 0.94, green: 0.26, blue: 0.25)
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let notifyHaptic = UINotificationFeedbackGenerator()

    private var showingOriginal: Bool {
        (isHoldingOriginal || isLockedOriginal) && originalImage != nil
    }

    private var formattedDateTime: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "M月d日 HH:mm:ss"
        return fmt.string(from: record.createdAt)
    }

    private var canPlayLive: Bool {
        record.mediaType == .livePhoto && archiveStore.liveVideoURL(for: record) != nil && !showingOriginal
    }

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.035, blue: 0.04).ignoresSafeArea()

            VStack(spacing: 12) {
                detailHeader
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                mediaStage
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                metadataAndActionsPanel
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
            }

            if let toast = detailToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .background(Color.black.opacity(0.48), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(filmAmber.opacity(0.48), lineWidth: 0.9)
                        )
                        .padding(.bottom, 128)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(zoomScale > 1.02)
        .onAppear {
            lightHaptic.prepare()
            notifyHaptic.prepare()
            loadMedia()
            setupPlayerIfNeeded()
        }
        .onDisappear {
            toastWorkItem?.cancel()
            teardownPlayer()
            if let gifURL = exportedGIFURL {
                try? FileManager.default.removeItem(at: gifURL)
            }
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: shareItems)
        }
        .alert("删除该暗房作品？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                onDeleted(record.id)
                dismiss()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("仅从应用内暗房作品集移除，不会删除已保存到系统相册的文件。")
        }
    }

    private var detailHeader: some View {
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
                Text("\(record.filmLabel) · \(record.layoutMode.shortTitle)")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(formattedDateTime)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(filmAmber)
            }

            Spacer()

            Button {
                showDeleteConfirm = true
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(recordRed.opacity(0.92))
                    .frame(width: 34, height: 34)
                    .background(recordRed.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var mediaStage: some View {
        if record.mediaType == .video, let activePlayer = player {
            ZStack {
                if let poster = fullImage {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFit()
                        .opacity(0.01)
                }

                DarkroomInlinePlayerView(player: activePlayer)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        toggleVideoPlayback()
                    }

                if !isVideoPlaying {
                    Image(systemName: "play.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(18)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .allowsHitTesting(false)
                }

                VStack {
                    HStack {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(recordRed)
                                .frame(width: 6.5, height: 6.5)
                            Text("VIDEO · \(record.formattedDuration ?? "0:01")")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(10)
                        Spacer()
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            isVideoMuted.toggle()
                            activePlayer.isMuted = isVideoMuted
                        } label: {
                            Image(systemName: isVideoMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.black.opacity(0.62), in: Circle())
                                .overlay(
                                    Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                                )
                        }
                        .buttonStyle(.plain)
                        .padding(12)
                    }
                }
            }
        } else {
            ZStack(alignment: .topLeading) {
                if let displayImg = showingOriginal ? originalImage : fullImage {
                    ZoomablePhotoView(
                        image: displayImg,
                        livePlayer: canPlayLive ? player : nil,
                        isPlayingLiveMotion: isPlayingLiveMotion,
                        canPlayLive: canPlayLive,
                        onLiveHoldChanged: { pressing in
                            if pressing {
                                if canPlayLive && !isPlayingLiveMotion {
                                    startLiveMotionPlayback()
                                }
                            } else if isPlayingLiveMotion {
                                stopLiveMotionPlayback()
                            }
                        },
                        onZoomScaleChanged: { scale in
                            zoomScale = scale
                        }
                    )
                    .shadow(color: .black.opacity(0.6), radius: 18, y: 8)
                } else {
                    ProgressView()
                        .tint(filmAmber)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Top status badges (left: 原色对比 / LIVE, right: zoom ratio pill)
                HStack(spacing: 6) {
                    if showingOriginal {
                        HStack(spacing: 4) {
                            Image(systemName: "circle.lefthalf.filled")
                                .font(.system(size: 10.5, weight: .bold))
                            Text("原色对比")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Color.white, in: Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    } else if record.mediaType == .livePhoto {
                        HStack(spacing: 4) {
                            Image(systemName: "livephoto")
                                .font(.system(size: 11, weight: .bold))
                            Text(isPlayingLiveMotion ? "LIVE 播放中" : "LIVE · 长按播放")
                                .font(.system(size: 10.5, weight: .bold))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(filmAmber, in: Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    }

                    Spacer()

                    if zoomScale > 1.04 {
                        Text(String(format: "%.1f× · 双击复原", zoomScale))
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(Color.black.opacity(0.66), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(filmAmber.opacity(0.42), lineWidth: 0.7)
                            )
                            .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    }
                }
                .padding(10)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var metadataAndActionsPanel: some View {
        VStack(spacing: 10) {
            // Original vs Film Comparison Bar (for photos & Live Photo covers)
            if originalImage != nil && record.mediaType != .video {
                HStack(spacing: 8) {
                    // Press-and-hold instant A/B compare button
                    HStack(spacing: 6) {
                        Image(systemName: showingOriginal ? "eye.fill" : "circle.lefthalf.filled")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(showingOriginal ? "正在查看原色（松开恢复胶片）" : "按住对比原色")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundColor(showingOriginal ? .black : .white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9.5)
                    .background(
                        showingOriginal ? Color.white : Color.white.opacity(0.11),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            showingOriginal ? Color.white : filmAmber.opacity(0.42),
                            lineWidth: 0.9
                        )
                    )
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !isHoldingOriginal {
                                    lightHaptic.impactOccurred()
                                    isHoldingOriginal = true
                                    if isPlayingLiveMotion { stopLiveMotionPlayback() }
                                }
                            }
                            .onEnded { _ in
                                isHoldingOriginal = false
                            }
                    )

                    // Quick click toggle for hands-free comparison
                    Button {
                        lightHaptic.impactOccurred()
                        isLockedOriginal.toggle()
                        if isLockedOriginal && isPlayingLiveMotion {
                            stopLiveMotionPlayback()
                        }
                    } label: {
                        Text(isLockedOriginal ? "看胶片" : "切原色")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(isLockedOriginal ? .black : filmAmber)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9.5)
                            .background(
                                isLockedOriginal ? filmAmber : filmAmber.opacity(0.15),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(filmAmber.opacity(0.45), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Video-only GIF conversion controls
            if record.mediaType == .video {
                if let gifURL = exportedGIFURL {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundColor(Color(red: 0.42, green: 0.86, blue: 0.56))
                            Text("GIF 已就绪\(exportedGIFSizeText.map { " · \($0)" } ?? "")")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.90))
                        }
                        Spacer()
                        Button {
                            saveGIFToPhotos(gifURL)
                        } label: {
                            Text("存相册")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(filmAmber, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            shareItems = [gifURL]
                            showShareSheet = true
                        } label: {
                            Text("分享 GIF")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(filmAmber.opacity(0.36), lineWidth: 0.8)
                    )
                } else {
                    Button {
                        exportVideoToGIF()
                    } label: {
                        HStack(spacing: 6) {
                            if isExportingGIF {
                                ProgressView()
                                    .scaleEffect(0.78)
                                    .tint(.black)
                                Text("正在生成循环动图...")
                                    .font(.system(size: 12.5, weight: .bold))
                            } else {
                                Image(systemName: "repeat.circle.fill")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("转为循环动图（GIF）")
                                    .font(.system(size: 12.5, weight: .bold))
                            }
                        }
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(filmAmber.opacity(isExportingGIF ? 0.72 : 1.0), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isExportingGIF)
                }
            }

            // Shooting Parameters Capsule Strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    metaBadge(record.filmStockBadge, highlighted: true)
                    metaBadge(record.frameStyle.shortTitle)
                    metaBadge(record.resolutionText)
                    if let city = record.cityName, !city.isEmpty {
                        metaBadge(city)
                    }
                    if record.syncDeltaMs > 0.1 {
                        metaBadge("Δ\(Int(record.syncDeltaMs.rounded()))ms")
                    }
                }
            }

            // Primary Save + Share Row
            HStack(spacing: 10) {
                Button {
                    saveSingleToPhotos()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                        Text("保存到相册")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(filmAmber, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    let url = archiveStore.mediaURL(for: record)
                    if FileManager.default.fileExists(atPath: url.path) {
                        shareItems = [url]
                        showShareSheet = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                        Text("分享")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(0.12), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func metaBadge(_ text: String, highlighted: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundColor(highlighted ? filmAmber : .white.opacity(0.76))
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                highlighted ? filmAmber.opacity(0.14) : Color.white.opacity(0.07),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    highlighted ? filmAmber.opacity(0.40) : Color.white.opacity(0.10),
                    lineWidth: 0.7
                )
            )
    }

    // MARK: - Media Loading & Player Helpers

    private func loadMedia() {
        let store = archiveStore
        let rec = record
        let mainURL = store.mediaURL(for: rec)
        let origURL = store.originalURL(for: rec)
        DispatchQueue.global(qos: .userInitiated).async {
            let mainImg: UIImage?
            if rec.mediaType == .video {
                mainImg = nil
            } else if let data = try? Data(contentsOf: mainURL) {
                mainImg = UIImage(data: data)
            } else {
                mainImg = nil
            }

            let origImg: UIImage?
            if let origURL, let data = try? Data(contentsOf: origURL) {
                origImg = UIImage(data: data)
            } else {
                origImg = nil
            }

            Task { @MainActor in
                self.fullImage = mainImg ?? store.cachedThumbnail(for: rec)
                self.originalImage = origImg
            }
        }
    }

    private func setupPlayerIfNeeded() {
        let mediaURL: URL?
        switch record.mediaType {
        case .video:
            mediaURL = archiveStore.mediaURL(for: record)
        case .livePhoto:
            mediaURL = archiveStore.liveVideoURL(for: record)
        case .photo:
            mediaURL = nil
        }
        guard let mediaURL, FileManager.default.fileExists(atPath: mediaURL.path) else { return }

        configurePlaybackAudioSession()
        let avPlayer = AVPlayer(url: mediaURL)
        avPlayer.actionAtItemEnd = .none
        avPlayer.isMuted = false
        player = avPlayer

        if record.mediaType == .video {
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: avPlayer.currentItem,
                queue: .main
            ) { _ in
                avPlayer.seek(to: .zero)
                avPlayer.play()
            }
            isVideoPlaying = true
            isVideoMuted = false
            avPlayer.play()
        } else {
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: avPlayer.currentItem,
                queue: .main
            ) { _ in
                stopLiveMotionPlayback()
            }
        }
    }

    private var livePhotoHoldGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard canPlayLive, !isPressingLive else { return }
                isPressingLive = true
                liveHoldWorkItem?.cancel()
                let work = DispatchWorkItem {
                    guard isPressingLive else { return }
                    startLiveMotionPlayback()
                }
                liveHoldWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
            }
            .onEnded { _ in
                liveHoldWorkItem?.cancel()
                liveHoldWorkItem = nil
                isPressingLive = false
                if isPlayingLiveMotion {
                    stopLiveMotionPlayback()
                }
            }
    }

    private func startLiveMotionPlayback() {
        guard let player else { return }
        configurePlaybackAudioSession()
        lightHaptic.impactOccurred()
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        player.isMuted = false
        isPlayingLiveMotion = true
        player.play()
    }

    private func stopLiveMotionPlayback() {
        player?.pause()
        player?.seek(to: .zero)
        isPlayingLiveMotion = false
    }

    private func toggleVideoPlayback() {
        guard let player else { return }
        if isVideoPlaying {
            player.pause()
            isVideoPlaying = false
        } else {
            configurePlaybackAudioSession()
            player.play()
            isVideoPlaying = true
        }
    }

    private func configurePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func teardownPlayer() {
        liveHoldWorkItem?.cancel()
        liveHoldWorkItem = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player = nil
        isPlayingLiveMotion = false
    }

    // MARK: - GIF & Single Save Actions

    private func exportVideoToGIF() {
        guard !isExportingGIF else { return }
        let videoURL = archiveStore.mediaURL(for: record)
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            showDetailToast("找不到视频文件")
            return
        }
        isExportingGIF = true
        lightHaptic.impactOccurred()

        TriShotGIFExporter.exportLoopingGIF(from: videoURL) { result in
            self.isExportingGIF = false
            switch result {
            case .success(let gifURL):
                self.exportedGIFURL = gifURL
                if let attrs = try? FileManager.default.attributesOfItem(atPath: gifURL.path),
                   let bytes = attrs[.size] as? Int {
                    self.exportedGIFSizeText = Self.formatBytes(bytes)
                }
                self.notifyHaptic.notificationOccurred(.success)
                self.showDetailToast("循环动图已生成，可存入相册或直接分享")
            case .failure(let err):
                self.notifyHaptic.notificationOccurred(.error)
                self.showDetailToast(err.localizedDescription)
            }
        }
    }

    private func saveGIFToPhotos(_ gifURL: URL) {
        PhotoLibraryService.saveGIF(
            at: gifURL,
            creationDate: record.createdAt,
            location: record.location
        ) { result in
            switch result {
            case .success:
                self.notifyHaptic.notificationOccurred(.success)
                self.showDetailToast("循环动图（GIF）已存入系统相册")
            case .failure(let err):
                self.notifyHaptic.notificationOccurred(.warning)
                self.showDetailToast(err.localizedDescription)
            }
        }
    }

    private func saveSingleToPhotos() {
        let mediaURL = archiveStore.mediaURL(for: record)
        switch record.mediaType {
        case .video:
            PhotoLibraryService.saveVideo(at: mediaURL, creationDate: record.createdAt, location: record.location) { result in
                handleSingleSaveResult(result, successText: "视频已存入系统相册")
            }
        case .livePhoto:
            if let jpegData = try? Data(contentsOf: mediaURL),
               let liveURL = archiveStore.liveVideoURL(for: record) {
                PhotoLibraryService.saveLivePhoto(
                    jpegData: jpegData,
                    videoURL: liveURL,
                    creationDate: record.createdAt,
                    location: record.location,
                    keepVideoForPreview: true
                ) { result in
                    handleSingleSaveResult(result, successText: "实况照片已存入系统相册")
                }
            } else if let jpegData = try? Data(contentsOf: mediaURL) {
                PhotoLibraryService.saveJPEG(jpegData, creationDate: record.createdAt, location: record.location) { result in
                    handleSingleSaveResult(result, successText: "照片已存入系统相册")
                }
            }
        case .photo:
            if let jpegData = try? Data(contentsOf: mediaURL) {
                PhotoLibraryService.saveJPEG(jpegData, creationDate: record.createdAt, location: record.location) { result in
                    handleSingleSaveResult(result, successText: "照片已存入系统相册")
                }
            }
        }
    }

    private func handleSingleSaveResult(_ result: Result<Void, Error>, successText: String) {
        switch result {
        case .success:
            notifyHaptic.notificationOccurred(.success)
            showDetailToast(successText)
        case .failure(let err):
            notifyHaptic.notificationOccurred(.warning)
            showDetailToast(err.localizedDescription)
        }
    }

    private func showDetailToast(_ text: String) {
        toastWorkItem?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            detailToast = text
        }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) {
                detailToast = nil
            }
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.3, execute: work)
    }

    private static func formatBytes(_ bytes: Int) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        return "\(max(1, bytes / 1024)) KB"
    }
}
