import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import os

/// Records synchronized 3-frame native iOS Live Photo paired videos (.mov) WITH ambient audio:
/// - Active ONLY when `livePhotoEnabled == true` in Action Snap mode.
/// - Maintains a low-overhead 16-aligned `CVPixelBufferPool` matching the active `FrameStyle`
///   at ~21 fps with a ~1.5s pre-shutter video ring buffer + ~1.5s synchronized audio ring buffer.
/// - On shutter press, locks `stillTime`, streams pre-shutter + 1.5s post-shutter video & AAC audio
///   into an H.264 `.mov` with QuickTime `content.identifier` and timed `still-image-time` metadata.
/// - Gracefully records silent Live Photo when microphone permission is denied or unavailable.
/// - Immediately releases all ring buffers, writers, and pixel buffer pools when disabled or backgrounded.
final class TriShotLivePhotoRecorder: @unchecked Sendable {
    enum RecorderError: LocalizedError {
        case inactive
        case busy
        case writerSetupFailed
        case insufficientFrames
        case cancelled
        case encodingFailed(Error?)

        var errorDescription: String? {
            switch self {
            case .inactive: return "实况照片录制未开启"
            case .busy: return "正在完成上一张实况照片录制"
            case .writerSetupFailed: return "无法初始化实况视频编码器"
            case .insufficientFrames: return "实况画面帧不足"
            case .cancelled: return "实况照片录制已中断"
            case .encodingFailed(let err): return err?.localizedDescription ?? "实况视频编码失败"
            }
        }
    }

    private struct TimedLiveFrame {
        let pixelBuffer: CVPixelBuffer
        let pts: CMTime
    }

    private final class RecordingSession {
        let assetIdentifier: String
        let outputURL: URL
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
        let audioInput: AVAssetWriterInput?
        let metadataInput: AVAssetWriterInput
        let metadataAdaptor: AVAssetWriterInputMetadataAdaptor
        let frameStyle: FrameStyle
        let layoutMode: LayoutMode
        let width: Int
        let height: Int
        let firstPTS: CMTime
        let shutterPTS: CMTime
        let shutterWallTime: CFTimeInterval
        let postDuration: CFTimeInterval
        var lastAppendedRelTime: CMTime = .invalid
        var lastAudioRelTime: CMTime = .invalid
        var appendedFrameCount: Int = 0
        var isFinishing: Bool = false
        var finishTimer: DispatchWorkItem?
        let completion: (Result<URL, Error>) -> Void

        init(
            assetIdentifier: String,
            outputURL: URL,
            writer: AVAssetWriter,
            videoInput: AVAssetWriterInput,
            pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor,
            audioInput: AVAssetWriterInput?,
            metadataInput: AVAssetWriterInput,
            metadataAdaptor: AVAssetWriterInputMetadataAdaptor,
            frameStyle: FrameStyle,
            layoutMode: LayoutMode,
            width: Int,
            height: Int,
            firstPTS: CMTime,
            shutterPTS: CMTime,
            shutterWallTime: CFTimeInterval,
            postDuration: CFTimeInterval,
            completion: @escaping (Result<URL, Error>) -> Void
        ) {
            self.assetIdentifier = assetIdentifier
            self.outputURL = outputURL
            self.writer = writer
            self.videoInput = videoInput
            self.pixelBufferAdaptor = pixelBufferAdaptor
            self.audioInput = audioInput
            self.metadataInput = metadataInput
            self.metadataAdaptor = metadataAdaptor
            self.frameStyle = frameStyle
            self.layoutMode = layoutMode
            self.width = width
            self.height = height
            self.firstPTS = firstPTS
            self.shutterPTS = shutterPTS
            self.shutterWallTime = shutterWallTime
            self.postDuration = postDuration
            self.completion = completion
        }
    }

    // ~21 fps, 1.5s pre-shutter + 1.5s post-shutter (~3.0s total)
    private let minFrameInterval: CFTimeInterval = 1.0 / 21.0
    private let preBufferDuration: Double = 1.5
    private let postBufferDuration: CFTimeInterval = 1.5
    private let maxPreFrames: Int = 34
    private let maxPreAudioBuffers: Int = 110
    private let maxInFlightRenders: Int = 2

    private let workQueue = DispatchQueue(label: "com.trishot.livephoto.recorder", qos: .userInitiated)
    private var flagLock = os_unfair_lock_s()
    private var _isActive = false
    private var _isRecording = false

    // Accessed exclusively on `workQueue`
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolDimensions: (width: Int, height: Int) = (0, 0)
    private var ringBuffer: [TimedLiveFrame] = []
    private var audioRingBuffer: [CMSampleBuffer] = []
    private var lastAudioFormatDesc: CMFormatDescription?
    private var lastIngestWallTime: CFTimeInterval = 0
    private var liveGrainTick: Float = 0
    private var inFlightRenders: Int = 0
    private var activeSession: RecordingSession?

    var isActive: Bool {
        os_unfair_lock_lock(&flagLock)
        defer { os_unfair_lock_unlock(&flagLock) }
        return _isActive
    }

    var isRecordingPostShutter: Bool {
        os_unfair_lock_lock(&flagLock)
        defer { os_unfair_lock_unlock(&flagLock) }
        return _isRecording
    }

    // MARK: - Activation Lifecycle

    func setActive(_ active: Bool, frameStyle: FrameStyle, layoutMode: LayoutMode) {
        if active {
            os_unfair_lock_lock(&flagLock)
            _isActive = true
            os_unfair_lock_unlock(&flagLock)

            workQueue.async { [weak self] in
                guard let self, self.isActive else { return }
                let dims = TriShotLayoutSpec.videoDimensions(for: frameStyle, layoutMode: layoutMode)
                if self.activeSession == nil {
                    self.ensurePixelBufferPool(width: dims.width, height: dims.height)
                }
            }
        } else {
            deactivateAndRelease()
        }
    }

    func deactivateAndRelease() {
        os_unfair_lock_lock(&flagLock)
        _isActive = false
        _isRecording = false
        os_unfair_lock_unlock(&flagLock)

        workQueue.async { [weak self] in
            guard let self else { return }
            if let session = self.activeSession {
                self.cancelSession(session, error: RecorderError.cancelled)
                self.activeSession = nil
            }
            self.ringBuffer.removeAll(keepingCapacity: false)
            self.audioRingBuffer.removeAll(keepingCapacity: false)
            self.lastAudioFormatDesc = nil
            self.releasePixelBufferPool()
            self.lastIngestWallTime = 0
        }
    }

    // MARK: - Live Video & Audio Ingestion

    func ingestFrame(
        frameSet: SynchronizedFrameSet,
        settings: TriShotRenderSettings,
        renderer: TriShotRenderer
    ) {
        guard isActive else { return }

        workQueue.async { [weak self] in
            guard let self, self.isActive else { return }
            let now = CACurrentMediaTime()
            guard now - self.lastIngestWallTime >= self.minFrameInterval else { return }
            guard self.inFlightRenders < self.maxInFlightRenders else { return }

            let targetStyle: FrameStyle
            let targetLayout: LayoutMode
            var effectiveSettings = settings
            if let session = self.activeSession {
                targetStyle = session.frameStyle
                targetLayout = session.layoutMode
                effectiveSettings.frameStyle = session.frameStyle
                effectiveSettings.layoutMode = session.layoutMode
            } else {
                targetStyle = settings.frameStyle
                targetLayout = settings.layoutMode
            }

            let dims = TriShotLayoutSpec.videoDimensions(for: targetStyle, layoutMode: targetLayout)
            if self.poolDimensions.width != dims.width || self.poolDimensions.height != dims.height {
                if self.activeSession != nil {
                    return
                }
                self.ringBuffer.removeAll(keepingCapacity: false)
                self.ensurePixelBufferPool(width: dims.width, height: dims.height)
            }

            guard let pool = self.pixelBufferPool else { return }

            var rawBuffer: CVPixelBuffer?
            let allocStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &rawBuffer)
            guard allocStatus == kCVReturnSuccess, let dstBuffer = rawBuffer else { return }

            self.lastIngestWallTime = now
            self.inFlightRenders += 1
            self.liveGrainTick = (self.liveGrainTick + 0.11).truncatingRemainder(dividingBy: 97.0)
            let seed = self.liveGrainTick
            let framePTS = frameSet.wide.pts

            renderer.renderCompositeFrame(
                frameSet: frameSet,
                settings: effectiveSettings,
                into: dstBuffer,
                grainSeed: seed
            ) { [weak self] success in
                guard let self else { return }
                self.workQueue.async {
                    self.inFlightRenders = max(0, self.inFlightRenders - 1)
                    guard success, self.isActive else { return }
                    self.handleRenderedFrame(pixelBuffer: dstBuffer, pts: framePTS, arrivalWallTime: CACurrentMediaTime())
                }
            }
        }
    }

    /// Feeds synchronized microphone PCM buffers into the 1.5s pre-shutter audio ring buffer
    /// (or directly into the active post-shutter AVAssetWriter AAC audio track).
    func ingestAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isActive else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        workQueue.async { [weak self] in
            guard let self, self.isActive else { return }
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                self.lastAudioFormatDesc = desc
            }

            if let session = self.activeSession {
                guard !session.isFinishing else { return }
                self.appendAudioSample(sampleBuffer, to: session)
                return
            }

            // Maintain ~1.6s audio ring buffer aligned to audio PTS
            self.audioRingBuffer.append(sampleBuffer)
            if self.audioRingBuffer.count > self.maxPreAudioBuffers {
                self.audioRingBuffer.removeFirst(self.audioRingBuffer.count - self.maxPreAudioBuffers)
            }

            let latestSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            if latestSec.isFinite {
                while self.audioRingBuffer.count > 4 {
                    let oldestSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(self.audioRingBuffer[0]))
                    if latestSec - oldestSec > self.preBufferDuration + 0.25 {
                        self.audioRingBuffer.removeFirst()
                    } else {
                        break
                    }
                }
            }
        }
    }

    // MARK: - Shutter Trigger (Lock StillTime + Record 1.5s Post-Shutter)

    func triggerLivePhotoCapture(
        assetIdentifier: String,
        shutterPTS: CMTime,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(.failure(RecorderError.cancelled))
                return
            }
            guard self.isActive else {
                completion(.failure(RecorderError.inactive))
                return
            }
            guard self.activeSession == nil else {
                completion(.failure(RecorderError.busy))
                return
            }

            let dims = TriShotLayoutSpec.videoDimensions(for: frameStyle, layoutMode: layoutMode)
            let preFrames = self.ringBuffer.filter { frame in
                CVPixelBufferGetWidth(frame.pixelBuffer) == dims.width &&
                CVPixelBufferGetHeight(frame.pixelBuffer) == dims.height
            }
            self.ringBuffer.removeAll(keepingCapacity: true)

            let preAudio = self.audioRingBuffer
            self.audioRingBuffer.removeAll(keepingCapacity: true)

            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("trishot_live_\(assetIdentifier).mov")
            try? FileManager.default.removeItem(at: outputURL)

            guard let session = self.createRecordingSession(
                assetIdentifier: assetIdentifier,
                outputURL: outputURL,
                frameStyle: frameStyle,
                layoutMode: layoutMode,
                width: dims.width,
                height: dims.height,
                preFrames: preFrames,
                preAudio: preAudio,
                shutterPTS: shutterPTS,
                completion: completion
            ) else {
                completion(.failure(RecorderError.writerSetupFailed))
                return
            }

            self.activeSession = session
            os_unfair_lock_lock(&self.flagLock)
            self._isRecording = true
            os_unfair_lock_unlock(&self.flagLock)

            // Safety finalization timer in case frame delivery pauses slightly
            let safetyWork = DispatchWorkItem { [weak self] in
                guard let self, let current = self.activeSession, current === session else { return }
                self.finalizeSession(current)
            }
            session.finishTimer = safetyWork
            self.workQueue.asyncAfter(deadline: .now() + self.postBufferDuration + 0.18, execute: safetyWork)
        }
    }

    // MARK: - Internal Frame Handling & Encoding

    private func handleRenderedFrame(pixelBuffer: CVPixelBuffer, pts: CMTime, arrivalWallTime: CFTimeInterval) {
        if let session = activeSession {
            guard !session.isFinishing else { return }
            if CVPixelBufferGetWidth(pixelBuffer) == session.width &&
               CVPixelBufferGetHeight(pixelBuffer) == session.height {
                appendPixelBuffer(pixelBuffer, pts: pts, to: session)
            }
            if arrivalWallTime - session.shutterWallTime >= session.postDuration {
                finalizeSession(session)
            }
            return
        }

        // Pre-shutter video ring buffer maintenance (~1.5s, <= 34 frames)
        ringBuffer.append(TimedLiveFrame(pixelBuffer: pixelBuffer, pts: pts))
        if ringBuffer.count > maxPreFrames {
            ringBuffer.removeFirst(ringBuffer.count - maxPreFrames)
        }

        let latestSec = CMTimeGetSeconds(pts)
        if latestSec.isFinite {
            while ringBuffer.count > 2 {
                let oldestSec = CMTimeGetSeconds(ringBuffer[0].pts)
                if latestSec - oldestSec > preBufferDuration + 0.12 {
                    ringBuffer.removeFirst()
                } else {
                    break
                }
            }
        }
    }

    private func createRecordingSession(
        assetIdentifier: String,
        outputURL: URL,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        width: Int,
        height: Int,
        preFrames: [TimedLiveFrame],
        preAudio: [CMSampleBuffer],
        shutterPTS: CMTime,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> RecordingSession? {
        guard let writer = try? AVAssetWriter(outputURL: outputURL, fileType: .mov) else {
            return nil
        }

        // 1. Container-level QuickTime content identifier (pairs with JPEG MakerApple["17"])
        let contentIDItem = AVMutableMetadataItem()
        contentIDItem.keySpace = .quickTimeMetadata
        contentIDItem.key = "com.apple.quicktime.content.identifier" as NSString
        contentIDItem.value = assetIdentifier as NSString
        contentIDItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = [contentIDItem]

        // 2. H.264 video track (16-aligned dimensions)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_800_000,
                AVVideoExpectedSourceFrameRateKey: 21,
                AVVideoMaxKeyFrameIntervalKey: 15,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true

        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )

        guard writer.canAdd(videoInput) else { return nil }
        writer.add(videoInput)

        // 3. Optional synchronized AAC audio track (added whenever microphone stream is active)
        var audioInput: AVAssetWriterInput?
        let audioAuthorized = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        if audioAuthorized, let audioDesc = lastAudioFormatDesc ?? preAudio.last.flatMap({ CMSampleBufferGetFormatDescription($0) }) {
            let audioSettings = Self.aacAudioSettings(from: audioDesc)
            let candidateAudio = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioSettings,
                sourceFormatHint: audioDesc
            )
            candidateAudio.expectsMediaDataInRealTime = true
            if writer.canAdd(candidateAudio) {
                writer.add(candidateAudio)
                audioInput = candidateAudio
            }
        }

        // 4. Timed metadata track (`com.apple.quicktime.still-image-time`) for native Photos Live Photo alignment
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String
        ]
        var metadataDesc: CMFormatDescription?
        let descStatus = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &metadataDesc
        )
        guard descStatus == noErr, let validMetaDesc = metadataDesc else { return nil }

        let metadataInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: validMetaDesc)
        metadataInput.expectsMediaDataInRealTime = false
        let metadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadataInput)

        guard writer.canAdd(metadataInput) else { return nil }
        writer.add(metadataInput)

        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let firstPTS = preFrames.first?.pts ?? shutterPTS
        let session = RecordingSession(
            assetIdentifier: assetIdentifier,
            outputURL: outputURL,
            writer: writer,
            videoInput: videoInput,
            pixelBufferAdaptor: pixelBufferAdaptor,
            audioInput: audioInput,
            metadataInput: metadataInput,
            metadataAdaptor: metadataAdaptor,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            width: width,
            height: height,
            firstPTS: firstPTS,
            shutterPTS: shutterPTS,
            shutterWallTime: CACurrentMediaTime(),
            postDuration: postBufferDuration,
            completion: completion
        )

        // Flush pre-shutter video ring buffer immediately so buffers return to the pool right away
        for frame in preFrames {
            waitBrieflyForReady(videoInput)
            appendPixelBuffer(frame.pixelBuffer, pts: frame.pts, to: session)
        }

        // Flush pre-shutter audio ring buffer aligned to session.firstPTS
        if let aInput = session.audioInput {
            for audioBuf in preAudio {
                waitBrieflyForReady(aInput)
                appendAudioSample(audioBuf, to: session)
            }
        }

        return session
    }

    private func waitBrieflyForReady(_ input: AVAssetWriterInput) {
        var attempts = 0
        while !input.isReadyForMoreMediaData && attempts < 20 {
            Thread.sleep(forTimeInterval: 0.002)
            attempts += 1
        }
    }

    private func appendPixelBuffer(_ pixelBuffer: CVPixelBuffer, pts: CMTime, to session: RecordingSession) {
        guard session.writer.status == .writing, session.videoInput.isReadyForMoreMediaData else {
            return
        }

        var relTime = CMTimeSubtract(pts, session.firstPTS)
        if !relTime.isValid || CMTimeCompare(relTime, .zero) < 0 {
            relTime = session.lastAppendedRelTime.isValid
                ? CMTimeAdd(session.lastAppendedRelTime, CMTime(value: 1, timescale: 30))
                : .zero
        }

        // Guarantee strictly monotonically increasing presentation times
        if session.lastAppendedRelTime.isValid && CMTimeCompare(relTime, session.lastAppendedRelTime) <= 0 {
            relTime = CMTimeAdd(session.lastAppendedRelTime, CMTime(value: 1, timescale: 600))
        }

        if session.pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: relTime) {
            session.lastAppendedRelTime = relTime
            session.appendedFrameCount += 1
        }
    }

    private func appendAudioSample(_ sampleBuffer: CMSampleBuffer, to session: RecordingSession) {
        guard session.writer.status == .writing,
              let audioInput = session.audioInput,
              audioInput.isReadyForMoreMediaData else {
            return
        }

        let origPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard origPTS.isValid else { return }

        let relPTS = CMTimeSubtract(origPTS, session.firstPTS)
        guard relPTS.isValid, CMTimeCompare(relPTS, .zero) >= 0 else {
            return
        }
        if session.lastAudioRelTime.isValid && CMTimeCompare(relPTS, session.lastAudioRelTime) <= 0 {
            return
        }

        guard let shifted = Self.shiftSampleBufferTiming(sampleBuffer, subtracting: session.firstPTS) else {
            return
        }
        if audioInput.append(shifted) {
            session.lastAudioRelTime = relPTS
        }
    }

    private func finalizeSession(_ session: RecordingSession) {
        guard !session.isFinishing else { return }
        session.isFinishing = true
        session.finishTimer?.cancel()
        session.finishTimer = nil

        if activeSession === session {
            activeSession = nil
        }
        os_unfair_lock_lock(&flagLock)
        _isRecording = false
        os_unfair_lock_unlock(&flagLock)

        guard session.appendedFrameCount >= 4 else {
            session.writer.cancelWriting()
            try? FileManager.default.removeItem(at: session.outputURL)
            session.completion(.failure(RecorderError.insufficientFrames))
            return
        }

        // Write still-image-time marker strictly clamped inside actual encoded video duration
        let totalDurationSec = session.lastAppendedRelTime.isValid
            ? max(0.1, CMTimeGetSeconds(session.lastAppendedRelTime))
            : 1.5
        let rawStillOffset = CMTimeGetSeconds(CMTimeSubtract(session.shutterPTS, session.firstPTS))
        let safeOffset = rawStillOffset.isFinite ? rawStillOffset : (totalDurationSec * 0.5)
        let clampedStillSec = max(0.02, min(totalDurationSec - 0.04, safeOffset))
        let stillTime = CMTime(seconds: clampedStillSec, preferredTimescale: 600)
        let stillDuration = CMTime(value: 1, timescale: 30)

        let stillItem = AVMutableMetadataItem()
        stillItem.keySpace = .quickTimeMetadata
        stillItem.key = "com.apple.quicktime.still-image-time" as NSString
        stillItem.value = NSNumber(value: Int8(0))
        stillItem.dataType = kCMMetadataBaseDataType_SInt8 as String

        let metaGroup = AVTimedMetadataGroup(
            items: [stillItem],
            timeRange: CMTimeRange(start: stillTime, duration: stillDuration)
        )
        if session.metadataInput.isReadyForMoreMediaData {
            session.metadataAdaptor.append(metaGroup)
        }

        session.videoInput.markAsFinished()
        session.audioInput?.markAsFinished()
        session.metadataInput.markAsFinished()
        session.writer.finishWriting {
            if session.writer.status == .completed {
                session.completion(.success(session.outputURL))
            } else {
                try? FileManager.default.removeItem(at: session.outputURL)
                session.completion(.failure(RecorderError.encodingFailed(session.writer.error)))
            }
        }
    }

    private func cancelSession(_ session: RecordingSession, error: Error) {
        guard !session.isFinishing else { return }
        session.isFinishing = true
        session.finishTimer?.cancel()
        session.finishTimer = nil
        session.writer.cancelWriting()
        try? FileManager.default.removeItem(at: session.outputURL)
        session.completion(.failure(error))
    }

    // MARK: - Audio Settings & Timing Helpers

    static func aacAudioSettings(from formatDesc: CMFormatDescription?) -> [String: Any] {
        var sampleRate: Double = 44_100.0
        var channels: Int = 1

        if let formatDesc,
           let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            let sr = asbdPtr.pointee.mSampleRate
            if sr >= 22_050.0 && sr <= 96_000.0 {
                sampleRate = sr
            }
            let ch = Int(asbdPtr.pointee.mChannelsPerFrame)
            if ch >= 1 && ch <= 2 {
                channels = ch
            }
        }

        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 128_000
        ]
    }

    static func shiftSampleBufferTiming(_ sampleBuffer: CMSampleBuffer, subtracting offsetPTS: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &count
        ) == noErr, count > 0 else {
            return nil
        }

        var timingInfos = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: count,
            arrayToFill: &timingInfos,
            entriesNeededOut: &count
        ) == noErr else {
            return nil
        }

        for i in 0..<count {
            if timingInfos[i].presentationTimeStamp.isValid {
                timingInfos[i].presentationTimeStamp = CMTimeSubtract(timingInfos[i].presentationTimeStamp, offsetPTS)
            }
            if timingInfos[i].decodeTimeStamp.isValid {
                timingInfos[i].decodeTimeStamp = CMTimeSubtract(timingInfos[i].decodeTimeStamp, offsetPTS)
            }
        }

        var outBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfos,
            sampleBufferOut: &outBuffer
        )
        return status == noErr ? outBuffer : nil
    }

    // MARK: - CVPixelBufferPool Management

    private func ensurePixelBufferPool(width: Int, height: Int) {
        if pixelBufferPool != nil && poolDimensions.width == width && poolDimensions.height == height {
            return
        }
        releasePixelBufferPool()

        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 8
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
        if status == kCVReturnSuccess, let pool {
            pixelBufferPool = pool
            poolDimensions = (width, height)
        }
    }

    private func releasePixelBufferPool() {
        if let pool = pixelBufferPool {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
        pixelBufferPool = nil
        poolDimensions = (0, 0)
    }
}
