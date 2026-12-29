import Buffer
import Foundation
import Photos
import Playback

/// Writes replay selections into movies and adds them to Photos. Asks only for permission to
/// add, never to read the library.
enum PhotoSaver {
    enum Failure: Error {
        case denied
        case failed
    }

    static func requestAccess() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: true
        case .notDetermined:
            await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized
        default: false
        }
    }

    /// Saves one camera's selection. `date` is when the attempt happened; Photos sorts by it.
    /// Returns whether the video ended early (the camera changed its format in between).
    static func save(_ selection: ReplaySelection, date: Date) async throws -> Bool {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Rewynd-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await ClipExporter.write(selection, to: url)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = date
            let options = PHAssetResourceCreationOptions()
            // The temporary file is moved into the library, not copied.
            options.shouldMoveFile = true
            request.addResource(with: .video, fileURL: url, options: options)
        }
        return result.endedEarly
    }
}
