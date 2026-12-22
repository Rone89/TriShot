import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import simd

/// Telemetry snapshot taken from a physical lens right as a high-quality still photo fires.
struct LensPhotoTelemetry {
    let iso: Float
    let effectiveEV: Double
    let whiteBalance: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?
}

/// Sequential full-resolution still capturer for TriShot's "High Quality" mode.
/// Temporarily opens a dedicated `.photo` preset `AVCaptureSession` + `AVCapturePhotoOutput`
/// (with `.quality` prioritization & high max dimensions so Apple's Photonic Engine / Deep Fusion /
/// Night Mode run at full quality) for each physical rear lens in sequence, then releases hardware
/// cleanly so MultiCam preview can resume immediately.
enum HighQualitySequentialCapturer {
    enum CaptureError: LocalizedError {
        case mainLensUnavailable
        case captureFailed
        case cancelled

        var errorDescription: String? {
            switch self {
            case .mainLensUnavailable: return "无法访问主摄镜头"
            case .captureFailed: return "高画质拍摄失败，请持稳手机重试"
            case .cancelled: return "拍摄已取消"
            }
        }
    }

    private struct LensPlan {
        let slot: LensSlot
        let device: AVCaptureDevice
        let label: String
    }

    private struct SingleLensResult {
        let cgImage: CGImage
        let telemetry: LensPhotoTelemetry
    }

    /// Captures UltraWide -> Wide -> Telephoto sequentially (adapting cleanly to dual/single-cam hardware).
    /// Must be called on the capture engine's serial `sessionQueue` AFTER MultiCam has been stopped.
    static func captureTriplet(
        tier: CaptureTier,
        sessionProfile: CaptureSessionProfile = .tripleRear,
        dualHasUltraWide: Bool,
        dualHasTele: Bool,
        nativeTeleZoom: Float,
        teleLabel: String,
        exposureBias: Float,
        shouldCancel: @escaping () -> Bool,
        telemetryReader: @escaping (AVCaptureDevice) -> LensPhotoTelemetry,
        gainCalculator: @escaping (_ referenceEV: Double, _ lensEV: Double) -> Float,
        colorBalanceCalculator: @escaping (
            _ reference: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues,
            _ lens: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues
        ) -> SIMD3<Float>,
        progress: @escaping (HighQualityCaptureProgress) -> Void
    ) -> Result<HighQualityTriplet, Error> {
        let ultraDev = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        let wideDev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video)
        let teleDev = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        let frontDev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)

        guard let wideDevice = wideDev else {
            return .failure(CaptureError.mainLensUnavailable)
        }

        var plans: [LensPlan] = []
        switch tier {
        case .tripleCam:
            if let ultraDev {
                plans.append(LensPlan(slot: .ultraWide, device: ultraDev, label: "超广角"))
            }
            plans.append(LensPlan(slot: .wide, device: wideDevice, label: "主摄"))
            if let teleDev {
                plans.append(LensPlan(slot: .tele, device: teleDev, label: teleLabel))
            }
        case .dualCam:
            if dualHasUltraWide, let ultraDev {
                plans.append(LensPlan(slot: .ultraWide, device: ultraDev, label: "超广角"))
                plans.append(LensPlan(slot: .wide, device: wideDevice, label: "主摄"))
            } else if dualHasTele, let teleDev {
                plans.append(LensPlan(slot: .wide, device: wideDevice, label: "主摄"))
                plans.append(LensPlan(slot: .tele, device: teleDev, label: teleLabel))
            } else {
                plans.append(LensPlan(slot: .wide, device: wideDevice, label: "主摄"))
            }
        case .dualFrontBack:
            plans.append(LensPlan(slot: .wide, device: wideDevice, label: "后置主摄"))
            if let frontDev {
                plans.append(LensPlan(slot: .tele, device: frontDev, label: "前置自拍"))
            }
        case .singleCam:
            plans.append(LensPlan(slot: .wide, device: wideDevice, label: "主摄"))
        }

        let totalSteps = plans.count
        var results: [LensSlot: SingleLensResult] = [:]

        for (index, plan) in plans.enumerated() {
            if shouldCancel() {
                return .failure(CaptureError.cancelled)
            }

            let stepProgress = HighQualityCaptureProgress(
                currentStep: index + 1,
                totalSteps: totalSteps,
                lensTitle: plan.label
            )
            DispatchQueue.main.async {
                progress(stepProgress)
            }

            if let captured = captureSingleLens(
                device: plan.device,
                exposureBias: exposureBias,
                telemetryReader: telemetryReader
            ) {
                results[plan.slot] = captured
            }
        }

        if shouldCancel() {
            return .failure(CaptureError.cancelled)
        }

        guard let wideResult = results[.wide] else {
            return .failure(CaptureError.captureFailed)
        }

        let neutral = SIMD3<Float>(1, 1, 1)
        let wideEV = wideResult.telemetry.effectiveEV
        let wideWB = wideResult.telemetry.whiteBalance

        let teleSlot: HighQualitySlotImage
        let wideSlot: HighQualitySlotImage
        let ultraSlot: HighQualitySlotImage
        var usedFallback = false

        switch tier {
        case .tripleCam:
            wideSlot = HighQualitySlotImage(
                cgImage: wideResult.cgImage,
                zoomFactor: 1.0,
                exposureGain: 1.0,
                colorBalance: neutral,
                iso: wideResult.telemetry.iso,
                isCroppedFallback: false
            )

            if let tRes = results[.tele] {
                let gain = gainCalculator(wideEV, tRes.telemetry.effectiveEV)
                let cb = (wideWB != nil && tRes.telemetry.whiteBalance != nil)
                    ? colorBalanceCalculator(wideWB!, tRes.telemetry.whiteBalance!)
                    : neutral
                teleSlot = HighQualitySlotImage(
                    cgImage: tRes.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: gain,
                    colorBalance: cb,
                    iso: tRes.telemetry.iso,
                    isCroppedFallback: false
                )
            } else {
                usedFallback = true
                teleSlot = HighQualitySlotImage(
                    cgImage: wideResult.cgImage,
                    zoomFactor: max(1.5, nativeTeleZoom),
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: wideResult.telemetry.iso,
                    isCroppedFallback: true
                )
            }

            if let uRes = results[.ultraWide] {
                let gain = gainCalculator(wideEV, uRes.telemetry.effectiveEV)
                let cb = (wideWB != nil && uRes.telemetry.whiteBalance != nil)
                    ? colorBalanceCalculator(wideWB!, uRes.telemetry.whiteBalance!)
                    : neutral
                ultraSlot = HighQualitySlotImage(
                    cgImage: uRes.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: gain,
                    colorBalance: cb,
                    iso: uRes.telemetry.iso,
                    isCroppedFallback: false
                )
            } else {
                usedFallback = true
                ultraSlot = HighQualitySlotImage(
                    cgImage: wideResult.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: wideResult.telemetry.iso,
                    isCroppedFallback: true
                )
            }

        case .dualCam:
            if dualHasUltraWide, let uRes = results[.ultraWide] {
                let gain = gainCalculator(wideEV, uRes.telemetry.effectiveEV)
                let cb = (wideWB != nil && uRes.telemetry.whiteBalance != nil)
                    ? colorBalanceCalculator(wideWB!, uRes.telemetry.whiteBalance!)
                    : neutral
                usedFallback = (sessionProfile != .dualRear)
                teleSlot = HighQualitySlotImage(
                    cgImage: wideResult.cgImage,
                    zoomFactor: 3.0,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: wideResult.telemetry.iso,
                    isCroppedFallback: true
                )
                wideSlot = HighQualitySlotImage(
                    cgImage: wideResult.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: wideResult.telemetry.iso,
                    isCroppedFallback: false
                )
                ultraSlot = HighQualitySlotImage(
                    cgImage: uRes.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: gain,
                    colorBalance: cb,
                    iso: uRes.telemetry.iso,
                    isCroppedFallback: false
                )
            } else if dualHasTele, let tRes = results[.tele] {
                let gain = gainCalculator(wideEV, tRes.telemetry.effectiveEV)
                let cb = (wideWB != nil && tRes.telemetry.whiteBalance != nil)
                    ? colorBalanceCalculator(wideWB!, tRes.telemetry.whiteBalance!)
                    : neutral
                if sessionProfile == .dualRear {
                    let nativeTele = HighQualitySlotImage(
                        cgImage: tRes.cgImage,
                        zoomFactor: 1.0,
                        exposureGain: gain,
                        colorBalance: cb,
                        iso: tRes.telemetry.iso,
                        isCroppedFallback: false
                    )
                    let nativeWide = HighQualitySlotImage(
                        cgImage: wideResult.cgImage,
                        zoomFactor: 1.0,
                        exposureGain: 1.0,
                        colorBalance: neutral,
                        iso: wideResult.telemetry.iso,
                        isCroppedFallback: false
                    )
                    teleSlot = nativeTele
                    wideSlot = nativeTele
                    ultraSlot = nativeWide
                } else {
                    usedFallback = true
                    teleSlot = HighQualitySlotImage(
                        cgImage: tRes.cgImage,
                        zoomFactor: 1.0,
                        exposureGain: gain,
                        colorBalance: cb,
                        iso: tRes.telemetry.iso,
                        isCroppedFallback: false
                    )
                    wideSlot = HighQualitySlotImage(
                        cgImage: wideResult.cgImage,
                        zoomFactor: 1.5,
                        exposureGain: 1.0,
                        colorBalance: neutral,
                        iso: wideResult.telemetry.iso,
                        isCroppedFallback: true
                    )
                    ultraSlot = HighQualitySlotImage(
                        cgImage: wideResult.cgImage,
                        zoomFactor: 1.0,
                        exposureGain: 1.0,
                        colorBalance: neutral,
                        iso: wideResult.telemetry.iso,
                        isCroppedFallback: true
                    )
                }
            } else {
                usedFallback = true
                teleSlot = HighQualitySlotImage(cgImage: wideResult.cgImage, zoomFactor: 4.0, exposureGain: 1.0, colorBalance: neutral, iso: wideResult.telemetry.iso, isCroppedFallback: true)
                wideSlot = HighQualitySlotImage(cgImage: wideResult.cgImage, zoomFactor: 2.0, exposureGain: 1.0, colorBalance: neutral, iso: wideResult.telemetry.iso, isCroppedFallback: true)
                ultraSlot = HighQualitySlotImage(cgImage: wideResult.cgImage, zoomFactor: 1.0, exposureGain: 1.0, colorBalance: neutral, iso: wideResult.telemetry.iso, isCroppedFallback: true)
            }

        case .dualFrontBack:
            wideSlot = HighQualitySlotImage(
                cgImage: wideResult.cgImage,
                zoomFactor: 1.0,
                exposureGain: 1.0,
                colorBalance: neutral,
                iso: wideResult.telemetry.iso,
                isCroppedFallback: false
            )
            if let frontRes = results[.tele] {
                teleSlot = HighQualitySlotImage(
                    cgImage: frontRes.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: frontRes.telemetry.iso,
                    isCroppedFallback: false
                )
            } else {
                usedFallback = true
                teleSlot = HighQualitySlotImage(
                    cgImage: wideResult.cgImage,
                    zoomFactor: 1.5,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: wideResult.telemetry.iso,
                    isCroppedFallback: true
                )
            }
            ultraSlot = wideSlot

        case .singleCam:
            if sessionProfile == .singleRear {
                let nativeWide = HighQualitySlotImage(
                    cgImage: wideResult.cgImage,
                    zoomFactor: 1.0,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    iso: wideResult.telemetry.iso,
                    isCroppedFallback: false
                )
                teleSlot = nativeWide
                wideSlot = nativeWide
                ultraSlot = nativeWide
            } else {
                usedFallback = true
                teleSlot = HighQualitySlotImage(cgImage: wideResult.cgImage, zoomFactor: 4.0, exposureGain: 1.0, colorBalance: neutral, iso: wideResult.telemetry.iso, isCroppedFallback: true)
                wideSlot = HighQualitySlotImage(cgImage: wideResult.cgImage, zoomFactor: 2.0, exposureGain: 1.0, colorBalance: neutral, iso: wideResult.telemetry.iso, isCroppedFallback: true)
                ultraSlot = HighQualitySlotImage(cgImage: wideResult.cgImage, zoomFactor: 1.0, exposureGain: 1.0, colorBalance: neutral, iso: wideResult.telemetry.iso, isCroppedFallback: true)
            }
        }

        return .success(
            HighQualityTriplet(
                tele: teleSlot,
                wide: wideSlot,
                ultraWide: ultraSlot,
                captureTime: Date(),
                tier: tier,
                usedFallback: usedFallback
            )
        )
    }

    // MARK: - Single Physical Lens Full-Quality Photo Capture

    private static func captureSingleLens(
        device: AVCaptureDevice,
        exposureBias: Float,
        telemetryReader: (AVCaptureDevice) -> LensPhotoTelemetry
    ) -> SingleLensResult? {
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .photo

        guard let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return nil
        }
        session.addInput(input)

        let photoOutput = AVCapturePhotoOutput()
        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            return nil
        }
        session.addOutput(photoOutput)

        // Choose highest supported photo dimensions up to ~24MP (5760w) so Photonic Engine / Deep Fusion
        // run at full fidelity while avoiding 48MP uncompressed memory spikes.
        let chosenDims = selectBestPhotoDimensions(for: device)
        if let chosenDims {
            photoOutput.maxPhotoDimensions = chosenDims
        }
        photoOutput.maxPhotoQualityPrioritization = .quality

        if let connection = photoOutput.connection(with: .video) {
            if #available(iOS 17.0, *) {
                if connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
            } else {
                if connection.isVideoOrientationSupported {
                    connection.videoOrientation = .portrait
                }
            }
            if device.position == .front && connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
        }

        session.commitConfiguration()

        // Apply exposure target bias & auto modes before starting
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            let clampedBias = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, exposureBias))
            device.setExposureTargetBias(clampedBias, completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            // Proceed with current device defaults if lock fails
        }

        session.startRunning()
        defer {
            if session.isRunning {
                session.stopRunning()
            }
        }

        // Wait briefly for AE/AF/AWB to settle cleanly on the newly opened physical lens
        let settleStart = CACurrentMediaTime()
        Thread.sleep(forTimeInterval: 0.16)
        while CACurrentMediaTime() - settleStart < 0.42 {
            if !device.isAdjustingExposure && !device.isAdjustingFocus && !device.isAdjustingWhiteBalance {
                break
            }
            Thread.sleep(forTimeInterval: 0.03)
        }

        let telemetry = telemetryReader(device)

        let settings = AVCapturePhotoSettings()
        settings.photoQualityPrioritization = .quality
        settings.flashMode = .off
        if let chosenDims {
            settings.maxPhotoDimensions = chosenDims
        }

        let semaphore = DispatchSemaphore(value: 0)
        let delegate = SinglePhotoCaptureDelegate {
            semaphore.signal()
        }

        photoOutput.capturePhoto(with: settings, delegate: delegate)

        let waitResult = semaphore.wait(timeout: .now() + 6.5)
        guard waitResult == .success, let photoData = delegate.capturedData else {
            return nil
        }

        guard let uprightCGImage = decodeUprightCGImage(from: photoData, maxPixelSize: 3600) else {
            return nil
        }

        return SingleLensResult(cgImage: uprightCGImage, telemetry: telemetry)
    }

    private static func selectBestPhotoDimensions(for device: AVCaptureDevice) -> CMVideoDimensions? {
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        guard !supported.isEmpty else { return nil }

        // Prefer highest 4:3 (or full-frame) resolution within 5760px width (covers 12MP & 24MP)
        let withinCeiling = supported.filter { $0.width <= 5760 && $0.height <= 5760 }
        let pool = withinCeiling.isEmpty ? supported : withinCeiling
        return pool.max { lhs, rhs in
            Int64(lhs.width) * Int64(lhs.height) < Int64(rhs.width) * Int64(rhs.height)
        }
    }

    /// Hardware-accelerated ImageIO decode applying EXIF orientation so the resulting CGImage
    /// is always upright portrait with bounded memory usage.
    private static func decodeUprightCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private final class SinglePhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let onFinished: () -> Void
    private var completed = false
    var capturedData: Data?

    init(onFinished: @escaping () -> Void) {
        self.onFinished = onFinished
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if error == nil {
            capturedData = photo.fileDataRepresentation()
        }
        finishOnce()
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        finishOnce()
    }

    private func finishOnce() {
        guard !completed else { return }
        completed = true
        onFinished()
    }
}
