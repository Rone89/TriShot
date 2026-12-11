import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import UIKit
import QuartzCore
import os

/// Result bundle returned when a long-press 3-frame synchronized movie finishes recording.
struct RecordedVideoResult: @unchecked Sendable {
    let url: URL
    let duration: TimeInterval
    let width: Int
    let height: Int
    let coverImage: UIImage
    let thumbnail: UIImage
    let frameStyle: FrameStyle
    let layoutMode: LayoutMode
    let filmPreset: FilmPreset
    let customLUTName: String?
}

/// Real-time 3-frame synchronized movie recorder triggered by holding the shutter button (>= 0.35s).
/// Renders the active film preset, filter intensity, border template, and date/focal stamps via Metal
/// directly into a 16-aligned `CVPixelBufferPool` (24–30fps H.264 + AAC 128kbps audio) and writes `.mov`.
final class TriShotVideoRecorder: @unchecked Sendable {
    enum RecorderError: LocalizedError {
        case alreadyRecording
        case writerSetupFailed
        case tooShort
        case cancelled
        case encodingFailed(Error?)

        var errorDescription: String? {
            switch self {
            case .alreadyRecording: return "正在录制三格视频"
            case .writerSetupFailed: return "无法启动视频编码器"
            case .tooShort: return "录制时间过短，请长按快门保持录制"
            case .cancelled: return "视频录制已取消"
            case .encodingFailed(let err): return err?.localizedDescription ?? "视频导出失败"
            }
        }
    }

    /// Invoked on the main queue (~10Hz) with the active recording elapsed duration in seconds.
    var onDurationUpdated: ((TimeInterval) -> Void)?

    private final class ActiveRecording {
        let outputURL: URL
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
        let audioInput: AVAssetWriterInput?
        let lockedSettings: TriShotRenderSettings
        let width: Int
        let height: Int
        let startWallTime: CFTimeInterval
        var sessionStarted = false
        var firstPTS: CMTime = .invalid
        var lastVideoRelTime: CMTime = .invalid
        var lastAudioRelTime: CMTime = .invalid
        var appendedFrameCount: Int = 0
        var isStopping = false
        var durationTimer: DispatchSourceTimer?
        var stopCompletion: ((Result<RecordedVideoResult, Error>) -> Void)?

        init(
            outputURL: URL,
            writer: AVAssetWriter,
            videoInput: AVAssetWriterInput,
            pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor,
            audioInput: AVAssetWriterInput?,
            lockedSettings: TriShotRenderSettings,
            width: Int,
            height: Int,
            startWallTime: CFTimeInterval
        ) {
            self.outputURL = outputURL
            self.writer = writer
            self.videoInput = videoInput
            self.pixelBufferAdaptor = pixelBufferAdaptor
            self.audioInput = audioInput
            self.lockedSettings = lockedSettings
            self.width = width
            self.height = height
            self.startWallTime = startWallTime
        }
    }

    private let minFrameInterval: CFTimeInterval = 1.0 / 30.0
    private let maxInFlightRenders: Int = 2
    private let workQueue = DispatchQueue(label: "com.trishot.video.recorder", qos: .userInitiated)

    private var flagLock = os_unfair_lock_s()
    private var _isRecording = false
    private var _isAudioMuted = false
    private var _hasAudioTrack = false

    // Accessed strictly on `workQueue`
    private var activeRecording: ActiveRecording?
    private var pixelBufferPool: CVPixelBufferPool?
    private var lastIngestWallTime: CFTimeInterval = 0
    private var grainTick: Float = 0
    private var inFlightRenders: Int = 0

    var isRecording: Bool {
        os_unfair_lock_lock(&flagLock)
        defer { os_unfair_lock_unlock(&flagLock) }
        return _isRecording
    }

    var hasAudioTrackInActiveRecording: Bool {
        os_unfair_lock_lock(&flagLock)
        defer { os_unfair_lock_unlock(&flagLock) }
        return _hasAudioTrack
    }

    func setAudioMuted(_ muted: Bool) {
        os_unfair_lock_lock(&flagLock)
        _isAudioMuted = muted
        os_unfair_lock_unlock(&flagLock)
    }

    // MARK: - Start / Stop / Cancel

    func startRecording(
        settings: TriShotRenderSettings,
        withAudio: Bool,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure(RecorderError.cancelled)) }
                return
            }
            guard self.activeRecording == nil else {
                DispatchQueue.main.async { completion(.failure(RecorderError.alreadyRecording)) }
                return
            }

            let dims = TriShotLayoutSpec.videoDimensions(for: settings.frameStyle, layoutMode: settings.layoutMode)
            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("trishot_movie_\(UUID().uuidString).mov")
            try? FileManager.default.removeItem(at: outputURL)

            guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mov) else {
                DispatchQueue.main.async { completion(.failure(RecorderError.writerSetupFailed)) }
                return
            }

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: dims.width,
                AVVideoHeightKey: dims.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 6_200_000,
                    AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoMaxKeyFrameIntervalKey: 30,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = true

            let adaptorAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: dims.width,
                kCVPixelBufferHeightKey as String: dims.height,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: adaptorAttrs
            )

            guard writer.canAdd(videoInput) else {
                DispatchQueue.main.async { completion(.failure(RecorderError.writerSetupFailed)) }
                return
            }
            writer.add(videoInput)

            var audioInput: AVAssetWriterInput?
            if withAudio && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100.0,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 128_000
                ]
                let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                candidate.expectsMediaDataInRealTime = true
                if writer.canAdd(candidate) {
                    writer.add(candidate)
                    audioInput = candidate
                }
            }

            guard writer.startWriting() else {
                try? FileManager.default.removeItem(at: outputURL)
                DispatchQueue.main.async { completion(.failure(RecorderError.writerSetupFailed)) }
                return
            }

            self.createPixelBufferPool(width: dims.width, height: dims.height)
            guard self.pixelBufferPool != nil else {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: outputURL)
                DispatchQueue.main.async { completion(.failure(RecorderError.writerSetupFailed)) }
                return
            }

            let recording = ActiveRecording(
                outputURL: outputURL,
                writer: writer,
                videoInput: videoInput,
                pixelBufferAdaptor: adaptor,
                audioInput: audioInput,
                lockedSettings: settings,
                width: dims.width,
                height: dims.height,
                startWallTime: CACurrentMediaTime()
            )

            let timer = DispatchSource.makeTimerSource(queue: self.workQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self, weak recording] in
                guard let self, let recording, !recording.isStopping else { return }
                let elapsed = max(0, CACurrentMediaTime() - recording.startWallTime)
                DispatchQueue.main.async {
                    self.onDurationUpdated?(elapsed)
                }
            }
            recording.durationTimer = timer
            timer.resume()

            self.activeRecording = recording
            self.lastIngestWallTime = 0

            os_unfair_lock_lock(&self.flagLock)
            self._isRecording = true
            self._isAudioMuted = !withAudio
            self._hasAudioTrack = (audioInput != nil)
            os_unfair_lock_unlock(&self.flagLock)

            DispatchQueue.main.async { completion(.success(())) }
        }
    }

    func stopRecording(completion: @escaping (Result<RecordedVideoResult, Error>) -> Void) {
        workQueue.async { [weak self] in
            guard let self, let recording = self.activeRecording, !recording.isStopping else {
                DispatchQueue.main.async { completion(.failure(RecorderError.cancelled)) }
                return
            }

            recording.isStopping = true
            recording.stopCompletion = completion
            recording.durationTimer?.cancel()
            recording.durationTimer = nil

            os_unfair_lock_lock(&self.flagLock)
            self._isRecording = false
            self._hasAudioTrack = false
            os_unfair_lock_unlock(&self.flagLock)

            // Wait briefly if a Metal render is currently in flight, then finalize cleanly
            if self.inFlightRenders == 0 {
                self.finalizeRecording(recording)
            } else {
                self.workQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self, self.activeRecording === recording else { return }
                    self.finalizeRecording(recording)
                }
            }
        }
    }

    func cancelIfRecording() {
        workQueue.async { [weak self] in
            guard let self, let recording = self.activeRecording else { return }
            self.activeRecording = nil
            recording.isStopping = true
            recording.durationTimer?.cancel()
            recording.durationTimer = nil

            os_unfair_lock_lock(&self.flagLock)
            self._isRecording = false
            self._hasAudioTrack = false
            os_unfair_lock_unlock(&self.flagLock)

            recording.writer.cancelWriting()
            try? FileManager.default.removeItem(at: recording.outputURL)
            self.releasePixelBufferPool()

            if let cb = recording.stopCompletion {
                recording.stopCompletion = nil
                DispatchQueue.main.async { cb(.failure(RecorderError.cancelled)) }
            }
        }
    }

    // MARK: - Live Video & Audio Ingestion

    func ingestFrame(
        frameSet: SynchronizedFrameSet,
        renderer: TriShotRenderer
    ) {
        guard isRecording else { return }

        workQueue.async { [weak self] in
            guard let self, let recording = self.activeRecording, !recording.isStopping else { return }
            let now = CACurrentMediaTime()
            guard now - self.lastIngestWallTime >= self.minFrameInterval * 0.88 else { return }
            guard self.inFlightRenders < self.maxInFlightRenders else { return }
            guard let pool = self.pixelBufferPool else { return }

            var rawBuffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &rawBuffer)
            guard status == kCVReturnSuccess, let dstBuffer = rawBuffer else { return }

            self.lastIngestWallTime = now
            self.inFlightRenders += 1
            self.grainTick = (self.grainTick + 0.09).truncatingRemainder(dividingBy: 97.0)
            let seed = self.grainTick
            let pts = frameSet.wide.pts
            let lockedSettings = recording.lockedSettings

            renderer.renderCompositeFrame(
                frameSet: frameSet,
                settings: lockedSettings,
                into: dstBuffer,
                grainSeed: seed
            ) { [weak self] success in
                guard let self else { return }
                self.workQueue.async {
                    self.inFlightRenders = max(0, self.inFlightRenders - 1)
                    guard let current = self.activeRecording, current === recording else { return }
                    if success && !current.isStopping {
                        self.appendVideoPixelBuffer(dstBuffer, pts: pts, to: current)
                    }
                    if current.isStopping && self.inFlightRenders == 0 {
                        self.finalizeRecording(current)
                    }
                }
            }
        }
    }

    func ingestAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        os_unfair_lock_lock(&flagLock)
        let active = _isRecording
        let muted = _isAudioMuted
        os_unfair_lock_unlock(&flagLock)

        guard active, !muted else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        workQueue.async { [weak self] in
            guard let self,
                  let recording = self.activeRecording,
                  !recording.isStopping,
                  recording.sessionStarted,
                  let audioInput = recording.audioInput,
                  recording.writer.status == .writing,
                  audioInput.isReadyForMoreMediaData else {
                return
            }

            let origPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard origPTS.isValid else { return }
            let relPTS = CMTimeSubtract(origPTS, recording.firstPTS)
            guard relPTS.isValid, CMTimeCompare(relPTS, .zero) >= 0 else { return }
            if recording.lastAudioRelTime.isValid && CMTimeCompare(relPTS, recording.lastAudioRelTime) <= 0 {
                return
            }

            guard let shifted = TriShotLivePhotoRecorder.shiftSampleBufferTiming(
                sampleBuffer,
                subtracting: recording.firstPTS
            ) else {
                return
            }
            if audioInput.append(shifted) {
                recording.lastAudioRelTime = relPTS
            }
        }
    }

    // MARK: - Internal Encoding & Finalization

    private func appendVideoPixelBuffer(_ buffer: CVPixelBuffer, pts: CMTime, to recording: ActiveRecording) {
        guard recording.writer.status == .writing, recording.videoInput.isReadyForMoreMediaData else {
            return
        }

        if !recording.sessionStarted {
            recording.firstPTS = pts
            recording.writer.startSession(atSourceTime: .zero)
            recording.sessionStarted = true
        }

        var relTime = CMTimeSubtract(pts, recording.firstPTS)
        if !relTime.isValid || CMTimeCompare(relTime, .zero) < 0 {
            relTime = recording.lastVideoRelTime.isValid
                ? CMTimeAdd(recording.lastVideoRelTime, CMTime(value: 1, timescale: 30))
                : .zero
        }
        if recording.lastVideoRelTime.isValid && CMTimeCompare(relTime, recording.lastVideoRelTime) <= 0 {
            relTime = CMTimeAdd(recording.lastVideoRelTime, CMTime(value: 1, timescale: 600))
        }

        if recording.pixelBufferAdaptor.append(buffer, withPresentationTime: relTime) {
            recording.lastVideoRelTime = relTime
            recording.appendedFrameCount += 1
        }
    }

    private func finalizeRecording(_ recording: ActiveRecording) {
        guard activeRecording === recording else { return }
        activeRecording = nil

        let completion = recording.stopCompletion
        recording.stopCompletion = nil

        let durationSec = recording.lastVideoRelTime.isValid
            ? max(0.0, CMTimeGetSeconds(recording.lastVideoRelTime))
            : 0.0

        guard recording.sessionStarted, recording.appendedFrameCount >= 5, durationSec >= 0.35 else {
            recording.writer.cancelWriting()
            try? FileManager.default.removeItem(at: recording.outputURL)
            releasePixelBufferPool()
            DispatchQueue.main.async {
                completion?(.failure(RecorderError.tooShort))
            }
            return
        }

        recording.videoInput.markAsFinished()
        recording.audioInput?.markAsFinished()
        recording.writer.finishWriting { [weak self] in
            self?.workQueue.async {
                self?.releasePixelBufferPool()
            }

            if recording.writer.status == .completed {
                let (cover, thumb) = Self.extractPosterImages(from: recording.outputURL)
                let result = RecordedVideoResult(
                    url: recording.outputURL,
                    duration: durationSec,
                    width: recording.width,
                    height: recording.height,
                    coverImage: cover,
                    thumbnail: thumb,
                    frameStyle: recording.lockedSettings.frameStyle,
                    layoutMode: recording.lockedSettings.layoutMode,
                    filmPreset: recording.lockedSettings.filmPreset,
                    customLUTName: recording.lockedSettings.customLUT?.name
                )
                DispatchQueue.main.async {
                    completion?(.success(result))
                }
            } else {
                let err = recording.writer.error
                try? FileManager.default.removeItem(at: recording.outputURL)
                DispatchQueue.main.async {
                    completion?(.failure(RecorderError.encodingFailed(err)))
                }
            }
        }
    }

    private static func extractPosterImages(from url: URL) -> (cover: UIImage, thumb: UIImage) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)

        let cgImg: CGImage?
        if let cg = try? generator.copyCGImage(at: CMTime(seconds: 0.05, preferredTimescale: 600), actualTime: nil) {
            cgImg = cg
        } else {
            cgImg = try? generator.copyCGImage(at: .zero, actualTime: nil)
        }

        if let cgImg {
            let cover = UIImage(cgImage: cgImg)
            let maxDim: CGFloat = 220
            let scale = min(maxDim / max(1, cover.size.width), maxDim / max(1, cover.size.height))
            let target = CGSize(width: max(1, cover.size.width * scale), height: max(1, cover.size.height * scale))
            let thumb = UIGraphicsImageRenderer(size: target).image { _ in
                cover.draw(in: CGRect(origin: .zero, size: target))
            }
            return (cover, thumb)
        }

        let fallback = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 320)).image { ctx in
            UIColor(white: 0.1, alpha: 1.0).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 180, height: 320))
        }
        return (fallback, fallback)
    }

    // MARK: - CVPixelBufferPool

    private func createPixelBufferPool(width: Int, height: Int) {
        releasePixelBufferPool()

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 6
        ]
        let pixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            pixelBufferAttrs as CFDictionary,
            &pool
        )
        if status == kCVReturnSuccess {
            pixelBufferPool = pool
        }
    }

    private func releasePixelBufferPool() {
        if let pool = pixelBufferPool {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
        pixelBufferPool = nil
    }
}
