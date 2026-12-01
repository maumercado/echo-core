import AudioNexusTranscription
import FluidAudio
import Foundation

public enum ParakeetModelProvisioner {
    /// Downloads Parakeet TDT v3 assets into a caller-owned staging directory.
    ///
    /// The models land in a subfolder of `stagingDirectoryURL` named after the
    /// model repository (`parakeet-tdt-0.6b-v3`). The returned URL is that
    /// subfolder: verify and install it, then pass the installed URL to
    /// `ParakeetTranscriber`.
    ///
    /// This is the only AudioNexusParakeet API that permits FluidAudio network
    /// access.
    @discardableResult
    public static func downloadParakeetTDTv3Models(
        to stagingDirectoryURL: URL,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let previousOfflineMode = ModelHub.offlineMode
        ModelHub.offlineMode = false
        defer { ModelHub.offlineMode = previousOfflineMode }

        try FileManager.default.createDirectory(
            at: stagingDirectoryURL,
            withIntermediateDirectories: true
        )

        let fluidProgressHandler: ProgressHandler?
        if let progressHandler {
            fluidProgressHandler = { progress in
                progressHandler(progress.fractionCompleted)
            }
        } else {
            fluidProgressHandler = nil
        }

        // FluidAudio writes into `<parent of to:>/<repo folder>`, so pass the
        // repo folder itself as the target.
        let modelsDirectoryURL = stagingDirectoryURL.appendingPathComponent(
            Repo.parakeetV3.folderName,
            isDirectory: true
        )
        let downloadedURL = try await AsrModels.download(
            to: modelsDirectoryURL,
            force: false,
            version: .v3,
            encoderPrecision: .int8,
            progressHandler: fluidProgressHandler
        )
        guard AsrModels.modelsExist(at: downloadedURL, version: .v3, encoderPrecision: .int8) else {
            throw TranscriptionError.modelUnavailable(
                "Parakeet TDT v3 download finished but no models were found at \(downloadedURL.path)."
            )
        }
        return downloadedURL
    }
}
