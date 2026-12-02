import Foundation

public actor TranscriptionModelStore {
    public let directoryURL: URL
    private var verifiedFingerprints: [String: String] = [:]

    public init(directoryURL: URL? = nil) throws {
        let resolvedDirectory: URL

        if let directoryURL {
            resolvedDirectory = directoryURL
        } else {
            guard let applicationSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                throw TranscriptionModelError.storageUnavailable(
                    "The application support directory is unavailable."
                )
            }

            resolvedDirectory = applicationSupport
                .appendingPathComponent("AudioNexus", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
        }

        do {
            try FileManager.default.createDirectory(
                at: resolvedDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            throw TranscriptionModelError.storageUnavailable(
                error.localizedDescription
            )
        }

        self.directoryURL = resolvedDirectory.standardizedFileURL
    }

    /// Returns the installed model URL, or nil if absent.
    ///
    /// By default (`verifyIntegrity: true`, `useCachedValidation: false`)
    /// the whole model is re-hashed on every call: safe, but slow for
    /// multi-GB models. With `useCachedValidation: true`, a model already
    /// fully verified by this store instance is trusted as long as the
    /// path, size and modification time of every file are unchanged; any
    /// change triggers a full re-hash. The cache is in memory only, so the
    /// first lookup after launch always hashes in full. A same-size,
    /// same-mtime edit would not be detected; use the default when that
    /// matters.
    public func installedModelURL(
        for descriptor: TranscriptionModelDescriptor,
        verifyIntegrity: Bool = true,
        useCachedValidation: Bool = false
    ) throws -> URL? {
        let modelURL = destinationURL(for: descriptor)

        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            verifiedFingerprints[modelURL.path] = nil
            return nil
        }

        if verifyIntegrity {
            if useCachedValidation,
               let cached = verifiedFingerprints[modelURL.path],
               cached == (try? ModelFileChecksum.statFingerprint(of: modelURL)) {
                return modelURL
            }
            try validateModel(at: modelURL, descriptor: descriptor)
            verifiedFingerprints[modelURL.path] =
                try? ModelFileChecksum.statFingerprint(of: modelURL)
        }

        return modelURL
    }

    public func installModel(
        from sourceURL: URL,
        descriptor: TranscriptionModelDescriptor
    ) throws -> URL {
        guard descriptor.storage == .file else {
            throw TranscriptionModelError.invalidDescriptor(
                "Use installModelDirectory for directory models."
            )
        }
        return try install(from: sourceURL, descriptor: descriptor)
    }

    /// Copies `sourceDirectory` into the store, validates the tree hash and
    /// byte count, then renames it into place atomically. An existing valid
    /// install is returned without copying.
    public func installModelDirectory(
        _ descriptor: TranscriptionModelDescriptor,
        from sourceDirectory: URL
    ) throws -> URL {
        guard descriptor.storage == .directory else {
            throw TranscriptionModelError.invalidDescriptor(
                "Use installModel for single-file models."
            )
        }
        return try install(from: sourceDirectory, descriptor: descriptor)
    }

    /// Computes the pin (tree hash) for a model directory.
    public static func treeSHA256(of directory: URL) throws -> String {
        try ModelFileChecksum.treeHash(of: directory).sha256
    }

    private func install(
        from sourceURL: URL,
        descriptor: TranscriptionModelDescriptor
    ) throws -> URL {
        let modelURL = destinationURL(for: descriptor)

        if FileManager.default.fileExists(atPath: modelURL.path) {
            do {
                try validateModel(at: modelURL, descriptor: descriptor)
                verifiedFingerprints[modelURL.path] =
                    try? ModelFileChecksum.statFingerprint(of: modelURL)
                return modelURL
            } catch let error as TranscriptionModelError {
                switch error {
                case .checksumMismatch, .unexpectedByteCount,
                     .unsafeModelContent:
                    try? FileManager.default.removeItem(at: modelURL)
                    verifiedFingerprints[modelURL.path] = nil
                default:
                    throw error
                }
            }
        }

        let partialURL = directoryURL
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("partial")
        defer { try? FileManager.default.removeItem(at: partialURL) }

        do {
            try FileManager.default.copyItem(
                at: sourceURL,
                to: partialURL
            )
            try validateModel(at: partialURL, descriptor: descriptor)

            try FileManager.default.moveItem(
                at: partialURL,
                to: modelURL
            )
            verifiedFingerprints[modelURL.path] =
                try? ModelFileChecksum.statFingerprint(of: modelURL)

            return modelURL
        } catch let error as TranscriptionModelError {
            throw error
        } catch {
            throw TranscriptionModelError.fileOperationFailed(
                error.localizedDescription
            )
        }
    }

    public func downloadAndInstall(
        _ descriptor: TranscriptionModelDescriptor
    ) async throws -> URL {
        guard descriptor.storage == .file else {
            throw TranscriptionModelError.invalidDescriptor(
                "downloadAndInstall supports only single-file models."
            )
        }
        guard let downloadURL = descriptor.downloadURL else {
            throw TranscriptionModelError.downloadURLMissing(
                descriptor.identifier
            )
        }
        guard downloadURL.scheme?.lowercased() == "https" else {
            throw TranscriptionModelError.insecureDownloadURL
        }

        do {
            let (temporaryURL, response) = try await URLSession.shared.download(
                from: downloadURL
            )

            guard response.url?.scheme?.lowercased() == "https" else {
                throw TranscriptionModelError.insecureDownloadURL
            }
            if let httpResponse = response as? HTTPURLResponse,
               !(200..<300).contains(httpResponse.statusCode) {
                throw TranscriptionModelError.unexpectedHTTPStatus(
                    httpResponse.statusCode
                )
            }

            return try install(
                from: temporaryURL,
                descriptor: descriptor
            )
        } catch let error as TranscriptionModelError {
            throw error
        } catch {
            throw TranscriptionModelError.downloadFailed(
                error.localizedDescription
            )
        }
    }

    public func removeModel(
        _ descriptor: TranscriptionModelDescriptor
    ) throws {
        let modelURL = destinationURL(for: descriptor)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw TranscriptionModelError.modelNotInstalled(
                descriptor.identifier
            )
        }

        do {
            try FileManager.default.removeItem(at: modelURL)
            verifiedFingerprints[modelURL.path] = nil
        } catch {
            throw TranscriptionModelError.fileOperationFailed(
                error.localizedDescription
            )
        }
    }

    private func destinationURL(
        for descriptor: TranscriptionModelDescriptor
    ) -> URL {
        directoryURL.appendingPathComponent(descriptor.fileName)
    }

    private func validateModel(
        at modelURL: URL,
        descriptor: TranscriptionModelDescriptor
    ) throws {
        let actualChecksum: String
        var actualByteCount: Int64

        switch descriptor.storage {
        case .file:
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(
                    atPath: modelURL.path
                )
            } catch {
                throw TranscriptionModelError.fileOperationFailed(
                    error.localizedDescription
                )
            }
            actualByteCount = (
                attributes[.size] as? NSNumber
            )?.int64Value ?? -1
            actualChecksum = ""
        case .directory:
            let tree = try ModelFileChecksum.treeHash(of: modelURL)
            actualByteCount = tree.byteCount
            actualChecksum = tree.sha256
        }

        if let expectedByteCount = descriptor.expectedByteCount,
           actualByteCount != expectedByteCount {
            throw TranscriptionModelError.unexpectedByteCount(
                expected: expectedByteCount,
                actual: actualByteCount
            )
        }

        let checksum = descriptor.storage == .file
            ? try ModelFileChecksum.sha256(of: modelURL)
            : actualChecksum
        guard checksum == descriptor.sha256 else {
            throw TranscriptionModelError.checksumMismatch(
                expected: descriptor.sha256,
                actual: checksum
            )
        }
    }
}
