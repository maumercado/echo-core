import Foundation
import Testing
@testable import AudioNexusTranscription

private func makeTemp() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

private func makeModelDir(in root: URL) throws -> URL {
    let dir = root.appendingPathComponent("src.mlmodelc", isDirectory: true)
    let sub = dir.appendingPathComponent("weights", isDirectory: true)
    try FileManager.default.createDirectory(
        at: sub, withIntermediateDirectories: true
    )
    try Data("alpha".utf8).write(to: dir.appendingPathComponent("a.json"))
    try Data("beta!".utf8).write(to: sub.appendingPathComponent("w.bin"))
    try Data("hidden".utf8).write(to: dir.appendingPathComponent(".hid"))
    return dir
}

private func descriptor(for dir: URL) throws -> TranscriptionModelDescriptor {
    let tree = try ModelFileChecksum.treeHash(of: dir)
    return try TranscriptionModelDescriptor(
        identifier: "dir-model",
        fileName: "dir-model.mlmodelc",
        sha256: tree.sha256,
        expectedByteCount: tree.byteCount,
        storage: .directory
    )
}

@Test
func treeHashIsStableOrderIndependentAndCoversHiddenFiles() throws {
    let root = try makeTemp()
    defer { try? FileManager.default.removeItem(at: root) }
    let one = try makeModelDir(in: root)

    // Same content created in another order elsewhere.
    let other = root.appendingPathComponent("other", isDirectory: true)
    try FileManager.default.createDirectory(
        at: other.appendingPathComponent("weights"),
        withIntermediateDirectories: true
    )
    try Data("hidden".utf8).write(to: other.appendingPathComponent(".hid"))
    try Data("beta!".utf8).write(
        to: other.appendingPathComponent("weights/w.bin")
    )
    try Data("alpha".utf8).write(to: other.appendingPathComponent("a.json"))

    let hash = try TranscriptionModelStore.treeSHA256(of: one)
    #expect(hash == (try TranscriptionModelStore.treeSHA256(of: one)))
    #expect(hash == (try TranscriptionModelStore.treeSHA256(of: other)))
    #expect(hash.count == 64)

    try Data("x".utf8).write(to: other.appendingPathComponent(".hid"))
    #expect(hash != (try TranscriptionModelStore.treeSHA256(of: other)))
}

@Test
func directoryModelInstallsFindsAndRemoves() async throws {
    let root = try makeTemp()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try makeModelDir(in: root)
    let d = try descriptor(for: source)
    let store = try TranscriptionModelStore(
        directoryURL: root.appendingPathComponent("store")
    )

    #expect(try await store.installedModelURL(for: d) == nil)
    let url = try await store.installModelDirectory(d, from: source)
    #expect(try await store.installModelDirectory(d, from: source).path == url.path)
    #expect(try await store.installedModelURL(for: d)?.path == url.path)
    #expect(
        try await store.installedModelURL(for: d, useCachedValidation: true)?
            .path == url.path
    )
    let leftovers = try FileManager.default
        .contentsOfDirectory(atPath: await store.directoryURL.path)
        .filter { $0.hasSuffix(".partial") }
    #expect(leftovers.isEmpty)

    try await store.removeModel(d)
    #expect(try await store.installedModelURL(for: d) == nil)
}

@Test
func directoryModelDetectsTampering() async throws {
    let root = try makeTemp()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try makeModelDir(in: root)
    let d = try descriptor(for: source)
    let store = try TranscriptionModelStore(
        directoryURL: root.appendingPathComponent("store")
    )
    let url = try await store.installModelDirectory(d, from: source)

    func expectTamper() async {
        do {
            _ = try await store.installedModelURL(for: d)
            Issue.record("expected failure")
        } catch {}
    }

    // Modified file (same size, so the cache would not notice).
    let w = url.appendingPathComponent("weights/w.bin")
    try Data("gamma".utf8).write(to: w)
    await expectTamper()
    try Data("beta!".utf8).write(to: w)
    #expect(try await store.installedModelURL(for: d)?.path == url.path)

    // Extra file.
    let extra = url.appendingPathComponent("extra")
    try Data("e".utf8).write(to: extra)
    await expectTamper()
    try FileManager.default.removeItem(at: extra)

    // Missing file.
    try FileManager.default.removeItem(at: w)
    await expectTamper()

    // Reinstall repairs a tampered install.
    let repaired = try await store.installModelDirectory(d, from: source)
    #expect(try await store.installedModelURL(for: d)?.path == repaired.path)
}

@Test
func directoryModelRejectsSymlinks() async throws {
    let root = try makeTemp()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try makeModelDir(in: root)
    let d = try descriptor(for: source)
    try FileManager.default.createSymbolicLink(
        at: source.appendingPathComponent("link"),
        withDestinationURL: root
    )
    let store = try TranscriptionModelStore(
        directoryURL: root.appendingPathComponent("store")
    )

    await #expect(throws: TranscriptionModelError.self) {
        _ = try await store.installModelDirectory(d, from: source)
    }
    #expect(throws: TranscriptionModelError.self) {
        _ = try TranscriptionModelStore.treeSHA256(of: source)
    }
}

@Test
func storageKindMismatchesAreRejected() async throws {
    let root = try makeTemp()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try makeModelDir(in: root)
    let d = try descriptor(for: source)
    let store = try TranscriptionModelStore(
        directoryURL: root.appendingPathComponent("store")
    )

    await #expect(throws: TranscriptionModelError.self) {
        _ = try await store.installModel(from: source, descriptor: d)
    }
    await #expect(throws: TranscriptionModelError.self) {
        _ = try await store.downloadAndInstall(d)
    }
}
