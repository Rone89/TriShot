import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Exports recorded 3-frame `.mov` clips into compact, smooth infinite-loop `.gif` files
/// using `AVAssetImageGenerator` (~12fps, capped at first 4 seconds, scaled to ~480px width).
enum TriShotGIFExporter {
    enum ExportError: LocalizedError {
        case invalidVideo
        case destinationCreationFailed
        case noFramesExtracted
        case finalizeFailed

        var errorDescription: String? {
            switch self {
            case .invalidVideo: return "无法读取视频内容"
            case .destinationCreationFailed: return "无法创建动图文件"
            case .noFramesExtracted: return "未能提取有效视频画面"
            case .finalizeFailed: return "循环动图写入失败"
            }
        }
    }

    /// Exports an infinite-loop GIF from `videoURL` on a background task and delivers the result on main queue.
    static func exportLoopingGIF(
        from videoURL: URL,
        targetWidth: CGFloat = 480,
        fps: Double = 12.0,
        maxDurationSeconds: Double = 4.0,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        Task.detached(priority: .userInitiated) {
            do {
                let gifURL = try await performExport(
                    from: videoURL,
                    targetWidth: targetWidth,
                    fps: fps,
                    maxDurationSeconds: maxDurationSeconds
                )
                await MainActor.run {
                    completion(.success(gifURL))
                }
            } catch {
                await MainActor.run {
                    completion(.failure(error))
                }
            }
        }
    }

    private static func performExport(
        from videoURL: URL,
        targetWidth: CGFloat,
        fps: Double,
        maxDurationSeconds: Double
    ) async throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let durationTime = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(durationTime)
        guard durationSeconds.isFinite, durationSeconds > 0.1 else {
            throw ExportError.invalidVideo
        }

        // Determine proportional maximumSize preserving full height for tall 3-frame vertical clips
        var naturalSize = CGSize(width: 720, height: 1488)
        if let videoTracks = try? await asset.loadTracks(withMediaType: .video),
           let firstTrack = videoTracks.first,
           let (rawSize, prefTransform) = try? await firstTrack.load(.naturalSize, .preferredTransform) {
            let transformed = rawSize.applying(prefTransform)
            let w = abs(transformed.width)
            let h = abs(transformed.height)
            if w > 1 && h > 1 {
                naturalSize = CGSize(width: w, height: h)
            }
        }

        let clampedWidth = min(targetWidth, naturalSize.width)
        let scale = clampedWidth / max(1.0, naturalSize.width)
        let scaledHeight = max(16.0, (naturalSize.height * scale).rounded())

        let effectiveDuration = min(durationSeconds, maxDurationSeconds)
        let safeFPS = max(4.0, min(20.0, fps))
        let frameDelay = 1.0 / safeFPS
        let frameCount = max(2, Int(floor(effectiveDuration * safeFPS)))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: clampedWidth, height: scaledHeight)
        let tolerance = CMTime(seconds: frameDelay * 0.45, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trishot_loop_\(UUID().uuidString).gif")
        try? FileManager.default.removeItem(at: outURL)

        guard let destination = CGImageDestinationCreateWithURL(
            outURL as CFURL,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw ExportError.destinationCreationFailed
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: frameDelay,
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay
            ]
        ]

        var writtenCount = 0
        for index in 0..<frameCount {
            let seconds = min(effectiveDuration - 0.01, Double(index) * frameDelay)
            let requestTime = CMTime(seconds: max(0.0, seconds), preferredTimescale: 600)
            if let (cgImage, _) = try? await generator.image(at: requestTime) {
                CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
                writtenCount += 1
            }
        }

        guard writtenCount >= 2 else {
            try? FileManager.default.removeItem(at: outURL)
            throw ExportError.noFramesExtracted
        }

        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: outURL)
            throw ExportError.finalizeFailed
        }

        return outURL
    }
}
