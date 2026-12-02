import AudioNexusTranscription
import FluidAudio
import Foundation

/// Identity of the Parakeet TDT v3 (int8) model set used by `ParakeetTranscriber`.
public enum ParakeetModel {
    /// FluidAudio locates the models by this exact folder name, so the
    /// installed directory must use it.
    public static let directoryName = Repo.parakeetV3.folderName

    /// Tree SHA-256 of the FluidAudio Parakeet TDT v3 int8 download
    /// (23 files), measured 2026-11-25 with FluidAudio 0.18.5. Two separate
    /// downloads produced the same value. If FluidAudio publishes a new model
    /// revision, installation fails with `checksumMismatch` until this pin is
    /// updated.
    public static let tdtV3TreeSHA256 =
        "032ae8cd619950a9bbd88015953ca27d54ec93f0573ac861b0c244c3b03d6f34"

    /// Total bytes of the pinned download.
    public static let tdtV3ByteCount: Int64 = 483_257_242

    /// Pinned descriptor for `TranscriptionModelStore.installModelDirectory`.
    public static func tdtV3Descriptor() throws -> TranscriptionModelDescriptor {
        try TranscriptionModelDescriptor(
            identifier: "parakeet-tdt-0.6b-v3-int8",
            fileName: directoryName,
            sha256: tdtV3TreeSHA256,
            expectedByteCount: tdtV3ByteCount,
            storage: .directory
        )
    }
}
