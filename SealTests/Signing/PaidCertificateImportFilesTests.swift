import Foundation
import Testing
@testable import Seal

struct PaidCertificateImportFilesTests {
    @Test func acceptsMixedSelectionAndPreservesPreviousSelections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let p12 = root.appendingPathComponent("a.p12")
        let second = root.appendingPathComponent("b.P12")
        let profile = root.appendingPathComponent("a.mobileprovision")
        let otherProfile = root.appendingPathComponent("b.mobileprovision")
        try Data([1]).write(to: p12)
        try Data([2]).write(to: second)
        try Data([3]).write(to: profile)
        try Data([4]).write(to: otherProfile)
        var files = PaidCertificateImportFiles()
        try files.append([p12, profile])
        try files.append([p12, second, profile, otherProfile])
        #expect(files.certificates.map(\.data) == [Data([1]), Data([2])])
        #expect(files.profiles == [Data([3]), Data([4])])
    }

    @Test func invalidFileDoesNotPartiallyReplaceDraft() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let p12 = root.appendingPathComponent("a.p12")
        let profile = root.appendingPathComponent("a.mobileprovision")
        let invalid = root.appendingPathComponent("bad.txt")
        try Data([1]).write(to: p12)
        try Data([2]).write(to: profile)
        try Data([3]).write(to: invalid)
        var files = PaidCertificateImportFiles()
        try files.append([p12])
        #expect(throws: ImportFailure.self) { try files.append([profile, invalid]) }
        #expect(files.certificates.count == 1)
        #expect(files.profiles.isEmpty)
        let folder = root.appendingPathComponent("folder.p12", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(throws: ImportFailure.self) { try files.append([folder]) }
        #expect(files.certificates.count == 1)
    }
}
