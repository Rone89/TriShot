import Foundation
import AVFoundation
import CoreVideo
import CoreMedia
import simd
import os

/// Three-tier concurrent camera capture engine.
/// - Tier 1: True simultaneous 3-lens capture via AVCaptureMultiCamSession (iPhone Pro)
/// - Tier 2: Simultaneous 2-lens capture + UV center crop for missing focal length
/// - Tier 3: Single-lens fallback (1x / 2x / 4x)
final class TriShotCaptureEngine: NSObject {
    // MARK: - Public Callbacks

    /// Invoked on the serial video queue whenever fresh frames are ready for preview.
    var onPreviewFrameSet: ((SynchronizedFrameSet) -> Void)?

    /// Invoked on the serial audio queue whenever microphone PCM samples arrive.
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?

    /// Invoked on the main queue whenever capture status changes.
    var onStatusChanged: ((CaptureStatusSnapshot) -> Void)?

    // MARK: - Private State

    private let sessionQueue = DispatchQueue(label: "com.trishot.capture.session", qos: .userInitiated)
    private let videoOutputQueue = DispatchQueue(label: "com.trishot.capture.video", qos: .userInteractive)
    private let audioOutputQueue = DispatchQueue(label: "com.trishot.capture.audio", qos: .userInitiated)
    private let synchronizer = TriShotFrameSynchronizer()

    private var session: AVCaptureSession?
    private var isConfigured = false

    private var teleDevice: AVCaptureDevice?
    private var wideDevice: AVCaptureDevice?
    private var ultraWideDevice: AVCaptureDevice?

    private var teleOutput: AVCaptureVideoDataOutput?
    private var wideOutput: AVCaptureVideoDataOutput?
    private var ultraWideOutput: AVCaptureVideoDataOutput?

    private var audioInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var audioConnection: AVCaptureConnection?
    private var isAudioCaptureDesired = false

    private var activeTier: CaptureTier = .singleCam
    private var desiredSessionProfile: CaptureSessionProfile = .tripleRear
    private var configuredSessionProfile: CaptureSessionProfile? = nil
    private var frontNeedsShaderMirror = false
    private var dualHasUltraWide = false
    private var dualHasTele = false
    private var nativeTeleZoom: Float = 3.0
    private var targetFPS: Int = 30

    private var pressureObservation: NSKeyValueObservation?
    private var thermalObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var interruptionEndObserver: NSObjectProtocol?
    private var focusResetWorkItem: DispatchWorkItem?
    private var aeafLockCommitWorkItem: DispatchWorkItem?

    private struct LockedExposureBaseline {
        let durationSeconds: Double
        let iso: Float
    }
    private var lockedExposureBaselines: [ObjectIdentifier: LockedExposureBaseline] = [:]

    // Atomic state accessed from video queue & UI
    private var stateLock = os_unfair_lock_s()
    private var _antiBlurEnabled: Bool = false
    private var _teleFallbackActive: Bool = false
    private var _teleFallbackTriggerStart: CFTimeInterval?
    private var _teleFallbackClearStart: CFTimeInterval?
    private var _smoothedTeleGain: Float = 1.0
    private var _smoothedUltraGain: Float = 1.0
    private var _smoothedTeleColorBalance: SIMD3<Float> = SIMD3<Float>(1, 1, 1)
    private var _smoothedUltraColorBalance: SIMD3<Float> = SIMD3<Float>(1, 1, 1)
    private var _currentExposureBias: Float = 0.0
    private var _isAEAFLocked: Bool = false
    private var _isStoppedManually: Bool = false
    private var _isCapturingHighQuality: Bool = false
    private var _torchEnabled: Bool = false
    private var _frameCounter: UInt64 = 0
    private var _lastStatus = CaptureStatusSnapshot()

    // MARK: - Public Interface

    var antiBlurFallbackEnabled: Bool {
        get {
            os_unfair_lock_lock(&stateLock)
            defer { os_unfair_lock_unlock(&stateLock) }
            return _antiBlurEnabled
        }
        set {
            os_unfair_lock_lock(&stateLock)
            _antiBlurEnabled = newValue
            if !newValue {
                _teleFallbackActive = false
                _teleFallbackTriggerStart = nil
                _teleFallbackClearStart = nil
            }
            let currentFallback = _teleFallbackActive
            os_unfair_lock_unlock(&stateLock)
            updateStatus { $0.isTeleFallbackActive = currentFallback }
        }
    }

    func start() {
        os_unfair_lock_lock(&stateLock)
        _isStoppedManually = false
        os_unfair_lock_unlock(&stateLock)
        checkAuthorizationAndStart()
    }

    func stop() {
        os_unfair_lock_lock(&stateLock)
        _isStoppedManually = true
        os_unfair_lock_unlock(&stateLock)

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.focusResetWorkItem?.cancel()
            self.aeafLockCommitWorkItem?.cancel()
            self.lockedExposureBaselines.removeAll()
            self.applyTorchStateLocked(enabled: false)
            if let session = self.session, session.isRunning {
                session.stopRunning()
            }
            self.synchronizer.reset()
            os_unfair_lock_lock(&self.stateLock)
            self._torchEnabled = false
            self._isAEAFLocked = false
            self._currentExposureBias = 0.0
            self._smoothedTeleGain = 1.0
            self._smoothedUltraGain = 1.0
            self._smoothedTeleColorBalance = SIMD3<Float>(1, 1, 1)
            self._smoothedUltraColorBalance = SIMD3<Float>(1, 1, 1)
            os_unfair_lock_unlock(&self.stateLock)
            self.updateStatus {
                $0.isSessionRunning = false
                $0.isTorchEnabled = false
                $0.isAEAFLocked = false
            }
        }
    }

    /// Hot-switches capture hardware between single rear, dual rear, dual front+back, and triple rear profiles.
    /// `completion` receives `true` if the requested camera count/profile succeeded natively, or `false` if hardware forced a fallback.
    func setSessionProfile(_ profile: CaptureSessionProfile, completion: ((Bool) -> Void)? = nil) {
        sessionQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.desiredSessionProfile = profile

            #if targetEnvironment(simulator)
            self.configuredSessionProfile = profile
            self.publishSimulatorStatus(for: profile)
            DispatchQueue.main.async { completion?(true) }
            return
            #else
            guard self.isConfigured else {
                DispatchQueue.main.async { completion?(true) }
                return
            }

            // Already running the desired hardware profile
            if self.configuredSessionProfile == profile {
                DispatchQueue.main.async { completion?(true) }
                return
            }

            let wasRunning = self.session?.isRunning ?? false
            os_unfair_lock_lock(&self.stateLock)
            let wasTorchOn = self._torchEnabled
            self._isAEAFLocked = false
            self._currentExposureBias = 0.0
            self._smoothedTeleGain = 1.0
            self._smoothedUltraGain = 1.0
            self._smoothedTeleColorBalance = SIMD3<Float>(1, 1, 1)
            self._smoothedUltraColorBalance = SIMD3<Float>(1, 1, 1)
            os_unfair_lock_unlock(&self.stateLock)

            self.focusResetWorkItem?.cancel()
            self.aeafLockCommitWorkItem?.cancel()
            self.lockedExposureBaselines.removeAll()
            if wasTorchOn {
                _ = self.applyTorchStateLocked(enabled: false)
            }

            self.teardownCurrentSessionLocked()

            let nativeSuccess = self.configureSession(for: profile)
            self.configuredSessionProfile = profile

            self.registerObservers()
            self.syncAudioPipelineIfNeeded()

            if wasRunning, let newSession = self.session {
                newSession.startRunning()
                if wasTorchOn {
                    let restored = self.applyTorchStateLocked(enabled: true)
                    os_unfair_lock_lock(&self.stateLock)
                    self._torchEnabled = restored
                    os_unfair_lock_unlock(&self.stateLock)
                    self.updateStatus { $0.isTorchEnabled = restored }
                }
                self.updateStatus {
                    $0.isSessionRunning = newSession.isRunning
                    $0.isAEAFLocked = false
                }
            } else {
                self.updateStatus { $0.isAEAFLocked = false }
            }

            DispatchQueue.main.async {
                completion?(nativeSuccess)
            }
            #endif
        }
    }

    /// Safely enables or disables microphone audio capture on the active session.
    /// Silently degrades to silent capture if microphone access is not authorized.
    func setAudioCaptureDesired(_ desired: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.isAudioCaptureDesired = desired
            self.syncAudioPipelineIfNeeded()
        }
    }

    /// Toggles the rear main camera's gentle fill-light torch (level 0.65 to prevent harsh blowout).
    func setTorchEnabled(_ enabled: Bool) {
        os_unfair_lock_lock(&stateLock)
        _torchEnabled = enabled
        os_unfair_lock_unlock(&stateLock)

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let actualState = self.applyTorchStateLocked(enabled: enabled)
            os_unfair_lock_lock(&self.stateLock)
            self._torchEnabled = actualState
            os_unfair_lock_unlock(&self.stateLock)
            self.updateStatus { $0.isTorchEnabled = actualState }
        }
    }

    /// Zero-shutter-lag synchronized triplet lookup for instant still capture.
    func captureSynchronizedFrameSet() -> SynchronizedFrameSet? {
        let snapshot = readSyncParameters()
        return synchronizer.captureSynchronizedFrames(
            tier: activeTier,
            sessionProfile: configuredSessionProfile ?? desiredSessionProfile,
            dualHasUltraWide: dualHasUltraWide,
            dualHasTele: dualHasTele,
            teleFallbackActive: snapshot.fallbackActive,
            teleFallbackZoom: nativeTeleZoom,
            frontNeedsShaderMirror: frontNeedsShaderMirror,
            gains: (snapshot.teleGain, 1.0, snapshot.ultraGain),
            colorBalances: (snapshot.teleColorBalance, SIMD3<Float>(1, 1, 1), snapshot.ultraColorBalance)
        )
    }

    /// Zero-shutter-lag synchronized burst lookup returning the primary triplet plus up to 3
    /// recent history frames per lens (~100-130ms) for anti-ghosting multi-frame denoising.
    func captureSynchronizedBurstFrameSet() -> SynchronizedBurstFrameSet? {
        let snapshot = readSyncParameters()
        return synchronizer.captureSynchronizedBurst(
            tier: activeTier,
            sessionProfile: configuredSessionProfile ?? desiredSessionProfile,
            dualHasUltraWide: dualHasUltraWide,
            dualHasTele: dualHasTele,
            teleFallbackActive: snapshot.fallbackActive,
            teleFallbackZoom: nativeTeleZoom,
            frontNeedsShaderMirror: frontNeedsShaderMirror,
            gains: (snapshot.teleGain, 1.0, snapshot.ultraGain),
            colorBalances: (snapshot.teleColorBalance, SIMD3<Float>(1, 1, 1), snapshot.ultraColorBalance)
        )
    }

    /// Temporarily pauses MultiCam, captures full-resolution photos sequentially across each physical
    /// lens using `.photo` + `.quality` prioritization, immediately resumes MultiCam preview, and
    /// returns the high-resolution images for unified Metal film compositing.
    func captureHighQualityTriplet(
        progress: @escaping (HighQualityCaptureProgress) -> Void,
        completion: @escaping (Result<HighQualityTriplet, Error>) -> Void
    ) {
        os_unfair_lock_lock(&stateLock)
        if _isCapturingHighQuality {
            os_unfair_lock_unlock(&stateLock)
            completion(.failure(HighQualitySequentialCapturer.CaptureError.captureFailed))
            return
        }
        _isCapturingHighQuality = true
        let activeBias = _currentExposureBias
        os_unfair_lock_unlock(&stateLock)

        sessionQueue.async { [weak self] in
            guard let self else {
                completion(.failure(HighQualitySequentialCapturer.CaptureError.cancelled))
                return
            }

            let wasRunning = self.session?.isRunning ?? false
            os_unfair_lock_lock(&self.stateLock)
            let wasTorchOn = self._torchEnabled
            os_unfair_lock_unlock(&self.stateLock)
            if wasTorchOn {
                _ = self.applyTorchStateLocked(enabled: false)
            }
            if let runningSession = self.session, runningSession.isRunning {
                runningSession.stopRunning()
            }
            self.synchronizer.reset()

            let teleLabel = "\(self.formatZoomLabel(self.nativeTeleZoom))长焦"
            let result = HighQualitySequentialCapturer.captureTriplet(
                tier: self.activeTier,
                sessionProfile: self.configuredSessionProfile ?? self.desiredSessionProfile,
                dualHasUltraWide: self.dualHasUltraWide,
                dualHasTele: self.dualHasTele,
                nativeTeleZoom: self.nativeTeleZoom,
                teleLabel: teleLabel,
                exposureBias: activeBias,
                shouldCancel: { [weak self] in
                    guard let self else { return true }
                    os_unfair_lock_lock(&self.stateLock)
                    let stopped = self._isStoppedManually
                    os_unfair_lock_unlock(&self.stateLock)
                    return stopped
                },
                telemetryReader: { [weak self] dev in
                    guard let self else {
                        return LensPhotoTelemetry(iso: dev.iso, effectiveEV: 0, whiteBalance: nil)
                    }
                    return LensPhotoTelemetry(
                        iso: max(25.0, dev.iso),
                        effectiveEV: self.effectiveExposureIndex(for: dev),
                        whiteBalance: self.readWhiteBalanceTemperatureAndTint(for: dev)
                    )
                },
                gainCalculator: { [weak self] refEV, lensEV in
                    self?.computeGentleGain(referenceEV: refEV, lensEV: lensEV) ?? 1.0
                },
                colorBalanceCalculator: { [weak self] refWB, lensWB in
                    self?.computeGentleColorBalance(reference: refWB, lens: lensWB) ?? SIMD3<Float>(1, 1, 1)
                },
                progress: progress
            )

            // Guarantee immediate MultiCam preview restoration before returning control
            os_unfair_lock_lock(&self.stateLock)
            let stoppedManually = self._isStoppedManually
            let latestBias = self._currentExposureBias
            self._isCapturingHighQuality = false
            os_unfair_lock_unlock(&self.stateLock)

            if wasRunning && !stoppedManually, let multiSession = self.session {
                if !multiSession.isRunning {
                    multiSession.startRunning()
                }
                let activeDevices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
                for device in activeDevices {
                    self.applyExposureBias(latestBias, to: device)
                }
                if wasTorchOn {
                    let restored = self.applyTorchStateLocked(enabled: true)
                    os_unfair_lock_lock(&self.stateLock)
                    self._torchEnabled = restored
                    os_unfair_lock_unlock(&self.stateLock)
                    self.updateStatus { $0.isTorchEnabled = restored }
                }
                self.updateStatus { $0.isSessionRunning = multiSession.isRunning }
            }

            completion(result)
        }
    }

    /// Tap-to-focus & meter using raw sensor coordinates (x, y in [0, 1]).
    /// Automatically unlocks any active AE/AF lock and optionally resets exposure compensation back to 0.0 EV.
    func focusAndExpose(atSensorPoint point: CGPoint, resetExposureBias: Bool = true) {
        let clamped = CGPoint(
            x: max(0.05, min(0.95, point.x)),
            y: max(0.05, min(0.95, point.y))
        )
        os_unfair_lock_lock(&stateLock)
        _isAEAFLocked = false
        if resetExposureBias {
            _currentExposureBias = 0.0
        }
        os_unfair_lock_unlock(&stateLock)
        updateStatus { $0.isAEAFLocked = false }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.aeafLockCommitWorkItem?.cancel()
            self.aeafLockCommitWorkItem = nil
            self.lockedExposureBaselines.removeAll()

            let devices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
            for device in devices {
                self.applyFocusAndExposure(
                    device: device,
                    point: clamped,
                    continuous: false,
                    resetBias: resetExposureBias
                )
            }

            self.focusResetWorkItem?.cancel()
            let reset = DispatchWorkItem { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                let stillLocked = self._isAEAFLocked
                os_unfair_lock_unlock(&self.stateLock)
                guard !stillLocked else { return }

                let activeDevices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
                for device in activeDevices {
                    self.applyFocusAndExposure(
                        device: device,
                        point: clamped,
                        continuous: true,
                        resetBias: false
                    )
                }
            }
            self.focusResetWorkItem = reset
            self.sessionQueue.asyncAfter(deadline: .now() + 2.4, execute: reset)
        }
    }

    /// Long-press AE/AF lock: focuses & meters at `point` across all active lenses, cancels
    /// continuous auto-reset, then locks focus & exposure while preserving EV slider fine-tuning.
    func lockFocusAndExposure(atSensorPoint point: CGPoint) {
        let clamped = CGPoint(
            x: max(0.05, min(0.95, point.x)),
            y: max(0.05, min(0.95, point.y))
        )
        os_unfair_lock_lock(&stateLock)
        _isAEAFLocked = true
        _currentExposureBias = 0.0
        os_unfair_lock_unlock(&stateLock)
        updateStatus { $0.isAEAFLocked = true }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.focusResetWorkItem?.cancel()
            self.focusResetWorkItem = nil
            self.aeafLockCommitWorkItem?.cancel()
            self.lockedExposureBaselines.removeAll()

            let devices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
            for device in devices {
                self.applyFocusAndExposure(
                    device: device,
                    point: clamped,
                    continuous: false,
                    resetBias: true
                )
            }

            // Allow ~0.35s for optical AF/AE to settle on the target point, then hard-lock
            let commitWork = DispatchWorkItem { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                let stillLocked = self._isAEAFLocked
                let pendingBias = self._currentExposureBias
                os_unfair_lock_unlock(&self.stateLock)
                guard stillLocked else { return }

                let activeDevices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
                for device in activeDevices {
                    self.commitHardwareAEAFLock(device: device, pendingEVBias: pendingBias)
                }
            }
            self.aeafLockCommitWorkItem = commitWork
            self.sessionQueue.asyncAfter(deadline: .now() + 0.35, execute: commitWork)
        }
    }

    /// Releases AE/AF lock and restores continuous autofocus, auto-exposure, and 0.0 EV bias.
    func unlockFocusAndExposure() {
        os_unfair_lock_lock(&stateLock)
        _isAEAFLocked = false
        _currentExposureBias = 0.0
        os_unfair_lock_unlock(&stateLock)
        updateStatus { $0.isAEAFLocked = false }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.focusResetWorkItem?.cancel()
            self.focusResetWorkItem = nil
            self.aeafLockCommitWorkItem?.cancel()
            self.aeafLockCommitWorkItem = nil
            self.lockedExposureBaselines.removeAll()

            let devices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
            let center = CGPoint(x: 0.5, y: 0.5)
            for device in devices {
                self.applyFocusAndExposure(
                    device: device,
                    point: center,
                    continuous: true,
                    resetBias: true
                )
            }
        }
    }

    /// Applies real-time exposure compensation (EV) synchronously across all active physical lenses.
    /// Works both in normal auto-exposure mode (via `setExposureTargetBias`) and during AE/AF lock
    /// (via smooth custom ISO + shutter duration scaling around the locked baseline).
    func setExposureTargetBias(_ ev: Float) {
        let clampedEV = max(-2.0, min(2.0, ev))
        os_unfair_lock_lock(&stateLock)
        _currentExposureBias = clampedEV
        let locked = _isAEAFLocked
        os_unfair_lock_unlock(&stateLock)

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let devices = [self.wideDevice, self.teleDevice, self.ultraWideDevice].compactMap { $0 }
            for device in devices {
                if locked, let baseline = self.lockedExposureBaselines[ObjectIdentifier(device)] {
                    self.applyLockedExposureDelta(clampedEV, baseline: baseline, to: device)
                } else {
                    self.applyExposureBias(clampedEV, to: device)
                }
            }
        }
    }

    deinit {
        pressureObservation?.invalidate()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        if let interruptionEndObserver { NotificationCenter.default.removeObserver(interruptionEndObserver) }
    }

    // MARK: - Authorization & Lifecycle

    private func checkAuthorizationAndStart() {
        #if targetEnvironment(simulator)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configuredSessionProfile = self.desiredSessionProfile
            self.publishSimulatorStatus(for: self.desiredSessionProfile)
        }
        return
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { [weak self] in
                self?.configureAndRunIfNeeded()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.sessionQueue.async {
                        self.configureAndRunIfNeeded()
                    }
                } else {
                    self.updateStatus {
                        $0.authorizationDenied = true
                        $0.errorMessage = "未获得相机权限，请在系统设置中开启相机访问。"
                    }
                }
            }
        default:
            updateStatus {
                $0.authorizationDenied = true
                $0.errorMessage = "未获得相机权限，请在系统设置中开启相机访问。"
            }
        }
        #endif
    }

    #if targetEnvironment(simulator)
    private func publishSimulatorStatus(for profile: CaptureSessionProfile) {
        switch profile {
        case .singleRear:
            activeTier = .singleCam
            dualHasUltraWide = false
            dualHasTele = false
            updateStatus {
                $0.tier = .singleCam
                $0.dualHasUltraWide = false
                $0.dualHasTele = false
                $0.lensSummary = "1× · 24mm"
                $0.focalStampText = "24mm"
                $0.authorizationDenied = false
                $0.isSessionRunning = false
                $0.errorMessage = nil
            }
        case .dualRear:
            activeTier = .dualCam
            dualHasUltraWide = true
            dualHasTele = false
            updateStatus {
                $0.tier = .dualCam
                $0.dualHasUltraWide = true
                $0.dualHasTele = false
                $0.lensSummary = "0.5× · 1×"
                $0.focalStampText = "24mm · 13mm"
                $0.authorizationDenied = false
                $0.isSessionRunning = false
                $0.errorMessage = nil
            }
        case .dualFrontBack:
            activeTier = .dualFrontBack
            dualHasUltraWide = false
            dualHasTele = true
            updateStatus {
                $0.tier = .dualFrontBack
                $0.dualHasUltraWide = false
                $0.dualHasTele = true
                $0.lensSummary = "后置1× · 前置自拍"
                $0.focalStampText = "24mm · FRONT"
                $0.authorizationDenied = false
                $0.isSessionRunning = false
                $0.errorMessage = nil
            }
        case .tripleRear:
            activeTier = .tripleCam
            dualHasUltraWide = true
            dualHasTele = true
            updateStatus {
                $0.tier = .tripleCam
                $0.dualHasUltraWide = true
                $0.dualHasTele = true
                $0.lensSummary = "0.5× · 1× · 3×"
                $0.focalStampText = "77mm · 24mm · 13mm"
                $0.authorizationDenied = false
                $0.isSessionRunning = false
                $0.errorMessage = nil
            }
        }
    }
    #endif

    private func configureAndRunIfNeeded() {
        if !isConfigured {
            nativeTeleZoom = detectNativeTelephotoZoom()
            _ = configureSession(for: desiredSessionProfile)
            configuredSessionProfile = desiredSessionProfile
            registerObservers()
            isConfigured = true
        }

        if let session, !session.isRunning {
            syncAudioPipelineIfNeeded()
            session.startRunning()
            updateStatus { $0.isSessionRunning = session.isRunning }
        }
    }

    private func teardownCurrentSessionLocked() {
        pressureObservation?.invalidate()
        pressureObservation = nil
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let interruptionEndObserver {
            NotificationCenter.default.removeObserver(interruptionEndObserver)
            self.interruptionEndObserver = nil
        }

        if let existing = session {
            if existing.isRunning {
                existing.stopRunning()
            }
        }

        wideOutput?.setSampleBufferDelegate(nil, queue: nil)
        teleOutput?.setSampleBufferDelegate(nil, queue: nil)
        ultraWideOutput?.setSampleBufferDelegate(nil, queue: nil)
        audioOutput?.setSampleBufferDelegate(nil, queue: nil)

        session = nil
        wideDevice = nil
        teleDevice = nil
        ultraWideDevice = nil
        wideOutput = nil
        teleOutput = nil
        ultraWideOutput = nil
        audioInput = nil
        audioOutput = nil
        audioConnection = nil
        frontNeedsShaderMirror = false
        synchronizer.reset()
    }

    private func detectNativeTelephotoZoom(
        wideDevice: AVCaptureDevice? = nil,
        teleDevice: AVCaptureDevice? = nil
    ) -> Float {
        // 1. Prefer the virtual triple camera's exact switchover zoom factors (e.g. [2, 8] -> 4.0x)
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            let factors = triple.virtualDeviceSwitchOverVideoZoomFactors.map { $0.floatValue }
            if factors.count >= 2, factors[0] > 0 {
                let ratio = factors[1] / factors[0]
                if ratio.isFinite, ratio > 1.2 {
                    return normalizeOpticalZoomRatio(ratio)
                }
            }
        }

        // 2. Fallback: compute real optical zoom ratio from active formats' field of view
        if let wide = wideDevice, let tele = teleDevice {
            let wideFOV = Double(wide.activeFormat.videoFieldOfView)
            let teleFOV = Double(tele.activeFormat.videoFieldOfView)
            if wideFOV > 1.0, wideFOV < 179.0, teleFOV > 1.0, teleFOV < wideFOV {
                let wideRad = wideFOV * .pi / 180.0
                let teleRad = teleFOV * .pi / 180.0
                let ratio = Float(tan(wideRad * 0.5) / tan(teleRad * 0.5))
                if ratio.isFinite, ratio > 1.2 {
                    return normalizeOpticalZoomRatio(ratio)
                }
            }
        }

        return 3.0
    }

    private func normalizeOpticalZoomRatio(_ ratio: Float) -> Float {
        let clamped = max(1.5, min(12.0, ratio))
        let rounded = clamped.rounded()
        if abs(clamped - rounded) < 0.15 {
            return rounded
        }
        return (clamped * 10.0).rounded() / 10.0
    }

    // MARK: - Profile-Driven 1 / 2 / 3-Camera Session Configuration

    @discardableResult
    private func configureSession(for profile: CaptureSessionProfile) -> Bool {
        switch profile {
        case .singleRear:
            setupSingleCamSession(profile: .singleRear)
            return true
        case .dualRear:
            return configureDualRearSession()
        case .dualFrontBack:
            if setupDualFrontBackSession() {
                return true
            }
            setupSingleCamSession(profile: .dualFrontBack)
            return false
        case .tripleRear:
            configureBestAvailableSession()
            return activeTier == .tripleCam
        }
    }

    private func configureDualRearSession() -> Bool {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )

        if AVCaptureMultiCamSession.isMultiCamSupported {
            let deviceSets = discovery.supportedMultiCamDeviceSets

            // Prefer Wide + UltraWide (available on all dual & triple-lens iPhones)
            if let dualUWSet = deviceSets.first(where: { set in
                set.contains(where: { $0.deviceType == .builtInWideAngleCamera }) &&
                set.contains(where: { $0.deviceType == .builtInUltraWideCamera })
            }),
               let wide = dualUWSet.first(where: { $0.deviceType == .builtInWideAngleCamera }),
               let ultra = dualUWSet.first(where: { $0.deviceType == .builtInUltraWideCamera }) {
                if setupMultiCamSession(wide: wide, ultraWide: ultra, tele: nil, isDualRearProfile: true) {
                    return true
                }
            }

            // Fallback dual pair: Wide + Telephoto
            if let dualTeleSet = deviceSets.first(where: { set in
                set.contains(where: { $0.deviceType == .builtInWideAngleCamera }) &&
                set.contains(where: { $0.deviceType == .builtInTelephotoCamera })
            }),
               let wide = dualTeleSet.first(where: { $0.deviceType == .builtInWideAngleCamera }),
               let tele = dualTeleSet.first(where: { $0.deviceType == .builtInTelephotoCamera }) {
                if setupMultiCamSession(wide: wide, ultraWide: nil, tele: tele, isDualRearProfile: true) {
                    return true
                }
            }
        }

        setupSingleCamSession(profile: .dualRear)
        return false
    }

    private func configureBestAvailableSession() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )

        if AVCaptureMultiCamSession.isMultiCamSupported {
            let deviceSets = discovery.supportedMultiCamDeviceSets

            // Tier 1: Look for a MultiCam set containing UltraWide + Wide + Telephoto
            if let tripleSet = deviceSets.first(where: { set in
                set.contains(where: { $0.deviceType == .builtInUltraWideCamera }) &&
                set.contains(where: { $0.deviceType == .builtInWideAngleCamera }) &&
                set.contains(where: { $0.deviceType == .builtInTelephotoCamera })
            }),
               let ultra = tripleSet.first(where: { $0.deviceType == .builtInUltraWideCamera }),
               let wide = tripleSet.first(where: { $0.deviceType == .builtInWideAngleCamera }),
               let tele = tripleSet.first(where: { $0.deviceType == .builtInTelephotoCamera }) {
                if setupMultiCamSession(wide: wide, ultraWide: ultra, tele: tele) {
                    return
                }
            }

            // Tier 2a: Dual-cam with Wide + UltraWide
            if let dualUWSet = deviceSets.first(where: { set in
                set.contains(where: { $0.deviceType == .builtInWideAngleCamera }) &&
                set.contains(where: { $0.deviceType == .builtInUltraWideCamera })
            }),
               let wide = dualUWSet.first(where: { $0.deviceType == .builtInWideAngleCamera }),
               let ultra = dualUWSet.first(where: { $0.deviceType == .builtInUltraWideCamera }) {
                if setupMultiCamSession(wide: wide, ultraWide: ultra, tele: nil) {
                    return
                }
            }

            // Tier 2b: Dual-cam with Wide + Telephoto
            if let dualTeleSet = deviceSets.first(where: { set in
                set.contains(where: { $0.deviceType == .builtInWideAngleCamera }) &&
                set.contains(where: { $0.deviceType == .builtInTelephotoCamera })
            }),
               let wide = dualTeleSet.first(where: { $0.deviceType == .builtInWideAngleCamera }),
               let tele = dualTeleSet.first(where: { $0.deviceType == .builtInTelephotoCamera }) {
                if setupMultiCamSession(wide: wide, ultraWide: nil, tele: tele) {
                    return
                }
            }
        }

        // Tier 3: Single-cam fallback
        setupSingleCamSession(profile: .tripleRear)
    }

    /// Configures simultaneous Rear Wide + Front Selfie MultiCam session for `dualFrontBack` layout.
    /// Automatically applies upright portrait orientation & horizontal mirroring to the front stream.
    private func setupDualFrontBackSession() -> Bool {
        guard AVCaptureMultiCamSession.isMultiCamSupported else { return false }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInTrueDepthCamera],
            mediaType: .video,
            position: .unspecified
        )
        let deviceSets = discovery.supportedMultiCamDeviceSets

        guard let pairSet = deviceSets.first(where: { set in
            set.contains(where: { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }) &&
            set.contains(where: { $0.position == .front && ($0.deviceType == .builtInWideAngleCamera || $0.deviceType == .builtInTrueDepthCamera) })
        }),
              let backWide = pairSet.first(where: { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }),
              let frontCam = pairSet.first(where: { $0.position == .front && $0.deviceType == .builtInWideAngleCamera })
                ?? pairSet.first(where: { $0.position == .front && $0.deviceType == .builtInTrueDepthCamera }) else {
            return false
        }

        let multiSession = AVCaptureMultiCamSession()
        multiSession.automaticallyConfiguresApplicationAudioSession = false
        multiSession.beginConfiguration()

        func attach(
            device: AVCaptureDevice,
            isFront: Bool
        ) -> (output: AVCaptureVideoDataOutput, connection: AVCaptureConnection, shaderMirror: Bool)? {
            guard let input = try? AVCaptureDeviceInput(device: device),
                  multiSession.canAddInput(input) else {
                return nil
            }
            multiSession.addInputWithNoConnections(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            ]
            output.setSampleBufferDelegate(self, queue: videoOutputQueue)
            guard multiSession.canAddOutput(output) else { return nil }
            multiSession.addOutputWithNoConnections(output)

            guard let videoPort = input.ports(
                for: .video,
                sourceDeviceType: device.deviceType,
                sourceDevicePosition: device.position
            ).first else {
                return nil
            }

            let connection = AVCaptureConnection(inputPorts: [videoPort], output: output)
            guard multiSession.canAddConnection(connection) else { return nil }
            multiSession.addConnection(connection)

            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }

            var needsShaderMirror = false
            if isFront {
                if #available(iOS 17.0, *) {
                    if connection.isVideoRotationAngleSupported(90) {
                        connection.videoRotationAngle = 90
                    }
                } else {
                    if connection.isVideoOrientationSupported {
                        connection.videoOrientation = .portrait
                    }
                }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = true
                } else {
                    needsShaderMirror = true
                }
            }

            return (output, connection, needsShaderMirror)
        }

        guard let backAttached = attach(device: backWide, isFront: false),
              let frontAttached = attach(device: frontCam, isFront: true) else {
            multiSession.commitConfiguration()
            return false
        }

        let ladder: [(backW: Int32, frontW: Int32)] = [
            (1920, 1920),
            (1920, 1440),
            (1440, 1440),
            (1440, 1280),
            (1280, 1280),
            (1280, 960),
            (960, 960),
            (640, 640)
        ]

        var negotiated = false
        for step in ladder {
            let backOK = configureFormat(for: backWide, maxWidth: step.backW, multiCamOnly: true, fps: 30)
            let frontOK = configureFormat(for: frontCam, maxWidth: step.frontW, multiCamOnly: true, fps: 30)
            if backOK && frontOK {
                if multiSession.hardwareCost <= 1.0 && multiSession.systemPressureCost <= 1.0 {
                    negotiated = true
                    break
                }
            }
        }

        if !negotiated {
            multiSession.commitConfiguration()
            return false
        }

        negotiateLowLatencyStabilization(
            session: multiSession,
            tele: (frontCam, frontAttached.connection),
            wide: (backWide, backAttached.connection),
            ultraWide: (nil, nil)
        )

        multiSession.commitConfiguration()

        self.session = multiSession
        self.wideDevice = backWide
        self.teleDevice = frontCam
        self.ultraWideDevice = nil
        self.wideOutput = backAttached.output
        self.teleOutput = frontAttached.output
        self.ultraWideOutput = nil
        self.frontNeedsShaderMirror = frontAttached.shaderMirror
        self.activeTier = .dualFrontBack
        self.dualHasUltraWide = false
        self.dualHasTele = true
        self.targetFPS = 30

        let hwCost = multiSession.hardwareCost
        let spCost = multiSession.systemPressureCost
        let focalText = FocalLengthHelper.stampText(
            tier: .dualFrontBack,
            dualHasUltraWide: false,
            dualHasTele: true,
            nativeTeleZoom: self.nativeTeleZoom,
            layoutMode: .dualFrontBack
        )
        let torchSupported = backWide.hasTorch
        updateStatus {
            $0.tier = .dualFrontBack
            $0.dualHasUltraWide = false
            $0.dualHasTele = true
            $0.lensSummary = "后置1× · 前置自拍"
            $0.nativeTeleZoom = self.nativeTeleZoom
            $0.focalStampText = focalText
            $0.currentFPS = 30
            $0.hardwareCost = hwCost
            $0.systemPressureCost = spCost
            $0.isTorchSupported = torchSupported
            $0.isTeleFallbackActive = false
            $0.errorMessage = nil
        }

        return true
    }

    private func setupMultiCamSession(
        wide: AVCaptureDevice,
        ultraWide: AVCaptureDevice?,
        tele: AVCaptureDevice?,
        isDualRearProfile: Bool = false
    ) -> Bool {
        let multiSession = AVCaptureMultiCamSession()
        multiSession.automaticallyConfiguresApplicationAudioSession = false
        multiSession.beginConfiguration()

        // Helper to attach one device with explicit no-auto connections
        func attach(
            device: AVCaptureDevice
        ) -> (output: AVCaptureVideoDataOutput, connection: AVCaptureConnection)? {
            guard let input = try? AVCaptureDeviceInput(device: device),
                  multiSession.canAddInput(input) else {
                return nil
            }
            multiSession.addInputWithNoConnections(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            ]
            output.setSampleBufferDelegate(self, queue: videoOutputQueue)
            guard multiSession.canAddOutput(output) else { return nil }
            multiSession.addOutputWithNoConnections(output)

            guard let videoPort = input.ports(
                for: .video,
                sourceDeviceType: device.deviceType,
                sourceDevicePosition: device.position
            ).first else {
                return nil
            }

            let connection = AVCaptureConnection(inputPorts: [videoPort], output: output)
            guard multiSession.canAddConnection(connection) else { return nil }
            multiSession.addConnection(connection)

            // Start with stabilization off while negotiating the resolution ladder;
            // budget-aware low-latency stabilization is applied right after format negotiation.
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }
            return (output, connection)
        }

        guard let wAttached = attach(device: wide) else {
            multiSession.commitConfiguration()
            return false
        }
        let wOut = wAttached.output
        let wConn = wAttached.connection

        var uOut: AVCaptureVideoDataOutput? = nil
        var uConn: AVCaptureConnection? = nil
        if let ultraWide {
            guard let attached = attach(device: ultraWide) else {
                multiSession.commitConfiguration()
                return false
            }
            uOut = attached.output
            uConn = attached.connection
        }

        var tOut: AVCaptureVideoDataOutput? = nil
        var tConn: AVCaptureConnection? = nil
        if let tele {
            guard let attached = attach(device: tele) else {
                multiSession.commitConfiguration()
                return false
            }
            tOut = attached.output
            tConn = attached.connection
        }

        // Step down resolution ladder until hardwareCost <= 1.0 && systemPressureCost <= 1.0
        let ladder: [(wideW: Int32, auxW: Int32)] = [
            (1920, 1920),
            (1920, 1440),
            (1440, 1440),
            (1440, 1280),
            (1280, 1280),
            (1280, 960),
            (960, 960),
            (640, 640)
        ]

        var negotiated = false
        for step in ladder {
            let wideOK = configureFormat(for: wide, maxWidth: step.wideW, multiCamOnly: true, fps: 30)
            let ultraOK = ultraWide == nil || configureFormat(for: ultraWide!, maxWidth: step.auxW, multiCamOnly: true, fps: 30)
            let teleOK = tele == nil || configureFormat(for: tele!, maxWidth: step.auxW, multiCamOnly: true, fps: 30)

            if wideOK && ultraOK && teleOK {
                if multiSession.hardwareCost <= 1.0 && multiSession.systemPressureCost <= 1.0 {
                    negotiated = true
                    break
                }
            }
        }

        if !negotiated {
            multiSession.commitConfiguration()
            return false
        }

        // Budget-aware low-latency stabilization (.standard, never high-latency cinematicExtended)
        // Priority: 1) Tele + Wide + UltraWide -> 2) Tele + Wide -> 3) Tele only -> 4) All off fallback
        negotiateLowLatencyStabilization(
            session: multiSession,
            tele: (tele, tConn),
            wide: (wide, wConn),
            ultraWide: (ultraWide, uConn)
        )

        // Refine telephoto zoom ratio now that active formats are selected (enables accurate FOV fallback)
        self.nativeTeleZoom = detectNativeTelephotoZoom(wideDevice: wide, teleDevice: tele)

        multiSession.commitConfiguration()

        self.session = multiSession
        self.wideDevice = wide
        self.ultraWideDevice = ultraWide
        self.teleDevice = tele
        self.wideOutput = wOut
        self.ultraWideOutput = uOut
        self.teleOutput = tOut

        if ultraWide != nil && tele != nil {
            self.activeTier = .tripleCam
            self.dualHasUltraWide = true
            self.dualHasTele = true
        } else {
            self.activeTier = .dualCam
            self.dualHasUltraWide = (ultraWide != nil)
            self.dualHasTele = (tele != nil)
        }
        self.targetFPS = 30

        let teleText = formatZoomLabel(nativeTeleZoom)
        let lensSummary: String
        switch activeTier {
        case .tripleCam:
            lensSummary = "0.5× · 1× · \(teleText)"
        case .dualCam:
            if isDualRearProfile {
                lensSummary = dualHasUltraWide ? "0.5× · 1×" : "1× · \(teleText)"
            } else {
                lensSummary = dualHasUltraWide ? "0.5× · 1× · 3×裁切" : "1× · 1.5× · \(teleText)"
            }
        case .dualFrontBack:
            lensSummary = "后置1× · 前置自拍"
        case .singleCam:
            lensSummary = "1× · 2× · 4×"
        }

        let hwCost = multiSession.hardwareCost
        let spCost = multiSession.systemPressureCost
        let focalText = FocalLengthHelper.stampText(
            tier: self.activeTier,
            dualHasUltraWide: self.dualHasUltraWide,
            dualHasTele: self.dualHasTele,
            nativeTeleZoom: self.nativeTeleZoom,
            layoutMode: isDualRearProfile ? .verticalDual : .verticalTri
        )
        let torchSupported = wide.hasTorch
        updateStatus {
            $0.tier = self.activeTier
            $0.dualHasUltraWide = self.dualHasUltraWide
            $0.dualHasTele = self.dualHasTele
            $0.lensSummary = lensSummary
            $0.nativeTeleZoom = self.nativeTeleZoom
            $0.focalStampText = focalText
            $0.currentFPS = 30
            $0.hardwareCost = hwCost
            $0.systemPressureCost = spCost
            $0.isTorchSupported = torchSupported
            $0.errorMessage = nil
        }

        return true
    }

    private func setupSingleCamSession(profile: CaptureSessionProfile = .tripleRear) {
        let fallbackSession = AVCaptureSession()
        fallbackSession.automaticallyConfiguresApplicationAudioSession = false
        fallbackSession.beginConfiguration()

        guard let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else {
            fallbackSession.commitConfiguration()
            updateStatus {
                $0.tier = .singleCam
                $0.lensSummary = "无可用镜头"
                $0.errorMessage = "未检测到后置摄像头。"
            }
            return
        }

        guard let input = try? AVCaptureDeviceInput(device: wide),
              fallbackSession.canAddInput(input) else {
            fallbackSession.commitConfiguration()
            updateStatus {
                $0.tier = .singleCam
                $0.errorMessage = "无法初始化相机输入。"
            }
            return
        }
        fallbackSession.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        ]
        output.setSampleBufferDelegate(self, queue: videoOutputQueue)
        if fallbackSession.canAddOutput(output) {
            fallbackSession.addOutput(output)
        }

        _ = configureFormat(for: wide, maxWidth: 1920, multiCamOnly: false, fps: 30)

        if let connection = output.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = preferredLowLatencyStabilizationMode(
                for: wide,
                connection: connection
            )
        }

        fallbackSession.commitConfiguration()

        self.session = fallbackSession
        self.wideDevice = wide
        self.ultraWideDevice = nil
        self.teleDevice = nil
        self.wideOutput = output
        self.ultraWideOutput = nil
        self.teleOutput = nil
        self.activeTier = .singleCam
        self.dualHasUltraWide = false
        self.dualHasTele = false
        self.targetFPS = 30

        let summary: String
        let focalLayout: LayoutMode
        switch profile {
        case .singleRear:
            summary = "1× · 24mm"
            focalLayout = .singleFrame
        case .dualRear:
            summary = "1× · 2×裁切"
            focalLayout = .verticalDual
        case .dualFrontBack:
            summary = "单摄1×回退"
            focalLayout = .dualFrontBack
        case .tripleRear:
            summary = "1× · 2× · 4×"
            focalLayout = .verticalTri
        }

        let focalText = FocalLengthHelper.stampText(
            tier: .singleCam,
            dualHasUltraWide: false,
            dualHasTele: false,
            nativeTeleZoom: 3.0,
            layoutMode: focalLayout
        )
        let torchSupported = wide.hasTorch
        updateStatus {
            $0.tier = .singleCam
            $0.dualHasUltraWide = false
            $0.dualHasTele = false
            $0.lensSummary = summary
            $0.nativeTeleZoom = 3.0
            $0.focalStampText = focalText
            $0.currentFPS = 30
            $0.hardwareCost = 0
            $0.systemPressureCost = 0
            $0.isTorchSupported = torchSupported
            $0.errorMessage = nil
        }
    }

    // MARK: - MultiCam-Safe Audio Pipeline & Torch Helpers

    private func syncAudioPipelineIfNeeded() {
        guard let session else { return }
        let authorized = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        let shouldAttach = isAudioCaptureDesired && authorized

        if shouldAttach {
            guard audioInput == nil, audioOutput == nil else { return }
            guard let micDevice = AVCaptureDevice.default(for: .audio),
                  let input = try? AVCaptureDeviceInput(device: micDevice) else {
                return
            }

            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: audioOutputQueue)

            session.beginConfiguration()
            var attachedOK = false

            if let multiSession = session as? AVCaptureMultiCamSession {
                if multiSession.canAddInput(input) && multiSession.canAddOutput(output) {
                    multiSession.addInputWithNoConnections(input)
                    multiSession.addOutputWithNoConnections(output)

                    if let audioPort = input.ports.first(where: { $0.mediaType == .audio }) {
                        let conn = AVCaptureConnection(inputPorts: [audioPort], output: output)
                        if multiSession.canAddConnection(conn) {
                            multiSession.addConnection(conn)
                            self.audioInput = input
                            self.audioOutput = output
                            self.audioConnection = conn
                            attachedOK = true
                        }
                    }

                    if !attachedOK {
                        multiSession.removeOutput(output)
                        multiSession.removeInput(input)
                    }
                }
            } else {
                if session.canAddInput(input) && session.canAddOutput(output) {
                    session.addInput(input)
                    session.addOutput(output)
                    self.audioInput = input
                    self.audioOutput = output
                    self.audioConnection = output.connection(with: .audio)
                    attachedOK = true
                }
            }

            session.commitConfiguration()
        } else {
            guard audioInput != nil || audioOutput != nil else { return }
            session.beginConfiguration()
            if let conn = audioConnection {
                session.removeConnection(conn)
            }
            if let output = audioOutput {
                output.setSampleBufferDelegate(nil, queue: nil)
                session.removeOutput(output)
            }
            if let input = audioInput {
                session.removeInput(input)
            }
            session.commitConfiguration()
            audioConnection = nil
            audioOutput = nil
            audioInput = nil
        }
    }

    @discardableResult
    private func applyTorchStateLocked(enabled: Bool) -> Bool {
        guard let device = wideDevice, device.hasTorch else { return false }
        guard device.isTorchAvailable else { return false }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if enabled {
                if device.isTorchModeSupported(.on) {
                    try device.setTorchModeOn(level: 0.65)
                    return true
                }
                return false
            } else {
                if device.isTorchModeSupported(.off) {
                    device.torchMode = .off
                }
                return false
            }
        } catch {
            return device.torchMode == .on
        }
    }

    /// Selects the highest-quality 4:3 full-range 420f format within `maxWidth` that supports `fps`.
    private func configureFormat(
        for device: AVCaptureDevice,
        maxWidth: Int32,
        multiCamOnly: Bool,
        fps: Int
    ) -> Bool {
        let targetFPSDouble = Double(fps)
        let targetAspect: Double = 4.0 / 3.0

        let candidates = device.formats.filter { format in
            if multiCamOnly && !format.isMultiCamSupported { return false }
            let desc = format.formatDescription
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            guard subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return false }

            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            guard dims.width <= maxWidth, dims.width >= 640, dims.height >= 480 else { return false }

            let supportsFPS = format.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= targetFPSDouble + 0.1 && range.maxFrameRate >= targetFPSDouble - 0.1
            }
            return supportsFPS
        }

        // Prefer close-to-4:3 formats, SDR (non-10-bit/non-binned bloat), and highest resolution within ceiling
        let sorted = candidates.sorted { lhs, rhs in
            let lDims = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let rDims = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let lAspectDiff = abs(Double(lDims.width) / Double(lDims.height) - targetAspect)
            let rAspectDiff = abs(Double(rDims.width) / Double(rDims.height) - targetAspect)
            let lIs43 = lAspectDiff < 0.08
            let rIs43 = rAspectDiff < 0.08
            if lIs43 != rIs43 { return lIs43 }

            if lDims.width != rDims.width { return lDims.width > rDims.width }
            if lDims.height != rDims.height { return lDims.height > rDims.height }
            return !lhs.isVideoHDRSupported && rhs.isVideoHDRSupported
        }

        guard let chosen = sorted.first else { return false }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            device.activeFormat = chosen
            let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration

            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isSmoothAutoFocusSupported {
                device.isSmoothAutoFocusEnabled = true
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            return true
        } catch {
            return false
        }
    }

    /// Selects low-latency `.standard` stabilization (falling back to `.auto` or `.off`),
    /// explicitly avoiding high-latency `.cinematicExtended` / `.cinematicExtendedEnhanced`.
    private func preferredLowLatencyStabilizationMode(
        for device: AVCaptureDevice,
        connection: AVCaptureConnection
    ) -> AVCaptureVideoStabilizationMode {
        guard connection.isVideoStabilizationSupported else { return .off }
        if device.activeFormat.isVideoStabilizationModeSupported(.standard) {
            return .standard
        }
        if device.activeFormat.isVideoStabilizationModeSupported(.auto) {
            return .auto
        }
        return .off
    }

    /// Applies low-latency stabilization in strict priority order while guaranteeing
    /// `hardwareCost <= 1.0 && systemPressureCost <= 1.0` so MultiCam never downgrades.
    private func negotiateLowLatencyStabilization(
        session: AVCaptureMultiCamSession,
        tele: (device: AVCaptureDevice?, connection: AVCaptureConnection?),
        wide: (device: AVCaptureDevice, connection: AVCaptureConnection),
        ultraWide: (device: AVCaptureDevice?, connection: AVCaptureConnection?)
    ) {
        let tiers: [(teleOn: Bool, wideOn: Bool, ultraOn: Bool)] = [
            (true, true, true),
            (true, true, false),
            (true, false, false),
            (false, false, false)
        ]

        func apply(_ plan: (teleOn: Bool, wideOn: Bool, ultraOn: Bool)) {
            if let tDev = tele.device, let tConn = tele.connection, tConn.isVideoStabilizationSupported {
                tConn.preferredVideoStabilizationMode = plan.teleOn
                    ? preferredLowLatencyStabilizationMode(for: tDev, connection: tConn)
                    : .off
            }
            if wide.connection.isVideoStabilizationSupported {
                wide.connection.preferredVideoStabilizationMode = plan.wideOn
                    ? preferredLowLatencyStabilizationMode(for: wide.device, connection: wide.connection)
                    : .off
            }
            if let uDev = ultraWide.device, let uConn = ultraWide.connection, uConn.isVideoStabilizationSupported {
                uConn.preferredVideoStabilizationMode = plan.ultraOn
                    ? preferredLowLatencyStabilizationMode(for: uDev, connection: uConn)
                    : .off
            }
        }

        for plan in tiers {
            apply(plan)
            if session.hardwareCost <= 1.0 && session.systemPressureCost <= 1.0 {
                return
            }
        }
        // Final safety fallback: all off
        apply((false, false, false))
    }

    // MARK: - Thermal & System Pressure Throttling

    private func registerObservers() {
        if let wideDevice {
            pressureObservation = wideDevice.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
                self?.handleSystemPressure(level: device.systemPressureState.level)
            }
        }

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleThermalState(ProcessInfo.processInfo.thermalState)
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.updateStatus { $0.isSessionRunning = false }
        }

        interruptionEndObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.sessionQueue.async {
                guard let self, let session = self.session else { return }
                if !session.isRunning {
                    session.startRunning()
                }
                self.updateStatus { $0.isSessionRunning = session.isRunning }
            }
        }
    }

    private func handleSystemPressure(level: AVCaptureDevice.SystemPressureState.Level) {
        let desiredFPS: Int
        let throttled: Bool
        switch level {
        case .nominal, .fair:
            desiredFPS = 30
            throttled = false
        case .serious:
            desiredFPS = 24
            throttled = true
        default:
            desiredFPS = 20
            throttled = true
        }
        applyFrameRate(desiredFPS, throttled: throttled)
    }

    private func handleThermalState(_ state: ProcessInfo.ThermalState) {
        let desiredFPS: Int
        let throttled: Bool
        switch state {
        case .nominal, .fair:
            desiredFPS = 30
            throttled = false
        case .serious:
            desiredFPS = 24
            throttled = true
        case .critical:
            desiredFPS = 20
            throttled = true
        @unknown default:
            desiredFPS = 24
            throttled = true
        }
        applyFrameRate(desiredFPS, throttled: throttled)
    }

    private func applyFrameRate(_ fps: Int, throttled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, fps != self.targetFPS else { return }
            self.targetFPS = fps

            let devices = [self.wideDevice, self.ultraWideDevice, self.teleDevice].compactMap { $0 }
            for device in devices {
                let ranges = device.activeFormat.videoSupportedFrameRateRanges
                let clampedFPS = ranges.first.map { range in
                    max(Int(ceil(range.minFrameRate)), min(fps, Int(floor(range.maxFrameRate))))
                } ?? fps

                let duration = CMTime(value: 1, timescale: CMTimeScale(max(15, clampedFPS)))
                do {
                    try device.lockForConfiguration()
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    device.unlockForConfiguration()
                } catch {
                    continue
                }
            }

            self.updateStatus {
                $0.currentFPS = fps
                $0.isThermalThrottled = throttled
            }
        }
    }

    // MARK: - Focus & Exposure Helpers

    private func applyFocusAndExposure(
        device: AVCaptureDevice,
        point: CGPoint,
        continuous: Bool,
        resetBias: Bool
    ) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
                let mode: AVCaptureDevice.FocusMode = continuous ? .continuousAutoFocus : .autoFocus
                if device.isFocusModeSupported(mode) {
                    device.focusMode = mode
                }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
                let mode: AVCaptureDevice.ExposureMode = continuous ? .continuousAutoExposure : .autoExpose
                if device.isExposureModeSupported(mode) {
                    device.exposureMode = mode
                }
            }
            if resetBias {
                let zeroBias = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, 0.0))
                device.setExposureTargetBias(zeroBias, completionHandler: nil)
            }
        } catch {
            // Ignore transient configuration lock failures
        }
    }

    private func commitHardwareAEAFLock(device: AVCaptureDevice, pendingEVBias: Float) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if device.isFocusModeSupported(.locked) {
                device.focusMode = .locked
            }
            if device.isExposureModeSupported(.locked) {
                device.exposureMode = .locked
            }
            let baseDur = max(1e-5, device.exposureDuration.seconds)
            let baseISO = max(device.activeFormat.minISO, min(device.activeFormat.maxISO, device.iso))
            let baseline = LockedExposureBaseline(durationSeconds: baseDur, iso: baseISO)
            lockedExposureBaselines[ObjectIdentifier(device)] = baseline

            if abs(pendingEVBias) >= 0.02 {
                applyLockedExposureDeltaUnlocked(pendingEVBias, baseline: baseline, to: device)
            }
        } catch {
            // Ignore transient configuration lock failures
        }
    }

    private func applyLockedExposureDelta(_ ev: Float, baseline: LockedExposureBaseline, to device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            applyLockedExposureDeltaUnlocked(ev, baseline: baseline, to: device)
        } catch {
            // Ignore transient configuration lock failures
        }
    }

    private func applyLockedExposureDeltaUnlocked(
        _ ev: Float,
        baseline: LockedExposureBaseline,
        to device: AVCaptureDevice
    ) {
        guard device.isExposureModeSupported(.custom) else {
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, ev))
            device.setExposureTargetBias(clamped, completionHandler: nil)
            return
        }

        let format = device.activeFormat
        let minISO = format.minISO
        let maxISO = format.maxISO
        let minDur = max(1e-5, format.minExposureDuration.seconds)
        let maxDur = min(1.0 / 15.0, max(minDur, format.maxExposureDuration.seconds))

        let factor = pow(2.0, Double(ev))
        let targetProduct = baseline.durationSeconds * Double(baseline.iso) * factor

        // Adjust ISO first around baseline duration, then adjust shutter duration if ISO saturates
        var newDur = max(minDur, min(maxDur, baseline.durationSeconds))
        var desiredISO = targetProduct / newDur
        if desiredISO > Double(maxISO) {
            desiredISO = Double(maxISO)
            newDur = max(minDur, min(maxDur, targetProduct / desiredISO))
        } else if desiredISO < Double(minISO) {
            desiredISO = Double(minISO)
            newDur = max(minDur, min(maxDur, targetProduct / desiredISO))
        }

        let clampedISO = max(minISO, min(maxISO, Float(desiredISO)))
        let cmDuration = CMTime(seconds: newDur, preferredTimescale: 1_000_000_000)
        device.setExposureModeCustom(duration: cmDuration, iso: clampedISO, completionHandler: nil)
    }

    private func applyExposureBias(_ ev: Float, to device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let clamped = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, ev))
            device.setExposureTargetBias(clamped, completionHandler: nil)
        } catch {
            // Ignore transient configuration lock failures
        }
    }

    // MARK: - Anti-Blur & Exposure Consistency Evaluation

    private func evaluateTelemetryIfNeeded() {
        // In dualFrontBack mode, front selfie and rear scenery have independent lighting;
        // skip telephoto anti-blur fallback and cross-lens WB forcing.
        if activeTier == .dualFrontBack {
            return
        }

        let now = CACurrentMediaTime()

        // 1. Evaluate telephoto anti-blur / low-light fallback with hysteresis
        var fallbackChangedTo: Bool? = nil
        if activeTier == .tripleCam || (activeTier == .dualCam && dualHasTele), let tele = teleDevice {
            let maxISO = max(100.0, tele.activeFormat.maxISO)
            let iso = tele.iso
            let durationSec = tele.exposureDuration.seconds
            let lensPos = tele.lensPosition
            let adjustingFocus = tele.isAdjustingFocus

            let isHighISO = iso > min(maxISO * 0.85, 3200.0)
            let isDarkSlowShutter = durationSec > 0.065 && iso > 2200.0
            let isCloseFocusLimit = lensPos.isFinite && lensPos <= 0.04 && !adjustingFocus
            let shouldTrigger = isHighISO || isDarkSlowShutter || isCloseFocusLimit

            os_unfair_lock_lock(&stateLock)
            if _antiBlurEnabled {
                if shouldTrigger {
                    _teleFallbackClearStart = nil
                    if !_teleFallbackActive {
                        if let start = _teleFallbackTriggerStart {
                            if now - start >= 0.35 {
                                _teleFallbackActive = true
                                fallbackChangedTo = true
                            }
                        } else {
                            _teleFallbackTriggerStart = now
                        }
                    }
                } else {
                    _teleFallbackTriggerStart = nil
                    if _teleFallbackActive {
                        if let start = _teleFallbackClearStart {
                            if now - start >= 1.0 {
                                _teleFallbackActive = false
                                fallbackChangedTo = false
                            }
                        } else {
                            _teleFallbackClearStart = now
                        }
                    }
                }
            }
            os_unfair_lock_unlock(&stateLock)
        }

        if let fallbackChangedTo {
            updateStatus { $0.isTeleFallbackActive = fallbackChangedTo }
        }

        // 2. Smoothly align relative exposure luminance and white balance across lenses toward Wide
        guard let wide = wideDevice else { return }
        let wideEV = effectiveExposureIndex(for: wide)
        let wideWB = readWhiteBalanceTemperatureAndTint(for: wide)

        var targetTeleGain: Float = 1.0
        var targetTeleBalance = SIMD3<Float>(1, 1, 1)
        if let tele = teleDevice {
            let teleEV = effectiveExposureIndex(for: tele)
            targetTeleGain = computeGentleGain(referenceEV: wideEV, lensEV: teleEV)
            if let wideWB, let teleWB = readWhiteBalanceTemperatureAndTint(for: tele) {
                targetTeleBalance = computeGentleColorBalance(reference: wideWB, lens: teleWB)
            }
        }

        var targetUltraGain: Float = 1.0
        var targetUltraBalance = SIMD3<Float>(1, 1, 1)
        if let ultra = ultraWideDevice {
            let ultraEV = effectiveExposureIndex(for: ultra)
            targetUltraGain = computeGentleGain(referenceEV: wideEV, lensEV: ultraEV)
            if let wideWB, let ultraWB = readWhiteBalanceTemperatureAndTint(for: ultra) {
                targetUltraBalance = computeGentleColorBalance(reference: wideWB, lens: ultraWB)
            }
        }

        let alpha: Float = 0.08
        os_unfair_lock_lock(&stateLock)
        _smoothedTeleGain += (targetTeleGain - _smoothedTeleGain) * alpha
        _smoothedUltraGain += (targetUltraGain - _smoothedUltraGain) * alpha
        _smoothedTeleColorBalance += (targetTeleBalance - _smoothedTeleColorBalance) * alpha
        _smoothedUltraColorBalance += (targetUltraBalance - _smoothedUltraColorBalance) * alpha
        os_unfair_lock_unlock(&stateLock)
    }

    private func effectiveExposureIndex(for device: AVCaptureDevice) -> Double {
        let duration = max(1e-5, device.exposureDuration.seconds)
        let iso = max(10.0, Double(device.iso))
        let aperture = max(1.0, Double(device.lensAperture))
        // Higher EV means shorter exposure (darker frame for a given scene);
        // lower EV means larger exposureDuration * ISO (brighter frame).
        let rawEV = log2((aperture * aperture) / (duration * iso / 100.0))
        return rawEV - Double(device.exposureTargetOffset)
    }

    private func computeGentleGain(referenceEV: Double, lensEV: Double) -> Float {
        // If lens exposed longer (lensEV < referenceEV), its frame is brighter than Wide -> pull down (< 1.0).
        // If lens exposed shorter (lensEV > referenceEV), its frame is darker than Wide -> lift up (> 1.0).
        let deltaEV = (lensEV - referenceEV) * 0.38
        let clampedEV = max(-0.42, min(0.44, deltaEV))
        let gain = Float(pow(2.0, clampedEV))
        return max(0.75, min(1.35, gain))
    }

    /// Safely converts device-specific white balance gains via chromaticity verification
    /// into unified device-independent temperature (Kelvin) and tint space.
    private func readWhiteBalanceTemperatureAndTint(
        for device: AVCaptureDevice
    ) -> AVCaptureDevice.WhiteBalanceTemperatureAndTintValues? {
        let maxGain = device.maxWhiteBalanceGain
        guard maxGain >= 1.0 else { return nil }

        let raw = device.deviceWhiteBalanceGains
        guard raw.redGain.isFinite, raw.greenGain.isFinite, raw.blueGain.isFinite,
              raw.redGain > 0, raw.greenGain > 0, raw.blueGain > 0 else {
            return nil
        }

        let safeGains = AVCaptureDevice.WhiteBalanceGains(
            redGain: max(1.0, min(maxGain, raw.redGain)),
            greenGain: max(1.0, min(maxGain, raw.greenGain)),
            blueGain: max(1.0, min(maxGain, raw.blueGain))
        )

        let chromaticity = device.chromaticityValues(for: safeGains)
        guard chromaticity.x.isFinite, chromaticity.y.isFinite,
              chromaticity.x > 0.05, chromaticity.x < 0.95,
              chromaticity.y > 0.05, chromaticity.y < 0.95 else {
            return nil
        }

        let tempAndTint = device.temperatureAndTintValues(for: safeGains)
        guard tempAndTint.temperature.isFinite, tempAndTint.tint.isFinite,
              tempAndTint.temperature >= 1500, tempAndTint.temperature <= 15000 else {
            return nil
        }
        return tempAndTint
    }

    /// Converts (ΔTemp, ΔTint) relative to Wide into a luminance-preserving, softly clamped RGB balance vector.
    private func computeGentleColorBalance(
        reference: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues,
        lens: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues
    ) -> SIMD3<Float> {
        let refTemp = max(2000.0, min(12000.0, Double(reference.temperature)))
        let lensTemp = max(2000.0, min(12000.0, Double(lens.temperature)))

        // Perceptually uniform mired shift: positive when Wide is warmer than lens (need R up, B down)
        let rawDeltaMired = (1_000_000.0 / lensTemp) - (1_000_000.0 / refTemp)
        let deltaMired = max(-140.0, min(140.0, rawDeltaMired))

        // Positive deltaTint means Wide is more magenta than lens (need G slightly down, R/B slightly up)
        let deltaTint = max(-70.0, min(70.0, Double(reference.tint - lens.tint)))

        let rRaw = exp(deltaMired * 0.00125 + deltaTint * 0.00072)
        let gRaw = exp(-deltaTint * 0.00160)
        let bRaw = exp(-deltaMired * 0.00145 + deltaTint * 0.00072)

        // Normalize by Rec.709 luminance so white-balance alignment never alters perceived exposure
        let luma = max(0.001, 0.2126 * rRaw + 0.7152 * gRaw + 0.0722 * bRaw)
        let r = Float(max(0.85, min(1.18, rRaw / luma)))
        let g = Float(max(0.85, min(1.18, gRaw / luma)))
        let b = Float(max(0.85, min(1.18, bRaw / luma)))
        return SIMD3<Float>(r, g, b)
    }

    private struct SyncParameters {
        let fallbackActive: Bool
        let teleGain: Float
        let ultraGain: Float
        let teleColorBalance: SIMD3<Float>
        let ultraColorBalance: SIMD3<Float>
    }

    private func readSyncParameters() -> SyncParameters {
        os_unfair_lock_lock(&stateLock)
        defer { os_unfair_lock_unlock(&stateLock) }
        return SyncParameters(
            fallbackActive: _teleFallbackActive,
            teleGain: _smoothedTeleGain,
            ultraGain: _smoothedUltraGain,
            teleColorBalance: _smoothedTeleColorBalance,
            ultraColorBalance: _smoothedUltraColorBalance
        )
    }

    private func updateStatus(_ mutate: @escaping (inout CaptureStatusSnapshot) -> Void) {
        os_unfair_lock_lock(&stateLock)
        mutate(&_lastStatus)
        let copy = _lastStatus
        os_unfair_lock_unlock(&stateLock)

        DispatchQueue.main.async { [weak self] in
            self?.onStatusChanged?(copy)
        }
    }

    private func formatZoomLabel(_ zoom: Float) -> String {
        if abs(zoom.rounded() - zoom) < 0.05 {
            return "\(Int(zoom.rounded()))×"
        }
        return String(format: "%.1f×", zoom)
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate

extension TriShotCaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === audioOutput {
            onAudioSampleBuffer?(sampleBuffer)
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        let slot: LensSlot
        let lensISO: Float
        if output === wideOutput {
            slot = .wide
            lensISO = wideDevice?.iso ?? 100.0
        } else if output === teleOutput {
            slot = .tele
            lensISO = teleDevice?.iso ?? 100.0
        } else if output === ultraWideOutput {
            slot = .ultraWide
            lensISO = ultraWideDevice?.iso ?? 100.0
        } else {
            return
        }

        // Detect YCbCr matrix (BT.601 vs BT.709) per buffer
        let isBT601: Bool
        if let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil),
           let matrixString = attachment as? String {
            isBT601 = (matrixString == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String))
        } else {
            isBT601 = false
        }

        synchronizer.push(slot: slot, pixelBuffer: pixelBuffer, pts: pts, isBT601: isBT601, iso: lensISO)

        // Drive preview refresh and telemetry evaluation from the primary Wide camera clock
        if slot == .wide {
            _frameCounter &+= 1
            if _frameCounter % 3 == 0 {
                evaluateTelemetryIfNeeded()
            }

            let params = readSyncParameters()
            if let frameSet = synchronizer.latestPreviewFrames(
                tier: activeTier,
                sessionProfile: configuredSessionProfile ?? desiredSessionProfile,
                dualHasUltraWide: dualHasUltraWide,
                dualHasTele: dualHasTele,
                teleFallbackActive: params.fallbackActive,
                teleFallbackZoom: nativeTeleZoom,
                frontNeedsShaderMirror: frontNeedsShaderMirror,
                gains: (params.teleGain, 1.0, params.ultraGain),
                colorBalances: (params.teleColorBalance, SIMD3<Float>(1, 1, 1), params.ultraColorBalance)
            ) {
                onPreviewFrameSet?(frameSet)
            }
        }
    }
}
