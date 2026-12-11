import Foundation
import Photos
import CoreLocation
import UniformTypeIdentifiers
import UIKit

/// Manages iOS Photos permissions, high-quality JPEG saving, native paired Live Photo saving,
/// and 3-frame synchronized video saving with accurate creationDate & GPS location metadata.
enum PhotoLibraryService {
    static var addOnlyStatus: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .addOnly)
    }

    static var isAuthorizedToSave: Bool {
        let status = addOnlyStatus
        return status == .authorized || status == .limited
    }

    static func saveJPEG(
        _ jpegData: Data,
        creationDate: Date = Date(),
        location: CLLocation? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        ensureAddOnlyPermission { granted in
            guard granted else {
                completion(.failure(PhotoSaveError.permissionDenied))
                return
            }

            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate
                if let location {
                    request.location = location
                }
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = "public.jpeg"
                request.addResource(with: .photo, data: jpegData, options: options)
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        completion(.success(()))
                    } else {
                        completion(.failure(error ?? PhotoSaveError.unknown))
                    }
                }
            }
        }
    }

    /// Saves a native iOS Live Photo combining a JPEG (with MakerApple["17"] assetIdentifier)
    /// and its paired QuickTime `.mov` (with content.identifier + still-image-time metadata + ambient audio).
    /// When `keepVideoForPreview` is true, `videoURL` is preserved for in-app Live Photo press-and-hold playback.
    static func saveLivePhoto(
        jpegData: Data,
        videoURL: URL,
        creationDate: Date = Date(),
        location: CLLocation? = nil,
        keepVideoForPreview: Bool = true,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let tempPhotoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("trishot_live_still_\(UUID().uuidString).jpg")

        let cleanupFiles = {
            try? FileManager.default.removeItem(at: tempPhotoURL)
            if !keepVideoForPreview {
                try? FileManager.default.removeItem(at: videoURL)
            }
        }

        do {
            try jpegData.write(to: tempPhotoURL, options: .atomic)
        } catch {
            cleanupFiles()
            DispatchQueue.main.async {
                completion(.failure(error))
            }
            return
        }

        ensureAddOnlyPermission { granted in
            guard granted else {
                cleanupFiles()
                completion(.failure(PhotoSaveError.permissionDenied))
                return
            }

            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate
                if let location {
                    request.location = location
                }
                let photoOptions = PHAssetResourceCreationOptions()
                photoOptions.uniformTypeIdentifier = "public.jpeg"
                request.addResource(with: .photo, fileURL: tempPhotoURL, options: photoOptions)

                let videoOptions = PHAssetResourceCreationOptions()
                videoOptions.uniformTypeIdentifier = "com.apple.quicktime-movie"
                request.addResource(with: .pairedVideo, fileURL: videoURL, options: videoOptions)
            }) { success, error in
                cleanupFiles()
                DispatchQueue.main.async {
                    if success {
                        completion(.success(()))
                    } else {
                        completion(.failure(error ?? PhotoSaveError.unknown))
                    }
                }
            }
        }
    }

    /// Saves a synchronized 3-frame movie clip `.mov` to Photos with GPS location & creationDate.
    /// The file at `videoURL` is kept intact so `PhotoPreviewSheet` can play and share it immediately.
    static func saveVideo(
        at videoURL: URL,
        creationDate: Date = Date(),
        location: CLLocation? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        ensureAddOnlyPermission { granted in
            guard granted else {
                completion(.failure(PhotoSaveError.permissionDenied))
                return
            }

            PHPhotoLibrary.shared().performChanges({
                if let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL) {
                    request.creationDate = creationDate
                    if let location {
                        request.location = location
                    }
                }
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        completion(.success(()))
                    } else {
                        completion(.failure(error ?? PhotoSaveError.unknown))
                    }
                }
            }
        }
    }

    /// Saves a looping `.gif` file to Photos as an animated GIF image asset.
    static func saveGIF(
        at gifURL: URL,
        creationDate: Date = Date(),
        location: CLLocation? = nil,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        ensureAddOnlyPermission { granted in
            guard granted else {
                completion(.failure(PhotoSaveError.permissionDenied))
                return
            }

            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate
                if let location {
                    request.location = location
                }
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.gif.identifier
                request.addResource(with: .photo, fileURL: gifURL, options: options)
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        completion(.success(()))
                    } else {
                        completion(.failure(error ?? PhotoSaveError.unknown))
                    }
                }
            }
        }
    }

    private static func ensureAddOnlyPermission(_ completion: @escaping (Bool) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited:
            completion(true)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
                let ok = (newStatus == .authorized || newStatus == .limited)
                DispatchQueue.main.async {
                    completion(ok)
                }
            }
        default:
            DispatchQueue.main.async {
                completion(false)
            }
        }
    }

    enum PhotoSaveError: LocalizedError {
        case permissionDenied
        case unknown

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "未开启相册保存权限，成片仅临时保留在预览中"
            case .unknown:
                return "保存到系统相册失败"
            }
        }
    }
}
