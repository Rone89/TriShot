import SwiftUI
import UIKit
import AVFoundation
import os

/// Standard iOS system share sheet wrapper.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Zero-chrome native `AVPlayerLayer` surface for crisp Live Photo hold-to-play and 3-frame video playback.
private struct InlinePlayerSurface: UIViewRepresentable {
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

/// Native UIKit multi-touch overlay on the 3-frame canvas allowing direct per-slot
/// 1-finger pan, 2-finger pinch-to-zoom, single tap selection, and double-tap slot reset.
private struct TriShotSlotGestureOverlay: UIViewRepresentable {
    let frameStyle: FrameStyle
    let layoutMode: LayoutMode
    let onSelectSlot: (Int) -> Void
    let onDoubleTapSlot: (Int) -> Void
    let onPanDelta: (Int, CGSize, CGSize) -> Void   // (visualSlotIndex, translationDelta, overlaySize)
    let onPinchDelta: (Int, CGFloat) -> Void        // (visualSlotIndex, scaleDelta)
    let onGestureEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            onSelectSlot: onSelectSlot,
            onDoubleTapSlot: onDoubleTapSlot,
            onPanDelta: onPanDelta,
            onPinchDelta: onPinchDelta,
            onGestureEnded: onGestureEnded
        )
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 2
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = context.coordinator
        view.addGestureRecognizer(pinch)

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.frameStyle = frameStyle
        context.coordinator.layoutMode = layoutMode
        context.coordinator.onSelectSlot = onSelectSlot
        context.coordinator.onDoubleTapSlot = onDoubleTapSlot
        context.coordinator.onPanDelta = onPanDelta
        context.coordinator.onPinchDelta = onPinchDelta
        context.coordinator.onGestureEnded = onGestureEnded
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var frameStyle: FrameStyle
        var layoutMode: LayoutMode
        var onSelectSlot: (Int) -> Void
        var onDoubleTapSlot: (Int) -> Void
        var onPanDelta: (Int, CGSize, CGSize) -> Void
        var onPinchDelta: (Int, CGFloat) -> Void
        var onGestureEnded: () -> Void

        private var activePanSlot: Int?
        private var activePinchSlot: Int?

        init(
            frameStyle: FrameStyle,
            layoutMode: LayoutMode,
            onSelectSlot: @escaping (Int) -> Void,
            onDoubleTapSlot: @escaping (Int) -> Void,
            onPanDelta: @escaping (Int, CGSize, CGSize) -> Void,
            onPinchDelta: @escaping (Int, CGFloat) -> Void,
            onGestureEnded: @escaping () -> Void
        ) {
            self.frameStyle = frameStyle
            self.layoutMode = layoutMode
            self.onSelectSlot = onSelectSlot
            self.onDoubleTapSlot = onDoubleTapSlot
            self.onPanDelta = onPanDelta
            self.onPinchDelta = onPinchDelta
            self.onGestureEnded = onGestureEnded
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let isPanPinchPair =
                (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer) ||
                (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
            return isPanPinchPair
        }

        private func hitVisualSlot(at point: CGPoint, in bounds: CGRect) -> Int {
            guard bounds.width > 1, bounds.height > 1 else { return 0 }
            let normPt = CGPoint(
                x: max(0, min(1, point.x / bounds.width)),
                y: max(0, min(1, point.y / bounds.height))
            )

            let count = layoutMode.slotCount
            for visualIndex in 0..<count {
                let rect = TriShotLayoutSpec.normalizedWindowRect(
                    visualIndex: visualIndex,
                    frameStyle: frameStyle,
                    layoutMode: layoutMode
                )
                if rect.contains(normPt) {
                    return visualIndex
                }
            }

            // Nearest window center fallback (2D Euclidean distance) when touch starts on a seam/border
            var bestIdx = 0
            var bestDistSq = CGFloat.greatestFiniteMagnitude
            for visualIndex in 0..<count {
                let rect = TriShotLayoutSpec.normalizedWindowRect(
                    visualIndex: visualIndex,
                    frameStyle: frameStyle,
                    layoutMode: layoutMode
                )
                let dx = normPt.x - rect.midX
                let dy = normPt.y - rect.midY
                let distSq = dx * dx + dy * dy
                if distSq < bestDistSq {
                    bestDistSq = distSq
                    bestIdx = visualIndex
                }
            }
            return bestIdx
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let slot = hitVisualSlot(at: gesture.location(in: view), in: view.bounds)
            onSelectSlot(slot)
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let slot = hitVisualSlot(at: gesture.location(in: view), in: view.bounds)
            onDoubleTapSlot(slot)
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                let slot = activePinchSlot ?? hitVisualSlot(at: gesture.location(in: view), in: view.bounds)
                activePanSlot = slot
                onSelectSlot(slot)
                gesture.setTranslation(.zero, in: view)
            case .changed:
                let slot = activePinchSlot ?? activePanSlot ?? hitVisualSlot(at: gesture.location(in: view), in: view.bounds)
                activePanSlot = slot
                let delta = gesture.translation(in: view)
                gesture.setTranslation(.zero, in: view)
                if abs(delta.x) > 0.01 || abs(delta.y) > 0.01 {
                    onPanDelta(slot, CGSize(width: delta.x, height: delta.y), view.bounds.size)
                }
            case .ended, .cancelled, .failed:
                activePanSlot = nil
                if activePinchSlot == nil {
                    onGestureEnded()
                }
            default:
                break
            }
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                let slot = activePanSlot ?? hitVisualSlot(at: gesture.location(in: view), in: view.bounds)
                activePinchSlot = slot
                onSelectSlot(slot)
                gesture.scale = 1.0
            case .changed:
                let slot = activePinchSlot ?? activePanSlot ?? hitVisualSlot(at: gesture.location(in: view), in: view.bounds)
                activePinchSlot = slot
                let deltaScale = gesture.scale
                gesture.scale = 1.0
                if abs(deltaScale - 1.0) > 0.0005 {
                    onPinchDelta(slot, deltaScale)
                }
            case .ended, .cancelled, .failed:
                activePinchSlot = nil
                if activePanSlot == nil {
                    onGestureEnded()
                }
            default:
                break
            }
        }
    }
}

/// In-flight coalescing Metal preview render coordinator ensuring smooth real-time dragging
/// without dropping the final state or blocking the main thread.
private final class LosslessPreviewRenderDriver: @unchecked Sendable {
    private struct PendingRequest {
        let source: EditableTriShotSource
        let state: TriShotEditState
    }

    private let queue = DispatchQueue(label: "com.trishot.edit.preview", qos: .userInteractive)
    private let lock = OSAllocatedUnfairLock(initialState: (isRunning: false, pending: Optional<PendingRequest>.none))

    func schedule(
        renderer: TriShotRenderer,
        source: EditableTriShotSource,
        state: TriShotEditState,
        onImage: @escaping @MainActor (UIImage) -> Void
    ) {
        let shouldStart = lock.withLock { box -> Bool in
            box.pending = PendingRequest(source: source, state: state)
            if box.isRunning {
                return false
            }
            box.isRunning = true
            return true
        }

        guard shouldStart else { return }
        drainNext(renderer: renderer, onImage: onImage)
    }

    private func drainNext(
        renderer: TriShotRenderer,
        onImage: @escaping @MainActor (UIImage) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                let nextReq: PendingRequest? = self.lock.withLock { box in
                    if let req = box.pending {
                        box.pending = nil
                        return req
                    }
                    box.isRunning = false
                    return nil
                }

                guard let req = nextReq else { return }

                if let rendered = renderer.renderEditedPreview(
                    source: req.source,
                    editState: req.state,
                    maxWidth: 820
                ) {
                    Task { @MainActor in
                        onImage(rendered)
                    }
                }
            }
        }
    }
}

private enum EditToolTab: String, CaseIterable, Identifiable {
    case composition
    case film
    case frame

    var id: String { rawValue }

    var title: String {
        switch self {
        case .composition: return "构图"
        case .film: return "胶片"
        case .frame: return "边框"
        }
    }

    var icon: String {
        switch self {
        case .composition: return "crop"
        case .film: return "camera.filters"
        case .frame: return "rectangle.inset.filled"
        }
    }
}

/// Full-screen preview sheet for the most recently captured still photo, Live Photo (press-and-hold playback with audio),
/// or 3-frame synchronized movie clip, with integrated lossless post-capture reframing, order flip, film & border editor.
struct PhotoPreviewSheet: View {
    let item: CapturedPhotoItem
    let renderer: TriShotRenderer
    @ObservedObject var customLUTManager: CustomLUTManager
    let onOpenDarkroom: (() -> Void)?
    let onSaveEdited: (EditableTriShotSource, TriShotEditState, @escaping (Result<CapturedPhotoItem, Error>) -> Void) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var showShareSheet = false
    @State private var shareOverrideItems: [Any]? = nil
    @State private var player: AVPlayer?
    @State private var endObserver: NSObjectProtocol?

    // Live Photo press-and-hold playback state
    @State private var isPlayingLiveMotion = false
    @State private var isPressingLive = false
    @State private var liveHoldWorkItem: DispatchWorkItem?
    @State private var previewZoomScale: CGFloat = 1.0

    // Video playback & GIF conversion state
    @State private var isVideoPlaying = true
    @State private var isVideoMuted = false
    @State private var isExportingGIF = false
    @State private var exportedGIFURL: URL? = nil
    @State private var exportedGIFSizeText: String? = nil

    // Lossless post-capture editing state
    @State private var isEditing = false
    @State private var activeEditTab: EditToolTab = .composition
    @State private var editState: TriShotEditState
    @State private var activeVisualSlot: Int? = nil
    @State private var editedPreviewImage: UIImage? = nil
    @State private var isSavingEdit = false
    @State private var sheetToast: String? = nil
    @State private var sheetToastWorkItem: DispatchWorkItem? = nil
    @State private var previewRenderDriver = LosslessPreviewRenderDriver()

    private let filmAmber = Color(red: 0.88, green: 0.58, blue: 0.28)
    private let lutAccent = Color(red: 0.62, green: 0.72, blue: 0.98)
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let notifyHaptic = UINotificationFeedbackGenerator()

    init(
        item: CapturedPhotoItem,
        renderer: TriShotRenderer,
        customLUTManager: CustomLUTManager,
        onOpenDarkroom: (() -> Void)? = nil,
        onSaveEdited: @escaping (EditableTriShotSource, TriShotEditState, @escaping (Result<CapturedPhotoItem, Error>) -> Void) -> Void
    ) {
        self.item = item
        self.renderer = renderer
        self.customLUTManager = customLUTManager
        self.onOpenDarkroom = onOpenDarkroom
        self.onSaveEdited = onSaveEdited
        let initial = item.editState ?? TriShotEditState(
            filmPreset: item.filmPreset,
            customLUT: nil,
            filterIntensity: 1.0,
            frameStyle: item.frameStyle,
            layoutMode: item.layoutMode,
            blackMistStrength: 0.0,
            lightLeakEnabled: false,
            lightLeakSeed: 0.37,
            dateStampEnabled: true,
            focalStampEnabled: true,
            cityStampEnabled: true,
            cinemaSubtitle: "",
            reversedSlotOrder: false,
            cropAdjustments: .identity,
            exportSize: item.exportSize
        )
        _editState = State(initialValue: initial)
    }

    private var formattedTime: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: item.capturedAt)
    }

    private var canPlayLivePreview: Bool {
        !isEditing && item.isLivePhoto && item.livePhotoVideoURL != nil
    }

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.04, blue: 0.045)
                .ignoresSafeArea()

            VStack(spacing: isEditing ? 10 : 14) {
                headerBar
                    .padding(.horizontal, 18)
                    .padding(.top, 12)

                mediaStage
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if isEditing, let source = item.editableSource {
                    editorControlPanel(source: source)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else {
                    previewFooterSection
                }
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
                            Capsule().strokeBorder(filmAmber.opacity(0.48), lineWidth: 0.9)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
                        .padding(.bottom, isEditing ? 185 : 32)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(!isEditing && previewZoomScale > 1.02)
        .onAppear {
            lightHaptic.prepare()
            selectionHaptic.prepare()
            notifyHaptic.prepare()
            setupPlayerIfNeeded()
        }
        .onDisappear {
            sheetToastWorkItem?.cancel()
            teardownPlayer()
            renderer.clearEditTextureCache()
            if let gifURL = exportedGIFURL {
                try? FileManager.default.removeItem(at: gifURL)
            }
        }
        .onChange(of: item.id) { _ in
            if !isEditing, let latestState = item.editState {
                editState = latestState
            }
            if !item.isLivePhoto && !item.isVideo {
                teardownPlayer()
            }
            if let oldGIF = exportedGIFURL {
                try? FileManager.default.removeItem(at: oldGIF)
                exportedGIFURL = nil
                exportedGIFSizeText = nil
            }
        }
        .sheet(isPresented: $showShareSheet, onDismiss: {
            shareOverrideItems = nil
        }) {
            ShareSheet(items: shareOverrideItems ?? shareItems)
        }
    }

    // MARK: - Header Bar (Preview vs Lossless Edit Mode)

    private var headerBar: some View {
        HStack(spacing: 10) {
            if isEditing {
                Button {
                    exitEditMode()
                } label: {
                    Text("取消")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSavingEdit)

                Spacer()

                VStack(spacing: 2) {
                    Text("无损精修")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                    Text(editHeaderSubtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(filmAmber)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    saveCurrentEdits()
                } label: {
                    HStack(spacing: 5) {
                        if isSavingEdit {
                            ProgressView()
                                .scaleEffect(0.75)
                                .tint(.black)
                        }
                        Text(isSavingEdit ? "保存中" : "保存新成片")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(.black)
                    }
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7.5)
                    .background(filmAmber, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSavingEdit)
            } else {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)

                Spacer()

                VStack(spacing: 2) {
                    Text(headerTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text(metadataSubtitle)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(filmAmber)
                        .lineLimit(1)
                }

                Spacer()

                HStack(spacing: 8) {
                    if let onOpenDarkroom {
                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                onOpenDarkroom()
                            }
                        } label: {
                            Image(systemName: "photo.stack")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white.opacity(0.9))
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.10), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    if item.canEditLosslessly {
                        Button {
                            enterEditMode()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("精修")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundColor(filmAmber)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(filmAmber.opacity(0.16), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(filmAmber.opacity(0.45), lineWidth: 0.8)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        shareOverrideItems = nil
                        showShareSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.black)
                            .frame(width: 36, height: 36)
                            .background(filmAmber, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var editHeaderSubtitle: String {
        if let activeVisualSlot {
            let slotName = LensSlot.visualSlotDisplayName(visualIndex: activeVisualSlot, layoutMode: editState.layoutMode)
            return "正在微调\(slotName) · 拖动/双指缩放"
        }
        return "直接拖动或双指缩放任意一格"
    }

    // MARK: - Media Stage (Preview / Live / Video / Interactive Lossless Edit Stage)

    @ViewBuilder
    private var mediaStage: some View {
        if isEditing, let source = item.editableSource {
            let ratio = TriShotLayoutSpec.aspectRatio(
                frameStyle: editState.frameStyle,
                layoutMode: editState.layoutMode
            )
            ZStack {
                Image(uiImage: editedPreviewImage ?? item.fullImage)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.62), radius: 18, y: 8)

                // Ultra-thin amber active-slot highlight & direct per-slot pan/pinch gesture layer
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        if let activeIdx = activeVisualSlot, activeIdx < editState.layoutMode.slotCount {
                            let normRect = TriShotLayoutSpec.normalizedWindowRect(
                                visualIndex: activeIdx,
                                frameStyle: editState.frameStyle,
                                layoutMode: editState.layoutMode
                            )
                            let frameX = normRect.minX * geo.size.width
                            let frameY = normRect.minY * geo.size.height
                            let frameW = normRect.width * geo.size.width
                            let frameH = normRect.height * geo.size.height
                            let lens = LensSlot.physicalLens(
                                atVisualIndex: activeIdx,
                                layoutMode: editState.layoutMode,
                                reversedSlotOrder: editState.reversedSlotOrder
                            )
                            let adj = editState.cropAdjustments[lens]
                            let slotName = LensSlot.visualSlotDisplayName(visualIndex: activeIdx, layoutMode: editState.layoutMode)

                            ZStack(alignment: .topLeading) {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(filmAmber, lineWidth: 1.5)
                                    .shadow(color: filmAmber.opacity(0.45), radius: 4)

                                HStack(spacing: 4) {
                                    Text(slotName)
                                        .font(.system(size: 10, weight: .bold))
                                    if adj.extraZoom > 1.01 {
                                        Text(String(format: "%.2f×", adj.extraZoom))
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    }
                                }
                                .foregroundColor(.black)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(filmAmber.opacity(0.92), in: Capsule())
                                .padding(6)
                            }
                            .frame(width: frameW, height: frameH)
                            .offset(x: frameX, y: frameY)
                            .allowsHitTesting(false)
                            .animation(.easeOut(duration: 0.14), value: activeIdx)
                        }

                        TriShotSlotGestureOverlay(
                            frameStyle: editState.frameStyle,
                            layoutMode: editState.layoutMode,
                            onSelectSlot: { slotIdx in
                                if activeVisualSlot != slotIdx {
                                    selectionHaptic.selectionChanged()
                                }
                                activeVisualSlot = slotIdx
                            },
                            onDoubleTapSlot: { slotIdx in
                                resetSingleSlotCrop(visualIndex: slotIdx, source: source)
                            },
                            onPanDelta: { slotIdx, delta, overlaySize in
                                applyPanDelta(
                                    visualIndex: slotIdx,
                                    delta: delta,
                                    overlaySize: overlaySize,
                                    source: source
                                )
                            },
                            onPinchDelta: { slotIdx, scaleDelta in
                                applyPinchDelta(
                                    visualIndex: slotIdx,
                                    scaleDelta: scaleDelta,
                                    source: source
                                )
                            },
                            onGestureEnded: { }
                        )
                    }
                }
            }
            .aspectRatio(ratio, contentMode: .fit)
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: editState.frameStyle)
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: editState.layoutMode)
        } else if item.isVideo, let activePlayer = player {
            ZStack {
                Image(uiImage: item.fullImage)
                    .resizable()
                    .scaledToFit()
                    .opacity(0.01)

                InlinePlayerSurface(player: activePlayer)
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
                                .fill(Color(red: 0.94, green: 0.28, blue: 0.26))
                                .frame(width: 6.5, height: 6.5)
                            Text("VIDEO · \(formattedVideoDuration)")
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
            .aspectRatio(CGFloat(max(1, item.pixelWidth)) / CGFloat(max(1, item.pixelHeight)), contentMode: .fit)
        } else {
            ZStack(alignment: .topLeading) {
                ZoomablePhotoView(
                    image: item.fullImage,
                    livePlayer: canPlayLivePreview ? player : nil,
                    isPlayingLiveMotion: isPlayingLiveMotion,
                    canPlayLive: canPlayLivePreview,
                    onLiveHoldChanged: { pressing in
                        if pressing {
                            if canPlayLivePreview && !isPlayingLiveMotion {
                                startLiveMotionPlayback()
                            }
                        } else if isPlayingLiveMotion {
                            stopLiveMotionPlayback()
                        }
                    },
                    onZoomScaleChanged: { scale in
                        previewZoomScale = scale
                    }
                )
                .shadow(color: .black.opacity(0.6), radius: 18, y: 8)

                HStack(spacing: 6) {
                    if item.isLivePhoto {
                        HStack(spacing: 4.5) {
                            Image(systemName: "livephoto")
                                .font(.system(size: 11.5, weight: .bold))
                            Text("LIVE")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(filmAmber, in: Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .scaleEffect(isPlayingLiveMotion ? 1.06 : 1.0)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isPlayingLiveMotion)
                    }

                    Spacer()

                    if previewZoomScale > 1.04 {
                        Text(String(format: "%.1f× · 双击复原", previewZoomScale))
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

    // MARK: - Preview Mode Footer

    private var previewFooterSection: some View {
        VStack(spacing: 12) {
            if canPlayLivePreview {
                HStack(spacing: 5) {
                    Image(systemName: isPlayingLiveMotion ? "waveform" : "hand.tap")
                        .font(.system(size: 11, weight: .semibold))
                    Text(isPlayingLiveMotion ? "正在播放三格有声实况" : "长按画面播放有声实况")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundColor(isPlayingLiveMotion ? filmAmber : .white.opacity(0.68))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    (isPlayingLiveMotion ? filmAmber.opacity(0.14) : Color.white.opacity(0.06)),
                    in: Capsule()
                )
                .animation(.easeInOut(duration: 0.18), value: isPlayingLiveMotion)
            }

            if item.isVideo, item.videoURL != nil {
                videoGIFExportBar
                    .padding(.horizontal, 18)
            }

            HStack(spacing: 8) {
                Text(item.isVideo ? "三格视频" : item.exportSize.shortTitle)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background(item.isVideo ? Color(red: 0.94, green: 0.30, blue: 0.28) : filmAmber, in: Capsule())

                Text("\(item.pixelWidth) × \(item.pixelHeight)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))

                Text("·")
                    .foregroundColor(.white.opacity(0.4))

                Text(formattedFileSizeOrDuration)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.72))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08), in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
            )

            HStack(spacing: 8) {
                Image(systemName: item.savedToLibrary ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(item.savedToLibrary ? Color(red: 0.45, green: 0.82, blue: 0.55) : .orange)
                Text(footerStatusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
            }
            .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private var videoGIFExportBar: some View {
        if let gifURL = exportedGIFURL {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(Color(red: 0.45, green: 0.82, blue: 0.55))
                    Text("循环动图已生成\(exportedGIFSizeText.map { " · \($0)" } ?? "")")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.92))
                }
                Spacer()
                Button {
                    saveGIFToPhotos(gifURL)
                } label: {
                    Text("存入相册")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(filmAmber, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    shareOverrideItems = [gifURL]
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
                    .strokeBorder(filmAmber.opacity(0.40), lineWidth: 0.8)
            )
        } else {
            Button {
                exportCurrentVideoToGIF()
            } label: {
                HStack(spacing: 6) {
                    if isExportingGIF {
                        ProgressView()
                            .scaleEffect(0.76)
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
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(filmAmber.opacity(isExportingGIF ? 0.72 : 1.0), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isExportingGIF)
        }
    }

    private func exportCurrentVideoToGIF() {
        guard let videoURL = item.videoURL, !isExportingGIF else { return }
        isExportingGIF = true
        lightHaptic.impactOccurred()

        TriShotGIFExporter.exportLoopingGIF(from: videoURL) { result in
            self.isExportingGIF = false
            switch result {
            case .success(let gifURL):
                self.exportedGIFURL = gifURL
                if let attrs = try? FileManager.default.attributesOfItem(atPath: gifURL.path),
                   let bytes = attrs[.size] as? Int {
                    self.exportedGIFSizeText = self.formatByteCount(bytes)
                }
                self.notifyHaptic.notificationOccurred(.success)
                self.showSheetToast("循环动图已就绪，可存入相册或分享", duration: 2.3)
            case .failure(let err):
                self.notifyHaptic.notificationOccurred(.error)
                self.showSheetToast(err.localizedDescription, duration: 2.2)
            }
        }
    }

    private func saveGIFToPhotos(_ gifURL: URL) {
        PhotoLibraryService.saveGIF(
            at: gifURL,
            creationDate: item.capturedAt,
            location: nil
        ) { result in
            switch result {
            case .success:
                self.notifyHaptic.notificationOccurred(.success)
                self.showSheetToast("循环动图（GIF）已存入系统相册", duration: 2.2)
            case .failure(let err):
                self.notifyHaptic.notificationOccurred(.warning)
                self.showSheetToast(err.localizedDescription, duration: 2.4)
            }
        }
    }

    // MARK: - Lossless Edit Mode Panel (构图 / 胶片 / 边框)

    private func editorControlPanel(source: EditableTriShotSource) -> some View {
        VStack(spacing: 12) {
            // Active tool content area
            Group {
                switch activeEditTab {
                case .composition:
                    compositionToolsPanel(source: source)
                case .film:
                    filmToolsPanel(source: source)
                case .frame:
                    frameToolsPanel(source: source)
                }
            }
            .frame(minHeight: 88)

            Divider().overlay(Color.white.opacity(0.10))

            // Clean 3-tab selector (构图 / 胶片 / 边框)
            HStack(spacing: 8) {
                ForEach(EditToolTab.allCases) { tab in
                    let selected = (activeEditTab == tab)
                    Button {
                        selectionHaptic.selectionChanged()
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            activeEditTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12, weight: .semibold))
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: selected ? .bold : .medium))
                        }
                        .foregroundColor(selected ? .black : .white.opacity(0.74))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            selected ? filmAmber : Color.white.opacity(0.06),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(Color.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.9)
        )
    }

    private func compositionToolsPanel(source: EditableTriShotSource) -> some View {
        let availableLayouts: [LayoutMode] = {
            if editState.layoutMode == .singleFrame {
                return [.singleFrame]
            }
            if source.tier == .dualFrontBack || editState.layoutMode == .dualFrontBack {
                return [.dualFrontBack]
            }
            if editState.layoutMode.isTwoSlotRearDual {
                return [.verticalDual, .horizontalDual]
            }
            return [.verticalTri, .horizontalTri, .magazineSplit]
        }()

        return VStack(spacing: 10) {
            // Live active-slot & order hint strip
            HStack(spacing: 6) {
                Circle()
                    .fill(activeVisualSlot != nil ? filmAmber : Color.white.opacity(0.35))
                    .frame(width: 6, height: 6)

                Text(compositionHintText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(activeVisualSlot != nil ? filmAmber : .white.opacity(0.72))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(source.focalStampText(layoutMode: editState.layoutMode, reversedSlotOrder: editState.reversedSlotOrder))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.62))
                    .lineLimit(1)
            }

            // Lossless layout switcher
            if availableLayouts.count > 1 {
                HStack(spacing: 6) {
                    ForEach(availableLayouts) { mode in
                        let selected = (editState.layoutMode == mode)
                        Button {
                            guard editState.layoutMode != mode else { return }
                            selectionHaptic.selectionChanged()
                            editState.layoutMode = mode
                            activeVisualSlot = nil
                            reclampAllAdjustments(for: source)
                            schedulePreviewRender(source: source)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: mode.systemIcon)
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(mode.shortTitle)
                                    .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                            }
                            .foregroundColor(selected ? .black : .white.opacity(0.82))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6.5)
                            .background(
                                selected ? filmAmber : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Flip order + Reset crop buttons
            HStack(spacing: 10) {
                if editState.layoutMode.supportsSlotReversal {
                    Button {
                        lightHaptic.impactOccurred()
                        editState.reversedSlotOrder.toggle()
                        schedulePreviewRender(source: source)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.system(size: 12.5, weight: .semibold))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("翻转顺序")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text(editState.layoutMode.orderSummary(reversed: editState.reversedSlotOrder))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .lineLimit(1)
                                    .opacity(0.78)
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundColor(editState.reversedSlotOrder ? .black : .white.opacity(0.92))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8.5)
                        .frame(maxWidth: .infinity)
                        .background(
                            editState.reversedSlotOrder ? filmAmber : Color.white.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    editState.reversedSlotOrder ? filmAmber : Color.white.opacity(0.14),
                                    lineWidth: 0.8
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }

                let canResetCrop = !editState.cropAdjustments.isIdentity
                Button {
                    guard canResetCrop else { return }
                    lightHaptic.impactOccurred()
                    editState.cropAdjustments = .identity
                    activeVisualSlot = nil
                    schedulePreviewRender(source: source)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12.5, weight: .semibold))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("重置构图")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(canResetCrop ? "复原逐格微调" : "当前默认构图")
                                .font(.system(size: 9.5, weight: .medium))
                                .opacity(0.72)
                        }
                        Spacer(minLength: 0)
                    }
                    .foregroundColor(canResetCrop ? .white.opacity(0.92) : .white.opacity(0.36))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8.5)
                    .frame(maxWidth: .infinity)
                    .background(
                        Color.white.opacity(canResetCrop ? 0.09 : 0.04),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(canResetCrop ? 0.14 : 0.07), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canResetCrop)
            }
        }
    }

    private var compositionHintText: String {
        if let idx = activeVisualSlot {
            let name = LensSlot.visualSlotDisplayName(visualIndex: idx, layoutMode: editState.layoutMode)
            return "正在微调\(name) · 拖动/双指缩放"
        }
        return "单指拖动或双指缩放任意一格（双击复原单格）"
    }

    private func filmToolsPanel(source: EditableTriShotSource) -> some View {
        VStack(spacing: 9) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(FilmPreset.allCases) { preset in
                        let selected = (editState.customLUT == nil && editState.filmPreset == preset)
                        Button {
                            guard !selected else { return }
                            selectionHaptic.selectionChanged()
                            editState.filmPreset = preset
                            editState.customLUT = nil
                            schedulePreviewRender(source: source)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(preset.swatchColor.opacity(selected ? 1.0 : 0.55))
                                    .frame(width: 6, height: 6)
                                Text(preset.shortTitle)
                                    .font(.system(size: 12, weight: selected ? .bold : .medium))
                                    .foregroundColor(selected ? .white : .white.opacity(0.65))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6.5)
                            .background(
                                selected ? filmAmber.opacity(0.24) : Color.white.opacity(0.06),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? filmAmber.opacity(0.75) : Color.white.opacity(0.10),
                                    lineWidth: 0.9
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(customLUTManager.items) { lut in
                        let selected = (editState.customLUT?.id == lut.id)
                        Button {
                            guard !selected else { return }
                            selectionHaptic.selectionChanged()
                            editState.customLUT = lut.selection
                            schedulePreviewRender(source: source)
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: "cube.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundColor(lutAccent.opacity(selected ? 1.0 : 0.65))
                                Text(lut.shortTitle)
                                    .font(.system(size: 12, weight: selected ? .bold : .medium))
                                    .foregroundColor(selected ? .white : .white.opacity(0.68))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6.5)
                            .background(
                                selected ? filmAmber.opacity(0.24) : Color.white.opacity(0.06),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? filmAmber.opacity(0.75) : Color.white.opacity(0.10),
                                    lineWidth: 0.9
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Real-time filter intensity slider
            let isOriginal = !editState.isFilterIntensityApplicable
            let pct = Int(round(editState.filterIntensity * 100.0))
            HStack(spacing: 10) {
                Text("滤镜浓淡")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isOriginal ? .white.opacity(0.35) : .white.opacity(0.76))
                    .frame(width: 48, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { Double(editState.filterIntensity) },
                        set: { newVal in
                            let clamped = Float(max(0.0, min(1.0, newVal)))
                            if abs(clamped - editState.filterIntensity) >= 0.004 {
                                editState.filterIntensity = clamped
                                schedulePreviewRender(source: source)
                            }
                        }
                    ),
                    in: 0.0...1.0
                )
                .tint(filmAmber)
                .disabled(isOriginal)
                .opacity(isOriginal ? 0.35 : 1.0)

                Text(isOriginal ? "原色" : "\(pct)%")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(isOriginal ? .white.opacity(0.4) : filmAmber)
                    .frame(width: 36, alignment: .trailing)
            }

            // Black Pro-Mist slider + Film Light Leak toggle & re-seed
            let mistPct = Int(round(editState.blackMistStrength * 100.0))
            HStack(spacing: 10) {
                Text("黑柔高光")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.76))
                    .frame(width: 48, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { Double(editState.blackMistStrength) },
                        set: { newVal in
                            let clamped = Float(max(0.0, min(1.0, newVal)))
                            if abs(clamped - editState.blackMistStrength) >= 0.005 {
                                editState.blackMistStrength = clamped
                                schedulePreviewRender(source: source)
                            }
                        }
                    ),
                    in: 0.0...1.0
                )
                .tint(filmAmber)

                Text("\(mistPct)%")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(mistPct > 0 ? filmAmber : .white.opacity(0.45))
                    .frame(width: 36, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Button {
                    lightHaptic.impactOccurred()
                    editState.lightLeakEnabled.toggle()
                    schedulePreviewRender(source: source)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sun.haze.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(editState.lightLeakEnabled ? "胶片漏光：开启" : "胶片漏光：关闭")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundColor(editState.lightLeakEnabled ? .black : .white.opacity(0.84))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        editState.lightLeakEnabled ? filmAmber : Color.white.opacity(0.08),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                if editState.lightLeakEnabled {
                    Button {
                        lightHaptic.impactOccurred()
                        editState.lightLeakSeed = Float((Double(editState.lightLeakSeed) + 0.371).truncatingRemainder(dividingBy: 9.7))
                        schedulePreviewRender(source: source)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                            Text("换一道光")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundColor(filmAmber)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(filmAmber.opacity(0.16), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(filmAmber.opacity(0.45), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func frameToolsPanel(source: EditableTriShotSource) -> some View {
        VStack(spacing: 9) {
            // Horizontal 5 border templates
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(FrameStyle.allCases) { style in
                        let selected = (editState.frameStyle == style)
                        Button {
                            guard editState.frameStyle != style else { return }
                            selectionHaptic.selectionChanged()
                            editState.frameStyle = style
                            reclampAllAdjustments(for: source)
                            schedulePreviewRender(source: source)
                        } label: {
                            Text(style.shortTitle)
                                .font(.system(size: 12, weight: selected ? .bold : .medium))
                                .foregroundColor(selected ? .black : .white.opacity(0.84))
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6.5)
                                .background(
                                    selected ? filmAmber : Color.white.opacity(0.08),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? filmAmber : Color.white.opacity(0.12),
                                        lineWidth: 0.8
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Cinema subtitle input field with quick clear button
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(editState.cinemaSubtitle.isEmpty ? .white.opacity(0.48) : filmAmber)

                TextField(
                    "电影字幕（输入中/英文短句）",
                    text: Binding(
                        get: { editState.cinemaSubtitle },
                        set: { newVal in
                            let clipped = String(newVal.prefix(42))
                            if editState.cinemaSubtitle != clipped {
                                editState.cinemaSubtitle = clipped
                                schedulePreviewRender(source: source)
                            }
                        }
                    )
                )
                .font(.system(size: 12.5))
                .foregroundColor(.white)
                .submitLabel(.done)

                if !editState.cinemaSubtitle.isEmpty {
                    Button {
                        lightHaptic.impactOccurred()
                        editState.cinemaSubtitle = ""
                        schedulePreviewRender(source: source)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
            )

            // Date Stamp, Focal Length Stamp & City Stamp toggles
            HStack(spacing: 6) {
                editorToggleChip(
                    title: "日期",
                    subtitle: FocalLengthHelper.quartzDateString(for: source.capturedAt),
                    icon: "calendar",
                    isOn: editState.dateStampEnabled
                ) {
                    lightHaptic.impactOccurred()
                    editState.dateStampEnabled.toggle()
                    schedulePreviewRender(source: source)
                }

                editorToggleChip(
                    title: "焦段",
                    subtitle: FocalLengthHelper.compactSlashFocalText(
                        from: source.focalStampText(layoutMode: editState.layoutMode, reversedSlotOrder: editState.reversedSlotOrder)
                    ),
                    icon: "camera.metering.center.weighted",
                    isOn: editState.focalStampEnabled
                ) {
                    lightHaptic.impactOccurred()
                    editState.focalStampEnabled.toggle()
                    schedulePreviewRender(source: source)
                }

                editorToggleChip(
                    title: "城市",
                    subtitle: source.cityName ?? "无定位",
                    icon: "mappin.and.ellipse",
                    isOn: editState.cityStampEnabled && source.cityName != nil
                ) {
                    guard source.cityName != nil else { return }
                    lightHaptic.impactOccurred()
                    editState.cityStampEnabled.toggle()
                    schedulePreviewRender(source: source)
                }
            }
        }
    }

    private func editorToggleChip(
        title: String,
        subtitle: String,
        icon: String,
        isOn: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(isOn ? filmAmber : .white.opacity(0.50))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundColor(isOn ? filmAmber.opacity(0.88) : .white.opacity(0.45))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }

                Spacer(minLength: 2)

                Circle()
                    .fill(isOn ? filmAmber : Color.white.opacity(0.18))
                    .frame(width: 7.5, height: 7.5)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                isOn ? filmAmber.opacity(0.14) : Color.white.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isOn ? filmAmber.opacity(0.45) : Color.white.opacity(0.10), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Edit Mode Actions & Exact Clamped Per-Slot Gestures

    private func enterEditMode() {
        guard let source = item.editableSource else { return }
        if isPlayingLiveMotion {
            stopLiveMotionPlayback()
        }
        lightHaptic.impactOccurred()
        if let savedState = item.editState {
            editState = savedState
        }
        activeEditTab = .composition
        activeVisualSlot = nil
        editedPreviewImage = item.fullImage
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isEditing = true
        }
        schedulePreviewRender(source: source)
    }

    private func exitEditMode() {
        lightHaptic.impactOccurred()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            isEditing = false
            activeVisualSlot = nil
            editedPreviewImage = nil
        }
    }

    private func applyPanDelta(
        visualIndex: Int,
        delta: CGSize,
        overlaySize: CGSize,
        source: EditableTriShotSource
    ) {
        guard overlaySize.width > 1, overlaySize.height > 1 else { return }
        activeVisualSlot = visualIndex

        let lens = LensSlot.physicalLens(
            atVisualIndex: visualIndex,
            layoutMode: editState.layoutMode,
            reversedSlotOrder: editState.reversedSlotOrder
        )
        let slotImg = source.slotImage(for: lens)
        let normRect = TriShotLayoutSpec.normalizedWindowRect(
            visualIndex: visualIndex,
            frameStyle: editState.frameStyle,
            layoutMode: editState.layoutMode
        )
        let canvasSize = TriShotLayoutSpec.canvasSize(
            for: .compact,
            frameStyle: editState.frameStyle,
            layoutMode: editState.layoutMode
        )

        let cellW = max(1.0, normRect.width * overlaySize.width)
        let cellH = max(1.0, normRect.height * overlaySize.height)

        var adj = editState.cropAdjustments[lens]
        let cropScale = TriShotCropMath.cropScale(
            rawWidth: Float(slotImg.cgImage.width),
            rawHeight: Float(slotImg.cgImage.height),
            rawIsLandscape: false,
            windowNormRect: normRect,
            canvasSize: canvasSize,
            baseZoomFactor: slotImg.zoomFactor,
            extraZoom: adj.extraZoom
        )

        adj.offsetX -= Float(delta.width / cellW) * cropScale.x
        adj.offsetY -= Float(delta.height / cellH) * cropScale.y

        let clamped = TriShotCropMath.clampedAdjustment(
            adj,
            rawWidth: Float(slotImg.cgImage.width),
            rawHeight: Float(slotImg.cgImage.height),
            rawIsLandscape: false,
            windowNormRect: normRect,
            canvasSize: canvasSize,
            baseZoomFactor: slotImg.zoomFactor
        )

        guard clamped != editState.cropAdjustments[lens] else { return }
        editState.cropAdjustments[lens] = clamped
        schedulePreviewRender(source: source)
    }

    private func applyPinchDelta(
        visualIndex: Int,
        scaleDelta: CGFloat,
        source: EditableTriShotSource
    ) {
        activeVisualSlot = visualIndex

        let lens = LensSlot.physicalLens(
            atVisualIndex: visualIndex,
            layoutMode: editState.layoutMode,
            reversedSlotOrder: editState.reversedSlotOrder
        )
        let slotImg = source.slotImage(for: lens)
        let normRect = TriShotLayoutSpec.normalizedWindowRect(
            visualIndex: visualIndex,
            frameStyle: editState.frameStyle,
            layoutMode: editState.layoutMode
        )
        let canvasSize = TriShotLayoutSpec.canvasSize(
            for: .compact,
            frameStyle: editState.frameStyle,
            layoutMode: editState.layoutMode
        )

        var adj = editState.cropAdjustments[lens]
        adj.extraZoom = max(
            SlotCropAdjustment.minZoom,
            min(SlotCropAdjustment.maxZoom, adj.extraZoom * Float(scaleDelta))
        )

        let clamped = TriShotCropMath.clampedAdjustment(
            adj,
            rawWidth: Float(slotImg.cgImage.width),
            rawHeight: Float(slotImg.cgImage.height),
            rawIsLandscape: false,
            windowNormRect: normRect,
            canvasSize: canvasSize,
            baseZoomFactor: slotImg.zoomFactor
        )

        guard clamped != editState.cropAdjustments[lens] else { return }
        editState.cropAdjustments[lens] = clamped
        schedulePreviewRender(source: source)
    }

    private func resetSingleSlotCrop(visualIndex: Int, source: EditableTriShotSource) {
        let lens = LensSlot.physicalLens(
            atVisualIndex: visualIndex,
            layoutMode: editState.layoutMode,
            reversedSlotOrder: editState.reversedSlotOrder
        )
        activeVisualSlot = visualIndex
        guard !editState.cropAdjustments[lens].isIdentity else { return }
        lightHaptic.impactOccurred()
        editState.cropAdjustments[lens] = .identity
        schedulePreviewRender(source: source)
    }

    private func reclampAllAdjustments(for source: EditableTriShotSource) {
        let canvasSize = TriShotLayoutSpec.canvasSize(
            for: .compact,
            frameStyle: editState.frameStyle,
            layoutMode: editState.layoutMode
        )
        for lens in LensSlot.allCases {
            let slotImg = source.slotImage(for: lens)
            let normRect = TriShotLayoutSpec.normalizedWindowRect(
                for: lens,
                frameStyle: editState.frameStyle,
                layoutMode: editState.layoutMode,
                reversedSlotOrder: editState.reversedSlotOrder
            )
            editState.cropAdjustments[lens] = TriShotCropMath.clampedAdjustment(
                editState.cropAdjustments[lens],
                rawWidth: Float(slotImg.cgImage.width),
                rawHeight: Float(slotImg.cgImage.height),
                rawIsLandscape: false,
                windowNormRect: normRect,
                canvasSize: canvasSize,
                baseZoomFactor: slotImg.zoomFactor
            )
        }
    }

    private func schedulePreviewRender(source: EditableTriShotSource) {
        let stateSnapshot = editState
        previewRenderDriver.schedule(
            renderer: renderer,
            source: source,
            state: stateSnapshot
        ) { renderedImage in
            self.editedPreviewImage = renderedImage
        }
    }

    private func saveCurrentEdits() {
        guard let source = item.editableSource, !isSavingEdit else { return }
        isSavingEdit = true
        lightHaptic.impactOccurred()

        let stateToSave = editState
        onSaveEdited(source, stateToSave) { result in
            self.isSavingEdit = false
            switch result {
            case .success(let updatedItem):
                self.notifyHaptic.notificationOccurred(.success)
                withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                    self.isEditing = false
                    self.activeVisualSlot = nil
                    self.editedPreviewImage = nil
                }
                if updatedItem.savedToLibrary {
                    self.showSheetToast("已保存精修成片到相册", duration: 2.3)
                } else {
                    self.showSheetToast("已生成精修成片（未开相册权限，可点右上角分享）", duration: 2.8)
                }
            case .failure(let err):
                self.notifyHaptic.notificationOccurred(.error)
                self.showSheetToast(err.localizedDescription, duration: 2.2)
            }
        }
    }

    private func showSheetToast(_ message: String, duration: TimeInterval) {
        sheetToastWorkItem?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            sheetToast = message
        }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) {
                sheetToast = nil
            }
        }
        sheetToastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    // MARK: - Live Photo Press-and-Hold Gesture

    private var livePhotoHoldGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard canPlayLivePreview, !isPressingLive else { return }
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

    // MARK: - AVPlayer Lifecycle

    private func setupPlayerIfNeeded() {
        let mediaURL: URL? = item.isVideo ? item.videoURL : item.livePhotoVideoURL
        guard let mediaURL else { return }

        configurePlaybackAudioSession()

        let avPlayer = AVPlayer(url: mediaURL)
        avPlayer.actionAtItemEnd = .none
        avPlayer.isMuted = false
        player = avPlayer

        if item.isVideo {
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

    // MARK: - Formatting & Share Payload

    private var shareItems: [Any] {
        if item.isVideo, let videoURL = item.videoURL {
            return [videoURL]
        }
        if let data = item.jpegData {
            return [data]
        }
        return [item.fullImage]
    }

    private var headerTitle: String {
        if item.isVideo {
            return "三格同步视频 · \(item.frameStyle.shortTitle)"
        }
        if item.captureMode == .highQuality {
            return item.tier == .tripleCam && !item.usedTeleFallback ? "满血三摄高画质" : "高画质模式"
        }
        if item.isLivePhoto {
            return "实况照片 · \(item.tier.displayBadge)"
        }
        return "\(item.tier.displayBadge) · \(item.frameStyle.shortTitle)"
    }

    private var footerStatusText: String {
        guard item.savedToLibrary else {
            return "尚未写入相册 · 可点击右上角分享保存"
        }
        if item.isVideo {
            return "已保存三格视频至相册 · \(formattedTime)"
        }
        if item.isLivePhoto {
            return "已保存有声实况照片 · LIVE · \(formattedTime)"
        }
        if item.captureMode == .highQuality {
            return "已保存满血高画质至相册 · \(formattedTime)"
        }
        return "已保存至系统相册 · \(formattedTime)"
    }

    private var formattedVideoDuration: String {
        let sec = max(0.0, item.videoDuration ?? 0.0)
        return String(format: "%.1fs", sec)
    }

    private var formattedFileSizeOrDuration: String {
        if item.isVideo {
            if let url = item.videoURL,
               let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let fileSize = attrs[.size] as? Int {
                return formatByteCount(fileSize)
            }
            return formattedVideoDuration
        }
        return formatByteCount(item.jpegData?.count ?? 0)
    }

    private func formatByteCount(_ bytes: Int) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        let kb = max(1, bytes / 1024)
        return "\(kb) KB"
    }

    private var metadataSubtitle: String {
        let stock = item.filmStockBadge
        if item.isVideo {
            return "\(stock) · \(formattedVideoDuration) · \(item.frameStyle.shortTitle)"
        }
        if item.captureMode == .highQuality {
            return "\(stock) · 逐镜原生高清"
        }
        if item.tier == .singleCam {
            return "\(stock) · \(item.pixelWidth) × \(item.pixelHeight)"
        }
        let delta = Int(item.syncDeltaMs.rounded())
        let suffix = item.usedTeleFallback ? " · 防糊裁切" : ""
        return "\(stock) · Δ\(delta)ms\(suffix)"
    }
}
