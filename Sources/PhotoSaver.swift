import Foundation
import Photos

/// Puts a finished video into the iPhone's Photos library ("save to phone").
enum PhotoSaver {
    /// Needs only "add" permission (NSPhotoLibraryAddUsageDescription), never read access to the library.
    static func save(_ file: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw FatalFailure("Allow MoeAI to add videos to Photos (Settings > MoeAI > Photos), then tap Retry.")
        }
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
        }
    }
}
