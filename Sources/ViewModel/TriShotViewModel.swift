import Foundation
import SwiftUI
import Combine
import UIKit
import AVFoundation
import Photos
import CoreMedia
import os

/// Main camera view model coordinating TriShotCaptureEngine, TriShotRenderer,
/// TriShotLivePhotoRecorder, TriShotVideoRecorder, VolumeShutterController,
/// HorizonLevelService, LocationMetadataService, FilmRecipeStore, FilmRollManager,
/// and PhotoLibraryService.
@MainActor
final class TriShotViewModel: ObservableObject {
    @Published var settings = TriShotRenderSettings()
    @Published var status = CaptureStatusSnapshot()
    @Published var latestPhoto: CapturedPhotoItem?
    @Published var isCapturing = false
    @Published var isRecordingLivePhoto = false
    @Published var isRecordingVideo = false
    @Published var isVideoRecordingLocked = false
    @Published var videoRecordingDuration: TimeInterval = 0
    @Published var countdownRemaining: Int? = nil
    @Published var highQualityProgress: HighQualityCaptureProgress?
    @Published var exposureEV: Float = 0.0
    @Published var isAEAFLocked = false
    @Published var shutterFlashVisible = false
    @Published var toastMessage: String?
    @Published var photoPermissionDenied = false
    @Published var shouldPresentDevelopSheet = false

    let renderer = TriShotRenderer()
    let volumeShutterController = VolumeShutterController()
    let horizonLevelService = HorizonLevelService()
    let recipeStore = FilmRecipeStore()
    let filmRollManager = FilmRollManager()
    let darkroomStore = DarkroomArchiveStore()
    let customLUTManager = CustomLUTManager()

    private let captureEngine = TriShotCaptureEngine()
    private let livePhotoRecorder = TriShotLivePhotoRecorder()
    private let videoRecorder = TriShotVideoRecorder()
    private let locationService = LocationMetadataService()

    private let exportQueue = DispatchQueue(label: "com.trishot.export", qos: .userInitiated)
    private var toastDismissWorkItem: DispatchWorkItem?
    private var countdownWorkItem: DispatchWorkItem?

    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let rigidFeedback = UIImpactFeedbackGenerator(style: .rigid)
    private let lightFeedback = UIImpactFeedbackGenerator(style: .light)
    private let selectionFeedback = UISelectionFeedbackGenerator()
    private let notifyFeedback = UINotificationFeedbackGenerator()

    private var isViewActive = false
    private let settingsLock = OSAllocatedUnfairLock(initialState: TriShotRenderSettings())
    private var cancellables: Set<AnyCancellable> = []

    init() {
        var initialSettings = settings
        initialSettings.dateStampText = FocalLengthHelper.quartzDateString()
        initialSettings.cityStampText = locationService.currentCityName
        if let savedLUTID = TriShotRenderSettings.loadSavedCustomLUTID(),
           let savedLUT = customLUTManager.selection(for: savedLUTID) {
            initialSettings.customLUT = savedLUT
        }
        let frozenInitial = initialSettings
        settings = frozenInitial
        settingsLock.withLock { $0 = frozenInitial }

        captureEngine.antiBlurFallbackEnabled = frozenInitial.antiBlurFallbackEnabled
        captureEngine.setSessionProfile(frozenInitial.layoutMode.sessionProfile, completion: nil)
        renderer.updateSettings(frozenInitial)

        recipeStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        filmRollManager.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        darkroomStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        customLUTManager.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        locationService.onCityNameUpdated = { [weak self] city in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.settings.cityStampText != city {
                    self.settings.cityStampText = city
                    self.commitSettingsUpdate()
                }
            }
        }

        captureEngine.onPreviewFrameSet = { [weak self] frameSet in
            guard let self else { return }
            self.renderer.updateLiveFrameSet(frameSet)

            if self.videoRecorder.isRecording {
                self.videoRecorder.ingestFrame(frameSet: frameSet, renderer: self.renderer)
            } else if self.livePhotoRecorder.isActive {
                let currentSettings = self.settingsLock.withLock { $0 }
                self.livePhotoRecorder.ingestFrame(
                    frameSet: frameSet,
                    settings: currentSettings,
                    renderer: self.renderer
                )
            }
        }

        captureEngine.onAudioSampleBuffer = { [weak self] sampleBuffer in
            guard let self else { return }
            if self.videoRecorder.isRecording {
                self.videoRecorder.ingestAudioSampleBuffer(sampleBuffer)
            } else if self.livePhotoRecorder.isActive {
                self.livePhotoRecorder.ingestAudioSampleBuffer(sampleBuffer)
            }
        }

        captureEngine.onStatusChanged = { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.status = snapshot
                self.isAEAFLocked = snapshot.isAEAFLocked
                let computedFocal = FocalLengthHelper.stampText(
                    tier: snapshot.tier,
                    dualHasUltraWide: snapshot.dualHasUltraWide,
                    dualHasTele: snapshot.dualHasTele,
                    nativeTeleZoom: snapshot.nativeTeleZoom,
                    layoutMode: self.settings.layoutMode,
                    reversedSlotOrder: self.settings.reversedSlotOrder
                )
                if self.settings.focalStampText != computedFocal {
                    self.settings.focalStampText = computedFocal
                    self.commitSettingsUpdate()
                }
            }
        }

        videoRecorder.onDurationUpdated = { [weak self] elapsed in
            self?.videoRecordingDuration = elapsed
        }

        volumeShutterController.onShutterTriggered = { [weak self] in
            self?.handleShutterTap()
        }

        refreshPhotoPermissionState()
    }

    func onAppear() {
        isViewActive = true
        impactFeedback.prepare()
        rigidFeedback.prepare()
        lightFeedback.prepare()
        selectionFeedback.prepare()
        notifyFeedback.prepare()

        let today = FocalLengthHelper.quartzDateString()
        if settings.dateStampText != today {
            settings.dateStampText = today
            commitSettingsUpdate()
        }

        refreshPhotoPermissionState()
        if !ProcessInfo.processInfo.arguments.contains("-UITEST_OPEN_SETTINGS") {
            locationService.start()
        }
        captureEngine.start()
        syncAudioAndLivePhotoState()
        syncHorizonLevelState()
    }

    func onDisappear() {
        isViewActive = false
        cancelCountdown()
        if isRecordingVideo {
            videoRecorder.cancelIfRecording()
            isRecordingVideo = false
            isVideoRecordingLocked = false
            videoRecordingDuration = 0
        }
        isAEAFLocked = false
        horizonLevelService.stop()
        locationService.stop()
        volumeShutterController.deactivate()
        livePhotoRecorder.deactivateAndRelease()
        isRecordingLivePhoto = false
        captureEngine.setAudioCaptureDesired(false)
        captureEngine.setTorchEnabled(false)
        captureEngine.stop()
    }

    func refreshPhotoPermissionState() {
        let auth = PhotoLibraryService.addOnlyStatus
        photoPermissionDenied = (auth == .denied || auth == .restricted)
    }

    private func syncAudioAndLivePhotoState() {
        let shouldRunLive = isViewActive && settings.isLivePhotoEffectivelyActive && !filmRollManager.isBlindModeActive
        livePhotoRecorder.setActive(shouldRunLive, frameStyle: settings.frameStyle, layoutMode: settings.layoutMode)

        let wantsVideoAudio = isRecordingVideo && !settings.videoMuteEnabled
        let wantsAudio = isViewActive && (shouldRunLive || wantsVideoAudio)
        volumeShutterController.setRecordingAudioEnabled(wantsAudio)
        captureEngine.setAudioCaptureDesired(wantsAudio)
    }

    private func syncHorizonLevelState() {
        horizonLevelService.setActive(isViewActive && settings.horizonLevelEnabled)
    }

    private func commitSettingsUpdate() {
        let snapshot = settings
        settingsLock.withLock { $0 = snapshot }
        renderer.updateSettings(snapshot)
        syncAudioAndLivePhotoState()
        syncHorizonLevelState()
    }

    private func refreshFocalStampText() {
        settings.focalStampText = FocalLengthHelper.stampText(
            tier: status.tier,
            dualHasUltraWide: status.dualHasUltraWide,
            dualHasTele: status.dualHasTele,
            nativeTeleZoom: status.nativeTeleZoom,
            layoutMode: settings.layoutMode,
            reversedSlotOrder: settings.reversedSlotOrder
        )
    }

    private func requestMicrophoneAccessIfNotDetermined(onResolved: (() -> Void)? = nil) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncAudioAndLivePhotoState()
                    onResolved?()
                }
            }
        default:
            onResolved?()
        }
    }

    // MARK: - Capture Mode & Top Bar Controls

    func selectCaptureMode(_ mode: CaptureMode) {
        guard settings.captureMode != mode else { return }
        guard !isBusy else { return }

        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.captureMode = mode
        mode.save()
        commitSettingsUpdate()

        switch mode {
        case .actionSnap:
            if settings.livePhotoEnabled && !filmRollManager.isBlindModeActive {
                showToast("已切换至抓拍模式（实况照片已就绪）", duration: 1.6)
            } else {
                showToast("抓拍模式 · 零延迟多摄同步", duration: 1.5)
            }
        case .highQuality:
            showToast("高画质模式 · 逐镜满血原生拍摄", duration: 1.7)
        }
    }

    func toggleLivePhoto() {
        if filmRollManager.isBlindModeActive {
            notifyFeedback.notificationOccurred(.warning)
            showToast("胶卷盲拍模式以纯胶片静帧记录", duration: 1.7)
            return
        }
        if settings.captureMode == .highQuality {
            notifyFeedback.notificationOccurred(.warning)
            showToast("高画质模式暂不支持实况照片", duration: 1.8)
            return
        }
        guard !isRecordingLivePhoto && !isRecordingVideo else { return }

        lightFeedback.impactOccurred()
        settings.livePhotoEnabled.toggle()
        TriShotRenderSettings.saveLivePhotoEnabled(settings.livePhotoEnabled)
        commitSettingsUpdate()

        if settings.livePhotoEnabled {
            requestMicrophoneAccessIfNotDetermined()
            showToast("实况照片 LIVE：开启（同步录环境音）", duration: 1.6)
        } else {
            showToast("实况照片 LIVE：关闭", duration: 1.4)
        }
    }

    func toggleTorch() {
        guard status.isTorchSupported else {
            showToast("当前设备不支持补光灯", duration: 1.5)
            return
        }
        lightFeedback.impactOccurred()
        let next = !status.isTorchEnabled
        captureEngine.setTorchEnabled(next)
        showToast(next ? "柔和补光灯：常亮开启" : "补光灯：关闭", duration: 1.4)
    }

    func cycleTimerOption() {
        guard countdownRemaining == nil else {
            cancelCountdown()
            return
        }
        lightFeedback.impactOccurred()
        settings.timerOption = settings.timerOption.next
        commitSettingsUpdate()
        showToast(settings.timerOption.toastTitle, duration: 1.4)
    }

    // MARK: - Camera Shooting Mode (1/2/3-Cam), Layout Mode, Film Preset, Black Mist, Light Leak, City, Subtitle & Recipes

    func selectCameraShootingMode(_ mode: CameraShootingMode, silent: Bool = false) {
        guard settings.cameraShootingMode != mode else { return }
        guard !isBusy else { return }

        let prevProfile = settings.layoutMode.sessionProfile

        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.cameraShootingMode = mode
        mode.save()

        if !mode.availableLayouts.contains(settings.layoutMode) {
            settings.layoutMode = mode.defaultLayout
            settings.layoutMode.save()
        }

        let nextProfile = settings.layoutMode.sessionProfile
        refreshFocalStampText()
        commitSettingsUpdate()

        if prevProfile != nextProfile {
            isAEAFLocked = false
            exposureEV = 0.0
            captureEngine.setSessionProfile(nextProfile) { [weak self] nativeSuccess in
                guard let self else { return }
                if !nativeSuccess {
                    self.notifyFeedback.notificationOccurred(.warning)
                    switch mode {
                    case .dual:
                        self.showToast("当前设备不支持双摄并发，已切换至裁切双画幅", duration: 2.3)
                    case .triple:
                        self.showToast("当前设备镜头不足三摄，已自动启用补位模式", duration: 2.3)
                    case .single:
                        if !silent {
                            self.showToast("拍摄模式：\(mode.fullTitle)", duration: 1.6)
                        }
                    }
                } else if !silent {
                    self.showToast("拍摄模式：\(mode.fullTitle)", duration: 1.6)
                }
            }
        } else if !silent {
            showToast("拍摄模式：\(mode.fullTitle)", duration: 1.6)
        }
    }

    func selectLayoutMode(_ mode: LayoutMode, silent: Bool = false) {
        guard settings.layoutMode != mode else { return }
        guard !isBusy else { return }

        let prevProfile = settings.layoutMode.sessionProfile
        let nextProfile = mode.sessionProfile

        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.layoutMode = mode
        settings.cameraShootingMode = mode.cameraShootingMode
        mode.save()
        mode.cameraShootingMode.save()
        refreshFocalStampText()
        commitSettingsUpdate()

        if prevProfile != nextProfile {
            isAEAFLocked = false
            exposureEV = 0.0
            captureEngine.setSessionProfile(nextProfile) { [weak self] nativeSuccess in
                guard let self else { return }
                if mode.isDualFrontBack && !nativeSuccess {
                    self.notifyFeedback.notificationOccurred(.warning)
                    self.showToast("当前设备不支持前后双摄并发，已回退单摄模式", duration: 2.5)
                } else if !silent {
                    self.showToast("排版模式：\(mode.fullTitle)", duration: 1.6)
                }
            }
        } else if !silent {
            showToast("排版模式：\(mode.fullTitle)", duration: 1.6)
        }
    }

    func selectFilmPreset(_ preset: FilmPreset) {
        guard settings.filmPreset != preset || settings.customLUT != nil else { return }
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.filmPreset = preset
        settings.customLUT = nil
        preset.save()
        TriShotRenderSettings.saveCustomLUTID(nil)
        commitSettingsUpdate()
    }

    func selectCustomLUT(_ item: CustomLUTItem) {
        guard settings.customLUT?.id != item.id else { return }
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.customLUT = item.selection
        TriShotRenderSettings.saveCustomLUTID(item.id)
        commitSettingsUpdate()
    }

    @discardableResult
    func importCustomCubeLUT(from url: URL) -> CustomLUTItem? {
        do {
            let item = try customLUTManager.importCubeFile(from: url)
            settings.customLUT = item.selection
            TriShotRenderSettings.saveCustomLUTID(item.id)
            commitSettingsUpdate()
            notifyFeedback.notificationOccurred(.success)
            showToast("已导入调色：\(item.name)", duration: 2.0)
            return item
        } catch {
            notifyFeedback.notificationOccurred(.error)
            showToast(error.localizedDescription, duration: 2.6)
            return nil
        }
    }

    func deleteCustomLUT(_ item: CustomLUTItem) {
        lightFeedback.impactOccurred()
        let wasActive = (settings.customLUT?.id == item.id)
        customLUTManager.delete(item)
        renderer.evictCustomLUT(id: item.id)
        if wasActive {
            settings.customLUT = nil
            TriShotRenderSettings.saveCustomLUTID(nil)
            commitSettingsUpdate()
        }
        showToast("已删除调色：\(item.name)", duration: 1.5)
    }

    func toggleVideoMute() {
        lightFeedback.impactOccurred()
        settings.videoMuteEnabled.toggle()
        TriShotRenderSettings.saveVideoMuteEnabled(settings.videoMuteEnabled)
        videoRecorder.setAudioMuted(settings.videoMuteEnabled)
        commitSettingsUpdate()

        if isRecordingVideo {
            if settings.videoMuteEnabled {
                showToast("录像已静音（不录入环境音）", duration: 1.6)
            } else if videoRecorder.hasAudioTrackInActiveRecording {
                showToast("已恢复录像收音", duration: 1.5)
            } else {
                showToast("当前为纯视频静音录制，下次录像恢复收音", duration: 2.0)
            }
        } else {
            showToast(settings.videoMuteEnabled ? "视频静音：开启（仅录画面）" : "视频静音：关闭（同步收音）", duration: 1.6)
        }
    }

    func setFilterIntensity(_ intensity: Float) {
        let clamped = max(0.0, min(1.0, intensity))
        guard abs(clamped - settings.filterIntensity) >= 0.005 else { return }
        settings.filterIntensity = clamped
        TriShotRenderSettings.saveFilterIntensity(clamped)
        let snapshot = settings
        settingsLock.withLock { $0 = snapshot }
        renderer.updateSettings(snapshot)
    }

    func setBlackMistStrength(_ strength: Float) {
        let clamped = max(0.0, min(1.0, strength))
        guard abs(clamped - settings.blackMistStrength) >= 0.005 else { return }
        settings.blackMistStrength = clamped
        TriShotRenderSettings.saveBlackMistStrength(clamped)
        let snapshot = settings
        settingsLock.withLock { $0 = snapshot }
        renderer.updateSettings(snapshot)
    }

    func toggleLightLeak() {
        lightFeedback.impactOccurred()
        settings.lightLeakEnabled.toggle()
        if settings.lightLeakEnabled {
            settings.lightLeakSeed = Float((Double(settings.lightLeakSeed) + 0.317).truncatingRemainder(dividingBy: 9.7))
        }
        TriShotRenderSettings.saveLightLeakEnabled(settings.lightLeakEnabled)
        commitSettingsUpdate()
        showToast(settings.lightLeakEnabled ? "胶片随机漏光：开启" : "胶片漏光：关闭", duration: 1.4)
    }

    func selectFrameStyle(_ style: FrameStyle) {
        guard settings.frameStyle != style else { return }
        guard !isRecordingLivePhoto && !isRecordingVideo else { return }
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.frameStyle = style
        style.save()
        commitSettingsUpdate()
        showToast("边框模板：\(style.fullTitle)", duration: 1.5)
    }

    func setReversedSlotOrder(_ reversed: Bool) {
        guard settings.reversedSlotOrder != reversed else { return }
        guard !isRecordingLivePhoto && !isRecordingVideo else { return }
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        settings.reversedSlotOrder = reversed
        TriShotRenderSettings.saveReversedSlotOrder(reversed)
        refreshFocalStampText()
        commitSettingsUpdate()
        showToast("画面顺序：\(settings.layoutMode.orderSummary(reversed: reversed))", duration: 1.7)
    }

    func toggleDateStamp() {
        lightFeedback.impactOccurred()
        settings.dateStampEnabled.toggle()
        TriShotRenderSettings.saveDateStampEnabled(settings.dateStampEnabled)
        commitSettingsUpdate()
        showToast(settings.dateStampEnabled ? "复古日期钢印：开启" : "复古日期钢印：关闭", duration: 1.4)
    }

    func toggleFocalStamp() {
        lightFeedback.impactOccurred()
        settings.focalStampEnabled.toggle()
        TriShotRenderSettings.saveFocalStampEnabled(settings.focalStampEnabled)
        commitSettingsUpdate()
        showToast(settings.focalStampEnabled ? "物理焦段印字：开启" : "物理焦段印字：关闭", duration: 1.4)
    }

    func toggleCityStamp() {
        lightFeedback.impactOccurred()
        settings.cityStampEnabled.toggle()
        TriShotRenderSettings.saveCityStampEnabled(settings.cityStampEnabled)
        commitSettingsUpdate()
        if settings.cityStampEnabled {
            if let city = settings.cityStampText, !city.isEmpty {
                showToast("城市地点印字：开启（\(city)）", duration: 1.6)
            } else {
                showToast("城市地点印字：开启（定位解析中）", duration: 1.6)
            }
        } else {
            showToast("城市地点印字：关闭", duration: 1.4)
        }
    }

    func setCinemaSubtitle(_ rawText: String) {
        let limited = String(rawText.prefix(42))
        guard settings.cinemaSubtitle != limited else { return }
        settings.cinemaSubtitle = limited
        TriShotRenderSettings.saveCinemaSubtitle(limited)
        commitSettingsUpdate()
    }

    func toggleHorizonLevel() {
        lightFeedback.impactOccurred()
        settings.horizonLevelEnabled.toggle()
        TriShotRenderSettings.saveHorizonLevelEnabled(settings.horizonLevelEnabled)
        commitSettingsUpdate()
        showToast(settings.horizonLevelEnabled ? "水平仪参考线：开启" : "水平仪参考线：关闭", duration: 1.4)
    }

    func selectExportSize(_ option: ExportSizeOption) {
        lightFeedback.impactOccurred()
        settings.exportSize = option
        option.save()
        commitSettingsUpdate()
        let dims = option.dimensionText(frameStyle: settings.frameStyle, layoutMode: settings.layoutMode)
        showToast("出图尺寸：\(option.shortTitle) (\(dims))", duration: 1.6)
    }

    func toggleAntiBlurFallback() {
        lightFeedback.impactOccurred()
        settings.antiBlurFallbackEnabled.toggle()
        TriShotRenderSettings.saveAntiBlurFallbackEnabled(settings.antiBlurFallbackEnabled)
        captureEngine.antiBlurFallbackEnabled = settings.antiBlurFallbackEnabled
        commitSettingsUpdate()
        showToast(
            settings.antiBlurFallbackEnabled
                ? "防糊保护：开启（过近/极暗自动切主摄）"
                : "已锁定真长焦（默认优先物理长焦）",
            duration: 1.8
        )
    }

    // MARK: - Personal Film Recipes

    func applyRecipe(_ recipe: FilmRecipe) {
        guard !isBusy else { return }
        selectionFeedback.selectionChanged()

        let prevProfile = settings.layoutMode.sessionProfile
        let nextProfile = recipe.layoutMode.sessionProfile

        settings.filmPreset = recipe.filmPreset
        if let lutID = recipe.customLUTID, let lut = customLUTManager.selection(for: lutID) {
            settings.customLUT = lut
            TriShotRenderSettings.saveCustomLUTID(lut.id)
        } else {
            settings.customLUT = nil
            TriShotRenderSettings.saveCustomLUTID(nil)
        }
        settings.filterIntensity = recipe.filterIntensity
        settings.frameStyle = recipe.frameStyle
        settings.layoutMode = recipe.layoutMode
        settings.cameraShootingMode = recipe.layoutMode.cameraShootingMode
        settings.blackMistStrength = recipe.blackMistStrength
        settings.lightLeakEnabled = recipe.lightLeakEnabled
        settings.dateStampEnabled = recipe.dateStampEnabled
        settings.focalStampEnabled = recipe.focalStampEnabled
        settings.cityStampEnabled = recipe.cityStampEnabled
        settings.reversedSlotOrder = recipe.reversedSlotOrder

        recipe.filmPreset.save()
        TriShotRenderSettings.saveFilterIntensity(recipe.filterIntensity)
        recipe.frameStyle.save()
        recipe.layoutMode.save()
        recipe.layoutMode.cameraShootingMode.save()
        TriShotRenderSettings.saveBlackMistStrength(recipe.blackMistStrength)
        TriShotRenderSettings.saveLightLeakEnabled(recipe.lightLeakEnabled)
        TriShotRenderSettings.saveDateStampEnabled(recipe.dateStampEnabled)
        TriShotRenderSettings.saveFocalStampEnabled(recipe.focalStampEnabled)
        TriShotRenderSettings.saveCityStampEnabled(recipe.cityStampEnabled)
        TriShotRenderSettings.saveReversedSlotOrder(recipe.reversedSlotOrder)

        refreshFocalStampText()
        commitSettingsUpdate()

        if prevProfile != nextProfile {
            isAEAFLocked = false
            exposureEV = 0.0
            captureEngine.setSessionProfile(nextProfile) { [weak self] nativeSuccess in
                guard let self else { return }
                if recipe.layoutMode.isDualFrontBack && !nativeSuccess {
                    self.notifyFeedback.notificationOccurred(.warning)
                    self.showToast("已套用「\(recipe.name)」（当前设备不支持前后并发，已回退单摄）", duration: 2.4)
                } else {
                    self.showToast("已套用配方：\(recipe.name)", duration: 1.7)
                }
            }
        } else {
            showToast("已套用配方：\(recipe.name)", duration: 1.7)
        }
    }

    func saveCurrentAsRecipe(name: String) {
        if let saved = recipeStore.saveCurrentSettings(named: name, from: settings) {
            notifyFeedback.notificationOccurred(.success)
            showToast("已收藏配方：\(saved.name)", duration: 1.7)
        }
    }

    func deleteRecipe(_ recipe: FilmRecipe) {
        lightFeedback.impactOccurred()
        recipeStore.delete(recipe)
        showToast("已删除配方：\(recipe.name)", duration: 1.4)
    }

    // MARK: - Blind Film Roll Mode Controls

    func loadBlindFilmRoll(capacity: Int) {
        guard !isBusy else { return }
        impactFeedback.impactOccurred()
        filmRollManager.loadNewRoll(capacity: capacity)
        syncAudioAndLivePhotoState()
        showToast("已装入 \(capacity) 张胶卷 · 进入盲拍模式", duration: 2.0)
    }

    func ejectBlindFilmRoll() {
        guard !isBusy else { return }
        lightFeedback.impactOccurred()
        filmRollManager.ejectAndClearRoll()
        syncAudioAndLivePhotoState()
        showToast("已退卷退出盲拍模式", duration: 1.6)
    }

    // MARK: - Tap-to-Focus, Long-Press AE/AF Lock & Exposure Compensation

    private func sensorPoint(fromNormalizedViewPoint normalizedViewPoint: CGPoint) -> CGPoint {
        let style = settings.frameStyle
        let layout = settings.layoutMode
        var pt = CGPoint(x: normalizedViewPoint.y, y: 1.0 - normalizedViewPoint.x)

        for visualIndex in 0..<layout.slotCount {
            let rect = TriShotLayoutSpec.normalizedWindowRect(
                visualIndex: visualIndex,
                frameStyle: style,
                layoutMode: layout
            )
            if rect.contains(normalizedViewPoint) {
                let cellU = (normalizedViewPoint.x - rect.minX) / max(0.001, rect.width)
                let cellV = (normalizedViewPoint.y - rect.minY) / max(0.001, rect.height)
                pt = CGPoint(x: cellV, y: 1.0 - cellU)
                break
            }
        }
        return pt
    }

    /// Returns `true` if tap unlocked an existing AE/AF lock instead of starting a new focus tap.
    @discardableResult
    func handleTapToFocus(normalizedViewPoint: CGPoint) -> Bool {
        if isAEAFLocked {
            unlockAEAF(showFeedbackToast: true)
            return true
        }
        let targetSensorPt = sensorPoint(fromNormalizedViewPoint: normalizedViewPoint)
        exposureEV = 0.0
        captureEngine.focusAndExpose(atSensorPoint: targetSensorPt, resetExposureBias: true)
        return false
    }

    func handleLongPressToLockAEAF(normalizedViewPoint: CGPoint) {
        let targetSensorPt = sensorPoint(fromNormalizedViewPoint: normalizedViewPoint)
        exposureEV = 0.0
        isAEAFLocked = true
        impactFeedback.impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.rigidFeedback.impactOccurred(intensity: 0.75)
        }
        captureEngine.lockFocusAndExposure(atSensorPoint: targetSensorPt)
        showToast("AE/AF 已锁定 · 上下滑动可微调曝光", duration: 1.8)
    }

    func unlockAEAF(showFeedbackToast: Bool = true) {
        guard isAEAFLocked else { return }
        lightFeedback.impactOccurred()
        isAEAFLocked = false
        exposureEV = 0.0
        captureEngine.unlockFocusAndExposure()
        if showFeedbackToast {
            showToast("已解除 AE/AF 锁定", duration: 1.3)
        }
    }

    func setExposureEV(_ ev: Float) {
        let clamped = max(-2.0, min(2.0, ev))
        let rounded = (clamped * 20.0).rounded() / 20.0
        guard abs(rounded - exposureEV) >= 0.01 else { return }
        exposureEV = rounded
        captureEngine.setExposureTargetBias(rounded)
    }

    func resetExposureEV() {
        exposureEV = 0.0
        captureEngine.setExposureTargetBias(0.0)
    }

    // MARK: - Unified Shutter & Countdown Dispatch

    var isBusy: Bool {
        isCapturing || isRecordingLivePhoto || isRecordingVideo
    }

    func handleShutterTap() {
        guard !status.authorizationDenied else { return }

        if countdownRemaining != nil {
            cancelCountdown()
            showToast("已取消倒计时", duration: 1.2)
            return
        }

        if filmRollManager.isBlindModeActive && filmRollManager.isRollFull {
            notifyFeedback.notificationOccurred(.warning)
            showToast("本卷胶卷已拍满，即将进入暗房冲洗", duration: 1.8)
            shouldPresentDevelopSheet = true
            return
        }

        guard !isBusy else { return }

        if settings.timerOption != .off {
            startCountdown(seconds: settings.timerOption.rawValue)
        } else {
            executeImmediatePhotoCapture()
        }
    }

    private func startCountdown(seconds: Int) {
        countdownWorkItem?.cancel()
        countdownRemaining = seconds
        lightFeedback.impactOccurred()
        scheduleNextCountdownTick(remaining: seconds)
    }

    private func scheduleNextCountdownTick(remaining: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let next = remaining - 1
            if next <= 0 {
                self.countdownRemaining = nil
                self.countdownWorkItem = nil
                self.executeImmediatePhotoCapture()
            } else {
                self.countdownRemaining = next
                self.lightFeedback.impactOccurred()
                self.scheduleNextCountdownTick(remaining: next)
            }
        }
        countdownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func cancelCountdown() {
        countdownWorkItem?.cancel()
        countdownWorkItem = nil
        countdownRemaining = nil
    }

    private func advanceLightLeakSeedIfNeeded() {
        guard settings.lightLeakEnabled else { return }
        settings.lightLeakSeed = Float((Double(settings.lightLeakSeed) + 0.273).truncatingRemainder(dividingBy: 9.7))
        let snapshot = settings
        settingsLock.withLock { $0 = snapshot }
        renderer.updateSettings(snapshot)
    }

    private func executeImmediatePhotoCapture() {
        guard !isBusy && !status.authorizationDenied else { return }

        switch settings.captureMode {
        case .actionSnap:
            if settings.isLivePhotoEffectivelyActive && !filmRollManager.isBlindModeActive {
                captureLivePhotoActionSnap()
            } else {
                captureStillActionSnap()
            }
        case .highQuality:
            captureHighQualityModePhoto()
        }
    }

    // MARK: - Long-Press Synchronized Movie Recording

    func startVideoRecording() {
        guard !status.authorizationDenied else { return }
        guard !isBusy && countdownRemaining == nil else { return }

        if filmRollManager.isBlindModeActive {
            notifyFeedback.notificationOccurred(.warning)
            showToast("胶卷盲拍模式仅支持拍摄静帧胶片", duration: 1.8)
            return
        }

        let today = FocalLengthHelper.quartzDateString()
        if settings.dateStampText != today {
            settings.dateStampText = today
            let snapshot = settings
            settingsLock.withLock { $0 = snapshot }
            renderer.updateSettings(snapshot)
        }

        isRecordingVideo = true
        isVideoRecordingLocked = false
        videoRecordingDuration = 0
        impactFeedback.impactOccurred()

        if !settings.videoMuteEnabled {
            requestMicrophoneAccessIfNotDetermined()
        }
        syncAudioAndLivePhotoState()

        let activeSettings = settings
        let withAudio = !activeSettings.videoMuteEnabled && (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)

        videoRecorder.startRecording(settings: activeSettings, withAudio: withAudio) { [weak self] result in
            guard let self else { return }
            if case .failure(let err) = result {
                self.isRecordingVideo = false
                self.isVideoRecordingLocked = false
                self.videoRecordingDuration = 0
                self.syncAudioAndLivePhotoState()
                self.notifyFeedback.notificationOccurred(.error)
                self.showToast(err.localizedDescription, duration: 2.0)
            }
        }
    }

    func lockVideoRecording() {
        guard isRecordingVideo, !isVideoRecordingLocked else { return }
        isVideoRecordingLocked = true
        rigidFeedback.impactOccurred(intensity: 0.9)
        notifyFeedback.notificationOccurred(.success)
        showToast("已锁定持续录像 · 点击快门停止", duration: 1.8)
    }

    func stopVideoRecording() {
        guard isRecordingVideo else { return }
        lightFeedback.impactOccurred()

        let captureDate = Date()
        let currentLocation = locationService.currentLocation
        let currentCity = locationService.currentCityName
        let activeTier = status.tier
        let activeExportSize = settings.exportSize
        let activeCaptureMode = settings.captureMode

        videoRecorder.stopRecording { [weak self] result in
            guard let self else { return }
            self.isRecordingVideo = false
            self.isVideoRecordingLocked = false
            self.videoRecordingDuration = 0
            self.syncAudioAndLivePhotoState()

            switch result {
            case .failure(let err):
                self.notifyFeedback.notificationOccurred(.warning)
                self.showToast(err.localizedDescription, duration: 2.0)

            case .success(let recorded):
                // Archive video locally to Darkroom asynchronously
                let filmLabel = recorded.customLUTName ?? recorded.filmPreset.shortTitle
                let filmBadge = recorded.customLUTName.map { CustomLUTSelection.makeBorderBadge(from: $0) } ?? recorded.filmPreset.stockBadge
                self.darkroomStore.archiveVideoAsync(
                    createdAt: captureDate,
                    videoSourceURL: recorded.url,
                    coverImage: recorded.coverImage,
                    duration: recorded.duration,
                    filmLabel: filmLabel,
                    filmStockBadge: filmBadge,
                    frameStyle: recorded.frameStyle,
                    layoutMode: recorded.layoutMode,
                    pixelWidth: recorded.width,
                    pixelHeight: recorded.height,
                    cityName: currentCity,
                    location: currentLocation
                )

                PhotoLibraryService.saveVideo(
                    at: recorded.url,
                    creationDate: captureDate,
                    location: currentLocation
                ) { [weak self] saveResult in
                    Task { @MainActor in
                        guard let self else { return }
                        self.refreshPhotoPermissionState()

                        let savedOK: Bool
                        switch saveResult {
                        case .success:
                            savedOK = true
                            self.notifyFeedback.notificationOccurred(.success)
                        case .failure:
                            savedOK = false
                            self.notifyFeedback.notificationOccurred(.warning)
                        }

                        self.replaceLatestPhoto(
                            CapturedPhotoItem(
                                mediaKind: .video,
                                thumbnail: recorded.thumbnail,
                                fullImage: recorded.coverImage,
                                jpegData: nil,
                                livePhotoVideoURL: nil,
                                videoURL: recorded.url,
                                videoDuration: recorded.duration,
                                pixelWidth: recorded.width,
                                pixelHeight: recorded.height,
                                exportSize: activeExportSize,
                                frameStyle: recorded.frameStyle,
                                layoutMode: recorded.layoutMode,
                                syncDeltaMs: 0,
                                capturedAt: captureDate,
                                savedToLibrary: savedOK,
                                tier: activeTier,
                                usedTeleFallback: false,
                                filmPreset: recorded.filmPreset,
                                customLUTName: recorded.customLUTName,
                                captureMode: activeCaptureMode,
                                editableSource: nil,
                                editState: nil
                            )
                        )

                        let durationText = String(format: "%.1fs", recorded.duration)
                        if savedOK {
                            self.showToast("已保存同步视频 (\(durationText))", duration: 2.4)
                        } else {
                            self.showToast("已录制同步视频 (\(durationText))，点左下角可预览分享", duration: 2.8)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 1. Action Snap (Still with Multi-Frame Denoise + Blind Roll / Normal Save)

    private func captureStillActionSnap() {
        guard let burst = captureEngine.captureSynchronizedBurstFrameSet() else {
            showToast("镜头正在预热，请稍候再拍", duration: 1.5)
            return
        }

        isCapturing = true
        impactFeedback.impactOccurred()
        triggerShutterFlash()

        let activeSettings = settings
        let activeStatus = status
        let activeTier = activeStatus.tier
        let rendererRef = renderer
        let currentLocation = locationService.currentLocation
        let currentCity = locationService.currentCityName
        let isBlindRoll = filmRollManager.isBlindModeActive

        let metadata = ExportMetadata(
            captureDate: burst.primary.captureTime,
            location: currentLocation,
            filmPreset: activeSettings.filmPreset,
            customLUTName: activeSettings.customLUT?.name,
            filterIntensity: activeSettings.filterIntensity,
            frameStyle: activeSettings.frameStyle,
            layoutMode: activeSettings.layoutMode,
            captureMode: .actionSnap,
            focalStampText: activeSettings.focalStampText,
            livePhotoAssetIdentifier: nil
        )

        exportQueue.async { [weak self] in
            guard let self else { return }
            guard let exported = rendererRef.renderExportJPEG(
                burstFrameSet: burst,
                settings: activeSettings,
                metadata: metadata,
                compressionQuality: 0.94
            ) else {
                Task { @MainActor in
                    self.isCapturing = false
                    self.showToast("成片合成失败，请重试", duration: 1.8)
                }
                return
            }

            let deltaMs = burst.primary.deltaMs
            let usedFallback = burst.primary.usedTeleFallback
            let editableSource: EditableTriShotSource? = exported.rawSlots.map { slots in
                EditableTriShotSource(
                    id: UUID(),
                    tele: slots.tele,
                    wide: slots.wide,
                    ultraWide: slots.ultraWide,
                    capturedAt: burst.primary.captureTime,
                    location: currentLocation,
                    cityName: currentCity,
                    tier: activeTier,
                    dualHasUltraWide: activeStatus.dualHasUltraWide,
                    dualHasTele: activeStatus.dualHasTele,
                    nativeTeleZoom: activeStatus.nativeTeleZoom,
                    captureMode: .actionSnap,
                    syncDeltaMs: deltaMs,
                    usedTeleFallback: usedFallback
                )
            }
            let initialEditState = Self.makeInitialEditState(from: activeSettings)

            if isBlindRoll {
                let originalJPEG: Data? = editableSource.flatMap {
                    rendererRef.renderOriginalComparisonJPEG(source: $0, editState: initialEditState, maxWidth: 1200)
                }
                Task { @MainActor in
                    self.isCapturing = false
                    self.advanceLightLeakSeedIfNeeded()
                    self.handleBlindRollExposureSaved(
                        jpegData: exported.jpegData,
                        originalJPEGData: originalJPEG,
                        width: exported.width,
                        height: exported.height,
                        capturedAt: burst.primary.captureTime,
                        location: currentLocation,
                        cityName: currentCity,
                        syncDeltaMs: deltaMs,
                        settings: activeSettings
                    )
                }
                return
            }

            let thumb = Self.makeThumbnail(from: exported.image, maxDimension: 220)

            // Archive asynchronously to Darkroom (renders ungraded comparison JPEG off the shutter critical path)
            self.scheduleDarkroomPhotoArchive(
                createdAt: burst.primary.captureTime,
                isLivePhoto: false,
                jpegData: exported.jpegData,
                liveVideoSourceURL: nil,
                editableSource: editableSource,
                editState: initialEditState,
                filmLabel: activeSettings.effectiveFilmLabel,
                filmStockBadge: activeSettings.effectiveFilmStockBadge,
                frameStyle: activeSettings.frameStyle,
                layoutMode: activeSettings.layoutMode,
                pixelWidth: exported.width,
                pixelHeight: exported.height,
                cityName: currentCity,
                syncDeltaMs: deltaMs,
                location: currentLocation
            )

            PhotoLibraryService.saveJPEG(
                exported.jpegData,
                creationDate: burst.primary.captureTime,
                location: currentLocation
            ) { result in
                Task { @MainActor in
                    self.isCapturing = false
                    self.advanceLightLeakSeedIfNeeded()
                    self.refreshPhotoPermissionState()

                    let savedOK: Bool
                    switch result {
                    case .success:
                        savedOK = true
                        self.notifyFeedback.notificationOccurred(.success)
                    case .failure:
                        savedOK = false
                        self.notifyFeedback.notificationOccurred(.warning)
                    }

                    self.replaceLatestPhoto(
                        CapturedPhotoItem(
                            mediaKind: .photo,
                            thumbnail: thumb,
                            fullImage: exported.image,
                            jpegData: exported.jpegData,
                            livePhotoVideoURL: nil,
                            videoURL: nil,
                            videoDuration: nil,
                            pixelWidth: exported.width,
                            pixelHeight: exported.height,
                            exportSize: activeSettings.exportSize,
                            frameStyle: activeSettings.frameStyle,
                            layoutMode: activeSettings.layoutMode,
                            syncDeltaMs: deltaMs,
                            capturedAt: burst.primary.captureTime,
                            savedToLibrary: savedOK,
                            tier: activeTier,
                            usedTeleFallback: usedFallback,
                            filmPreset: activeSettings.filmPreset,
                            customLUTName: activeSettings.customLUT?.name,
                            captureMode: .actionSnap,
                            editableSource: editableSource,
                            editState: editableSource != nil ? initialEditState : nil
                        )
                    )

                    let roundedDelta = Int(deltaMs.rounded())
                    if savedOK {
                        if activeTier == .dualFrontBack {
                            self.showToast("已保存 · 前后同框（Δ\(roundedDelta)ms）", duration: 2.2)
                        } else if activeTier == .singleCam {
                            self.showToast("已保存 · 单摄成片", duration: 2.2)
                        } else if usedFallback && activeTier == .tripleCam {
                            self.showToast("已保存 · 同步差 \(roundedDelta)ms（防糊裁切）", duration: 2.4)
                        } else {
                            self.showToast("已保存 · 同步差 \(roundedDelta)ms", duration: 2.2)
                        }
                    } else {
                        self.showToast("已拍摄（未开相册权限，点左下角可分享）", duration: 2.8)
                    }
                }
            }
        }
    }

    // MARK: - 2. Action Snap + True Native Live Photo (with Ambient Audio)

    private func captureLivePhotoActionSnap() {
        guard let burst = captureEngine.captureSynchronizedBurstFrameSet() else {
            showToast("镜头正在预热，请稍候再拍", duration: 1.5)
            return
        }

        isCapturing = true
        isRecordingLivePhoto = true
        impactFeedback.impactOccurred()
        triggerShutterFlash()

        let assetID = UUID().uuidString
        let activeSettings = settings
        let activeStatus = status
        let activeTier = activeStatus.tier
        let rendererRef = renderer
        let currentLocation = locationService.currentLocation
        let currentCity = locationService.currentCityName
        let shutterPTS = burst.primary.wide.pts
        let group = DispatchGroup()

        let metadata = ExportMetadata(
            captureDate: burst.primary.captureTime,
            location: currentLocation,
            filmPreset: activeSettings.filmPreset,
            customLUTName: activeSettings.customLUT?.name,
            filterIntensity: activeSettings.filterIntensity,
            frameStyle: activeSettings.frameStyle,
            layoutMode: activeSettings.layoutMode,
            captureMode: .actionSnap,
            focalStampText: activeSettings.focalStampText,
            livePhotoAssetIdentifier: assetID
        )

        final class LiveCaptureBox: @unchecked Sendable {
            var stillResult: ActionSnapExportResult?
            var videoResult: Result<URL, Error>?
        }
        let box = LiveCaptureBox()

        group.enter()
        exportQueue.async {
            box.stillResult = rendererRef.renderExportJPEG(
                burstFrameSet: burst,
                settings: activeSettings,
                metadata: metadata,
                compressionQuality: 0.94
            )
            group.leave()
        }

        group.enter()
        livePhotoRecorder.triggerLivePhotoCapture(
            assetIdentifier: assetID,
            shutterPTS: shutterPTS,
            frameStyle: activeSettings.frameStyle,
            layoutMode: activeSettings.layoutMode
        ) { result in
            box.videoResult = result
            group.leave()
        }

        group.notify(queue: exportQueue) { [weak self] in
            guard let self else { return }
            guard let exported = box.stillResult else {
                if case .success(let movURL) = box.videoResult {
                    try? FileManager.default.removeItem(at: movURL)
                }
                Task { @MainActor in
                    self.isCapturing = false
                    self.isRecordingLivePhoto = false
                    self.showToast("实况照片合成失败，请重试", duration: 2.0)
                }
                return
            }

            let thumb = Self.makeThumbnail(from: exported.image, maxDimension: 220)
            let deltaMs = burst.primary.deltaMs
            let usedFallback = burst.primary.usedTeleFallback
            let editableSource: EditableTriShotSource? = exported.rawSlots.map { slots in
                EditableTriShotSource(
                    id: UUID(),
                    tele: slots.tele,
                    wide: slots.wide,
                    ultraWide: slots.ultraWide,
                    capturedAt: burst.primary.captureTime,
                    location: currentLocation,
                    cityName: currentCity,
                    tier: activeTier,
                    dualHasUltraWide: activeStatus.dualHasUltraWide,
                    dualHasTele: activeStatus.dualHasTele,
                    nativeTeleZoom: activeStatus.nativeTeleZoom,
                    captureMode: .actionSnap,
                    syncDeltaMs: deltaMs,
                    usedTeleFallback: usedFallback
                )
            }

            if case .success(let movURL) = box.videoResult {
                PhotoLibraryService.saveLivePhoto(
                    jpegData: exported.jpegData,
                    videoURL: movURL,
                    creationDate: burst.primary.captureTime,
                    location: currentLocation,
                    keepVideoForPreview: true
                ) { result in
                    Task { @MainActor in
                        self.finishLivePhotoSave(
                            savedResult: result,
                            isLiveSaved: true,
                            previewMovieURL: movURL,
                            exported: exported,
                            thumb: thumb,
                            deltaMs: deltaMs,
                            captureTime: burst.primary.captureTime,
                            activeTier: activeTier,
                            usedFallback: usedFallback,
                            activeSettings: activeSettings,
                            editableSource: editableSource
                        )
                    }
                }
            } else {
                PhotoLibraryService.saveJPEG(
                    exported.jpegData,
                    creationDate: burst.primary.captureTime,
                    location: currentLocation
                ) { result in
                    Task { @MainActor in
                        self.finishLivePhotoSave(
                            savedResult: result,
                            isLiveSaved: false,
                            previewMovieURL: nil,
                            exported: exported,
                            thumb: thumb,
                            deltaMs: deltaMs,
                            captureTime: burst.primary.captureTime,
                            activeTier: activeTier,
                            usedFallback: usedFallback,
                            activeSettings: activeSettings,
                            editableSource: editableSource
                        )
                    }
                }
            }
        }
    }

    private func finishLivePhotoSave(
        savedResult: Result<Void, Error>,
        isLiveSaved: Bool,
        previewMovieURL: URL?,
        exported: ActionSnapExportResult,
        thumb: UIImage,
        deltaMs: Double,
        captureTime: Date,
        activeTier: CaptureTier,
        usedFallback: Bool,
        activeSettings: TriShotRenderSettings,
        editableSource: EditableTriShotSource?
    ) {
        isCapturing = false
        isRecordingLivePhoto = false
        advanceLightLeakSeedIfNeeded()
        refreshPhotoPermissionState()

        let savedOK: Bool
        switch savedResult {
        case .success:
            savedOK = true
            notifyFeedback.notificationOccurred(.success)
        case .failure:
            savedOK = false
            notifyFeedback.notificationOccurred(.warning)
        }

        let initialEditState = Self.makeInitialEditState(from: activeSettings)
        scheduleDarkroomPhotoArchive(
            createdAt: captureTime,
            isLivePhoto: isLiveSaved,
            jpegData: exported.jpegData,
            liveVideoSourceURL: isLiveSaved ? previewMovieURL : nil,
            editableSource: editableSource,
            editState: initialEditState,
            filmLabel: activeSettings.effectiveFilmLabel,
            filmStockBadge: activeSettings.effectiveFilmStockBadge,
            frameStyle: activeSettings.frameStyle,
            layoutMode: activeSettings.layoutMode,
            pixelWidth: exported.width,
            pixelHeight: exported.height,
            cityName: editableSource?.cityName,
            syncDeltaMs: deltaMs,
            location: editableSource?.location
        )

        replaceLatestPhoto(
            CapturedPhotoItem(
                mediaKind: isLiveSaved ? .livePhoto : .photo,
                thumbnail: thumb,
                fullImage: exported.image,
                jpegData: exported.jpegData,
                livePhotoVideoURL: isLiveSaved ? previewMovieURL : nil,
                videoURL: nil,
                videoDuration: nil,
                pixelWidth: exported.width,
                pixelHeight: exported.height,
                exportSize: activeSettings.exportSize,
                frameStyle: activeSettings.frameStyle,
                layoutMode: activeSettings.layoutMode,
                syncDeltaMs: deltaMs,
                capturedAt: captureTime,
                savedToLibrary: savedOK,
                tier: activeTier,
                usedTeleFallback: usedFallback,
                filmPreset: activeSettings.filmPreset,
                customLUTName: activeSettings.customLUT?.name,
                captureMode: .actionSnap,
                editableSource: editableSource,
                editState: editableSource != nil ? initialEditState : nil
            )
        )

        if savedOK {
            if isLiveSaved {
                showToast("已保存实况照片 · LIVE", duration: 2.4)
            } else {
                showToast("已保存静态成片（实况视频已回退）", duration: 2.4)
            }
        } else {
            showToast("已拍摄（未开相册权限，点左下角可分享）", duration: 2.8)
        }
    }

    // MARK: - 3. High-Quality Sequential Mode

    private func captureHighQualityModePhoto() {
        isCapturing = true
        impactFeedback.impactOccurred()

        let activeSettings = settings
        let activeStatus = status
        let rendererRef = renderer
        let currentLocation = locationService.currentLocation
        let currentCity = locationService.currentCityName
        let isBlindRoll = filmRollManager.isBlindModeActive

        captureEngine.captureHighQualityTriplet(
            progress: { [weak self] step in
                Task { @MainActor in
                    self?.highQualityProgress = step
                    self?.lightFeedback.impactOccurred()
                }
            },
            completion: { [weak self] result in
                guard let self else { return }

                Task { @MainActor in
                    self.highQualityProgress = nil
                    self.triggerShutterFlash()
                }

                switch result {
                case .failure(let err):
                    Task { @MainActor in
                        self.isCapturing = false
                        self.notifyFeedback.notificationOccurred(.error)
                        self.showToast(err.localizedDescription, duration: 2.4)
                    }

                case .success(let triplet):
                    let metadata = ExportMetadata(
                        captureDate: triplet.captureTime,
                        location: currentLocation,
                        filmPreset: activeSettings.filmPreset,
                        customLUTName: activeSettings.customLUT?.name,
                        filterIntensity: activeSettings.filterIntensity,
                        frameStyle: activeSettings.frameStyle,
                        layoutMode: activeSettings.layoutMode,
                        captureMode: .highQuality,
                        focalStampText: activeSettings.focalStampText,
                        livePhotoAssetIdentifier: nil
                    )

                    self.exportQueue.async { [weak self] in
                        guard let self else { return }
                        guard let exported = rendererRef.renderHighQualityExportJPEG(
                            triplet: triplet,
                            settings: activeSettings,
                            metadata: metadata,
                            compressionQuality: 0.95
                        ) else {
                            Task { @MainActor in
                                self.isCapturing = false
                                self.showToast("高画质成片合成失败，请重试", duration: 2.0)
                            }
                            return
                        }

                        let editableSource = EditableTriShotSource(
                            id: UUID(),
                            tele: EditableSlotImage(
                                cgImage: triplet.tele.cgImage,
                                zoomFactor: triplet.tele.zoomFactor,
                                exposureGain: triplet.tele.exposureGain,
                                colorBalance: triplet.tele.colorBalance,
                                iso: max(50.0, triplet.tele.iso * 0.45),
                                enableChromaDenoise: triplet.tele.iso > 450.0
                            ),
                            wide: EditableSlotImage(
                                cgImage: triplet.wide.cgImage,
                                zoomFactor: triplet.wide.zoomFactor,
                                exposureGain: triplet.wide.exposureGain,
                                colorBalance: triplet.wide.colorBalance,
                                iso: max(50.0, triplet.wide.iso * 0.45),
                                enableChromaDenoise: triplet.wide.iso > 450.0
                            ),
                            ultraWide: EditableSlotImage(
                                cgImage: triplet.ultraWide.cgImage,
                                zoomFactor: triplet.ultraWide.zoomFactor,
                                exposureGain: triplet.ultraWide.exposureGain,
                                colorBalance: triplet.ultraWide.colorBalance,
                                iso: max(50.0, triplet.ultraWide.iso * 0.45),
                                enableChromaDenoise: triplet.ultraWide.iso > 450.0
                            ),
                            capturedAt: triplet.captureTime,
                            location: currentLocation,
                            cityName: currentCity,
                            tier: triplet.tier,
                            dualHasUltraWide: activeStatus.dualHasUltraWide,
                            dualHasTele: activeStatus.dualHasTele,
                            nativeTeleZoom: activeStatus.nativeTeleZoom,
                            captureMode: .highQuality,
                            syncDeltaMs: 0,
                            usedTeleFallback: triplet.usedFallback
                        )
                        let initialEditState = Self.makeInitialEditState(from: activeSettings)

                        if isBlindRoll {
                            let originalJPEG = rendererRef.renderOriginalComparisonJPEG(
                                source: editableSource,
                                editState: initialEditState,
                                maxWidth: 1200
                            )
                            Task { @MainActor in
                                self.isCapturing = false
                                self.advanceLightLeakSeedIfNeeded()
                                self.handleBlindRollExposureSaved(
                                    jpegData: exported.jpegData,
                                    originalJPEGData: originalJPEG,
                                    width: exported.width,
                                    height: exported.height,
                                    capturedAt: triplet.captureTime,
                                    location: currentLocation,
                                    cityName: currentCity,
                                    syncDeltaMs: 0,
                                    settings: activeSettings
                                )
                            }
                            return
                        }

                        let thumb = Self.makeThumbnail(from: exported.image, maxDimension: 220)

                        self.scheduleDarkroomPhotoArchive(
                            createdAt: triplet.captureTime,
                            isLivePhoto: false,
                            jpegData: exported.jpegData,
                            liveVideoSourceURL: nil,
                            editableSource: editableSource,
                            editState: initialEditState,
                            filmLabel: activeSettings.effectiveFilmLabel,
                            filmStockBadge: activeSettings.effectiveFilmStockBadge,
                            frameStyle: activeSettings.frameStyle,
                            layoutMode: activeSettings.layoutMode,
                            pixelWidth: exported.width,
                            pixelHeight: exported.height,
                            cityName: currentCity,
                            syncDeltaMs: 0,
                            location: currentLocation
                        )

                        PhotoLibraryService.saveJPEG(
                            exported.jpegData,
                            creationDate: triplet.captureTime,
                            location: currentLocation
                        ) { saveResult in
                            Task { @MainActor in
                                self.isCapturing = false
                                self.advanceLightLeakSeedIfNeeded()
                                self.refreshPhotoPermissionState()

                                let savedOK: Bool
                                switch saveResult {
                                case .success:
                                    savedOK = true
                                    self.notifyFeedback.notificationOccurred(.success)
                                case .failure:
                                    savedOK = false
                                    self.notifyFeedback.notificationOccurred(.warning)
                                }

                                self.replaceLatestPhoto(
                                    CapturedPhotoItem(
                                        mediaKind: .photo,
                                        thumbnail: thumb,
                                        fullImage: exported.image,
                                        jpegData: exported.jpegData,
                                        livePhotoVideoURL: nil,
                                        videoURL: nil,
                                        videoDuration: nil,
                                        pixelWidth: exported.width,
                                        pixelHeight: exported.height,
                                        exportSize: activeSettings.exportSize,
                                        frameStyle: activeSettings.frameStyle,
                                        layoutMode: activeSettings.layoutMode,
                                        syncDeltaMs: 0,
                                        capturedAt: triplet.captureTime,
                                        savedToLibrary: savedOK,
                                        tier: triplet.tier,
                                        usedTeleFallback: triplet.usedFallback,
                                        filmPreset: activeSettings.filmPreset,
                                        customLUTName: activeSettings.customLUT?.name,
                                        captureMode: .highQuality,
                                        editableSource: editableSource,
                                        editState: initialEditState
                                    )
                                )

                                if savedOK {
                                    if triplet.tier == .tripleCam && !triplet.usedFallback {
                                        self.showToast("已保存 · 满血三摄高画质", duration: 2.5)
                                    } else {
                                        self.showToast("已保存 · 高画质成片", duration: 2.4)
                                    }
                                } else {
                                    self.showToast("已拍摄（未开相册权限，点左下角可分享）", duration: 2.8)
                                }
                            }
                        }
                    }
                }
            }
        )
    }

    private func handleBlindRollExposureSaved(
        jpegData: Data,
        originalJPEGData: Data?,
        width: Int,
        height: Int,
        capturedAt: Date,
        location: CLLocation?,
        cityName: String?,
        syncDeltaMs: Double,
        settings: TriShotRenderSettings
    ) {
        guard let result = filmRollManager.appendExposure(
            jpegData: jpegData,
            originalJPEGData: originalJPEGData,
            width: width,
            height: height,
            capturedAt: capturedAt,
            location: location,
            cityName: cityName,
            syncDeltaMs: syncDeltaMs,
            preset: settings.filmPreset,
            customLUTName: settings.customLUT?.name,
            frameStyle: settings.frameStyle,
            layoutMode: settings.layoutMode
        ) else {
            notifyFeedback.notificationOccurred(.error)
            showToast("胶卷过片写入失败，请重试", duration: 2.0)
            return
        }

        // Tactile mechanical film-wind double pulse
        rigidFeedback.impactOccurred(intensity: 0.85)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
            self?.lightFeedback.impactOccurred(intensity: 0.65)
        }

        if result.isFull {
            showToast("已过片 · \(result.count)/\(result.capacity) · 本卷已拍满，进入暗房冲洗", duration: 2.4)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.shouldPresentDevelopSheet = true
            }
        } else {
            showToast("已过片 · \(result.count)/\(result.capacity)", duration: 1.6)
        }
    }

    // MARK: - 4. Lossless Post-Capture Re-Render & Save

    func saveEditedPhoto(
        source: EditableTriShotSource,
        editState: TriShotEditState,
        completion: @escaping (Result<CapturedPhotoItem, Error>) -> Void
    ) {
        let rendererRef = renderer
        let currentExportSize = settings.exportSize
        var finalState = editState
        finalState.exportSize = currentExportSize

        exportQueue.async { [weak self] in
            guard let self else { return }
            guard let exported = rendererRef.renderEditedExportJPEG(
                source: source,
                editState: finalState,
                compressionQuality: 0.95
            ) else {
                Task { @MainActor in
                    let err = NSError(
                        domain: "com.trishot.edit",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "精修渲染失败，请重试"]
                    )
                    completion(.failure(err))
                }
                return
            }

            let thumb = Self.makeThumbnail(from: exported.image, maxDimension: 220)

            self.scheduleDarkroomPhotoArchive(
                createdAt: Date(),
                isLivePhoto: false,
                jpegData: exported.jpegData,
                liveVideoSourceURL: nil,
                editableSource: source,
                editState: finalState,
                filmLabel: finalState.effectiveFilmLabel,
                filmStockBadge: finalState.effectiveFilmStockBadge,
                frameStyle: finalState.frameStyle,
                layoutMode: finalState.layoutMode,
                pixelWidth: exported.width,
                pixelHeight: exported.height,
                cityName: source.cityName,
                syncDeltaMs: source.syncDeltaMs,
                location: source.location
            )

            PhotoLibraryService.saveJPEG(
                exported.jpegData,
                creationDate: source.capturedAt,
                location: source.location
            ) { saveResult in
                Task { @MainActor in
                    self.refreshPhotoPermissionState()
                    let savedOK: Bool
                    switch saveResult {
                    case .success:
                        savedOK = true
                        self.notifyFeedback.notificationOccurred(.success)
                    case .failure:
                        savedOK = false
                        self.notifyFeedback.notificationOccurred(.warning)
                    }

                    let updatedItem = CapturedPhotoItem(
                        mediaKind: .photo,
                        thumbnail: thumb,
                        fullImage: exported.image,
                        jpegData: exported.jpegData,
                        livePhotoVideoURL: nil,
                        videoURL: nil,
                        videoDuration: nil,
                        pixelWidth: exported.width,
                        pixelHeight: exported.height,
                        exportSize: finalState.exportSize,
                        frameStyle: finalState.frameStyle,
                        layoutMode: finalState.layoutMode,
                        syncDeltaMs: source.syncDeltaMs,
                        capturedAt: source.capturedAt,
                        savedToLibrary: savedOK,
                        tier: source.tier,
                        usedTeleFallback: source.usedTeleFallback,
                        filmPreset: finalState.filmPreset,
                        customLUTName: finalState.customLUT?.name,
                        captureMode: source.captureMode,
                        editableSource: source,
                        editState: finalState
                    )
                    self.replaceLatestPhoto(updatedItem)
                    completion(.success(updatedItem))
                }
            }
        }
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func showToast(_ text: String, duration: TimeInterval = 1.8) {
        toastDismissWorkItem?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = text
        }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) {
                self?.toastMessage = nil
            }
        }
        toastDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    // MARK: - Helpers

    private func replaceLatestPhoto(_ newItem: CapturedPhotoItem) {
        if let oldLiveURL = latestPhoto?.livePhotoVideoURL, oldLiveURL != newItem.livePhotoVideoURL {
            try? FileManager.default.removeItem(at: oldLiveURL)
        }
        if let oldVideoURL = latestPhoto?.videoURL, oldVideoURL != newItem.videoURL {
            try? FileManager.default.removeItem(at: oldVideoURL)
        }
        if latestPhoto?.editableSource?.id != newItem.editableSource?.id {
            renderer.clearEditTextureCache()
        }
        latestPhoto = newItem
    }

    private nonisolated func scheduleDarkroomPhotoArchive(
        createdAt: Date,
        isLivePhoto: Bool,
        jpegData: Data,
        liveVideoSourceURL: URL?,
        editableSource: EditableTriShotSource?,
        editState: TriShotEditState,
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
        let rendererRef = self.renderer
        let storeRef = self.darkroomStore
        DispatchQueue.global(qos: .utility).async {
            let originalJPEG: Data?
            if let editableSource {
                originalJPEG = rendererRef.renderOriginalComparisonJPEG(
                    source: editableSource,
                    editState: editState,
                    maxWidth: 1200
                )
            } else {
                originalJPEG = nil
            }
            Task { @MainActor in
                storeRef.archivePhotoAsync(
                    createdAt: createdAt,
                    isLivePhoto: isLivePhoto,
                    jpegData: jpegData,
                    originalJPEGData: originalJPEG,
                    liveVideoSourceURL: liveVideoSourceURL,
                    filmLabel: filmLabel,
                    filmStockBadge: filmStockBadge,
                    frameStyle: frameStyle,
                    layoutMode: layoutMode,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    cityName: cityName,
                    syncDeltaMs: syncDeltaMs,
                    location: location
                )
            }
        }
    }

    private nonisolated static func makeInitialEditState(from settings: TriShotRenderSettings) -> TriShotEditState {
        TriShotEditState(
            filmPreset: settings.filmPreset,
            customLUT: settings.customLUT,
            filterIntensity: settings.filterIntensity,
            frameStyle: settings.frameStyle,
            layoutMode: settings.layoutMode,
            blackMistStrength: settings.blackMistStrength,
            lightLeakEnabled: settings.lightLeakEnabled,
            lightLeakSeed: settings.lightLeakSeed,
            dateStampEnabled: settings.dateStampEnabled,
            focalStampEnabled: settings.focalStampEnabled,
            cityStampEnabled: settings.cityStampEnabled,
            cinemaSubtitle: settings.cinemaSubtitle,
            reversedSlotOrder: settings.reversedSlotOrder,
            cropAdjustments: .identity,
            exportSize: settings.exportSize
        )
    }

    private func triggerShutterFlash() {
        shutterFlashVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            withAnimation(.easeOut(duration: 0.18)) {
                self?.shutterFlashVisible = false
            }
        }
    }

    nonisolated private static func makeThumbnail(from image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let scale = min(maxDimension / max(1, size.width), maxDimension / max(1, size.height))
        let targetSize = CGSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}
