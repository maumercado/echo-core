import FluidAudio
import Foundation

public enum ParakeetModelProvisioner {
    /// Downloads Parakeet TDT v3 assets into a caller-owned staging directory.
    ///
    /// This is the only AudioNexusParakeet API that permits FluidAudio network
    /// access. Hosts should verify and install the returned directory using
    /// their own model-store policy before constructing `ParakeetTranscriber`.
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

        return try await AsrModels.download(
            to: stagingDirectoryURL,
            force: false,
            version: .v3,
            encoderPrecision: .int8,
            progressHandler: fluidProgressHandler
        )
    }
}
