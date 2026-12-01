import CryptoKit
import Foundation

enum ModelFileChecksum {
    static func sha256(of fileURL: URL) throws -> String {
        do {
            let fileHandle = try FileHandle(forReadingFrom: fileURL)
            defer { try? fileHandle.close() }

            var hasher = SHA256()

            while let data = try fileHandle.read(upToCount: 1_048_576),
                  !data.isEmpty {
                hasher.update(data: data)
            }

            return hasher.finalize()
                .map { String(format: "%02x", $0) }
                .joined()
        } catch {
            throw TranscriptionModelError.fileOperationFailed(
                error.localizedDescription
            )
        }
    }

    /// Tree hash of a directory: SHA-256 over the lines
    /// `<relative path>\0<file sha256 hex>\n`, sorted by UTF-8 bytes of the
    /// relative path, one per regular file. Hidden files (including
    /// `.DS_Store`) are included. Empty directories carry no files and so do
    /// not affect the hash. Symlinks, special files and entries escaping the
    /// root are rejected.
    static func treeHash(
        of directory: URL
    ) throws -> (sha256: String, byteCount: Int64) {
        let entries = try regularFiles(in: directory)
        var hasher = SHA256()
        var total: Int64 = 0

        for entry in entries {
            let digest = try sha256(of: entry.url)
            hasher.update(data: Data(
                (entry.path + "\0" + digest + "\n").utf8
            ))
            total += entry.size
        }

        let hex = hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
        return (hex, total)
    }

    /// Cheap change detector: path, size and mtime of every file.
    static func statFingerprint(of url: URL) throws -> String {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ) else { return "missing" }

        if !isDirectory.boolValue {
            let values = try statValues(url)
            return "\(values.size):\(values.mtime)"
        }
        return try regularFiles(in: url)
            .map { "\($0.path):\($0.size):\($0.mtime)" }
            .joined(separator: "\n")
    }

    struct Entry {
        let path: String
        let url: URL
        let size: Int64
        let mtime: Double
    }

    private static func statValues(
        _ url: URL
    ) throws -> (size: Int64, mtime: Double) {
        do {
            let values = try url.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey,
            ])
            return (
                Int64(values.fileSize ?? -1),
                values.contentModificationDate?.timeIntervalSince1970 ?? 0
            )
        } catch {
            throw TranscriptionModelError.fileOperationFailed(
                error.localizedDescription
            )
        }
    }

    static func regularFiles(in directory: URL) throws -> [Entry] {
        let root = directory.standardizedFileURL
        let keys: [URLResourceKey] = [
            .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey,
        ]

        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?
            .isSymbolicLink != true
        else {
            throw TranscriptionModelError.unsafeModelContent(
                "The model root is a symbolic link."
            )
        }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            throw TranscriptionModelError.fileOperationFailed(
                "Cannot enumerate \(root.path)."
            )
        }

        let rootComponents = root.pathComponents
        var entries: [Entry] = []

        for case let url as URL in enumerator {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: Set(keys))
            } catch {
                throw TranscriptionModelError.fileOperationFailed(
                    error.localizedDescription
                )
            }
            let components = url.standardizedFileURL.pathComponents
            guard components.count > rootComponents.count,
                  Array(components.prefix(rootComponents.count))
                    == rootComponents
            else {
                throw TranscriptionModelError.unsafeModelContent(
                    "Path escapes the model root: \(url.path)"
                )
            }
            let relative = components.dropFirst(rootComponents.count)
            guard !relative.contains(".."), !relative.contains(".") else {
                throw TranscriptionModelError.unsafeModelContent(
                    "Invalid path: \(url.path)"
                )
            }
            let path = relative.joined(separator: "/")

            if values.isSymbolicLink == true {
                throw TranscriptionModelError.unsafeModelContent(
                    "Symbolic link in model: \(path)"
                )
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                throw TranscriptionModelError.unsafeModelContent(
                    "Not a regular file: \(path)"
                )
            }
            let stat = try statValues(url)
            entries.append(Entry(
                path: path, url: url, size: stat.size, mtime: stat.mtime
            ))
        }

        return entries.sorted {
            Array($0.path.utf8).lexicographicallyPrecedes(Array($1.path.utf8))
        }
    }
}
