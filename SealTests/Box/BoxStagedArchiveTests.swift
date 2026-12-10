import Foundation
import CryptoKit
import XCTest
@testable import Seal

final class BoxStagedArchiveTests: XCTestCase {
    func testCopiesAndExtractsOnlyRequestedBundleAndCleansUp() throws {
        let source = try IPAArchiveFixture.make()
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let request = BoxLiveProcessRequest(version: 1, requestID: UUID(), appID: UUID(),
            containerID: UUID(), architectures: ["arm64"])
        let data = try Data(contentsOf: source)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let manifest = BoxGuestArchiveManifest(request: request, bundleIdentifier: "com.example.demo",
            byteCount: UInt64(data.count), sha256: hash)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var staged: BoxStagedArchive? = try BoxStagedArchive.receive(input, manifest: manifest)
        let root = try XCTUnwrap(staged?.root)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(staged?.executableURL)), Data(repeating: 0, count: 32))
        XCTAssertEqual(try Data(contentsOf: source), data)
        staged = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testRejectsDigestMismatchAndWrongBundleWithoutStagingResidue() throws {
        let source = try IPAArchiveFixture.make()
        let parent = source.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let data = try Data(contentsOf: source)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let request = BoxLiveProcessRequest(version: 1, requestID: UUID(), appID: UUID(),
            containerID: UUID(), architectures: ["arm64"])
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        for (id, digest) in [("com.example.demo", String(repeating: "0", count: 64)), ("com.example.other", hash)] {
            let manifest = BoxGuestArchiveManifest(request: request, bundleIdentifier: id,
                byteCount: UInt64(data.count), sha256: digest)
            XCTAssertThrowsError(try BoxStagedArchive.receive(handle, manifest: manifest, parent: parent))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), ["Fixture.ipa"])
        }
    }
}
