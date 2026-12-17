import ZIPFoundation
import Foundation
import Testing
@testable import Seal

struct CertificateFileRoutingTests {
    @Test func distinguishesCertificateBackupFromIPA() throws {
        func input(_ names: [String]) throws -> ImportedSigningCertificateSheet.Input? {
            let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".ZIP")
            defer { try? FileManager.default.removeItem(at: url) }
            let archive = try Archive(url: url, accessMode: .create)
            for name in names {
                let bytes = Data(name.utf8)
                try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(bytes.count)) {
                    bytes.subdata(in: Int($0)..<(Int($0) + $1))
                }
            }
            return try ImportedSigningCertificateSheet.inputIfCertificate(url)
        }
        let cert = try #require(try input(["__MACOSX/._test.p12", "A/._test.p12", "A/test.P12", "A/test.mobileprovision"]))
        #expect(cert.p12 == Data("A/test.P12".utf8))
        #expect(cert.profiles == [Data("A/test.mobileprovision".utf8)])
        #expect(try input(["Build/App.ipa", "test.p12"]) == nil)
        #expect(try input(["Payload/Demo.app/Info.plist", "Payload/Demo.app/test.p12"]) == nil)
        #expect(try input(["notes.txt"]) == nil)
        #expect(throws: (any Error).self) { _ = try input(["test.p12"]) }
    }
}

@MainActor
struct CertificateImportDraftTests {
    @Test func failureAfterValidArchiveCannotSubmitTheOldFiles() {
        var draft = ImportedSigningCertificateSheet.Draft()
        draft.apply(.archive(Data([1]), [Data([2])], "OLD.ZIP"))
        draft.password = "example"
        #expect(draft.isArchive && draft.canImport)
        draft.invalidate(.archive)
        #expect(!draft.canImport)
        #expect(draft.certificate == nil && draft.profiles.isEmpty)
        #expect(draft.name.isEmpty && draft.password.isEmpty)
    }

    @Test func changedKeyMustNotReuseOldProfilesOrPassword() {
        var draft = ImportedSigningCertificateSheet.Draft()
        draft.apply(.profiles([Data([2])]))
        draft.apply(.certificate(Data([1]), "same.p12"))
        draft.password = "example"
        #expect(draft.canImport)
        draft.apply(.certificate(Data([3]), "same.p12"))
        #expect(draft.certificate == Data([3]))
        #expect(!draft.canImport && draft.password.isEmpty)
        draft.apply(.profiles([Data([4])]))
        #expect(draft.canImport && draft.profiles == [Data([4])])
        draft.invalidate(.profiles)
        #expect(!draft.canImport && draft.certificate == Data([3]))
    }

    @Test func sharedInputCanBeReplacedByAnotherArchiveWithTheSameName() {
        let input = ImportedSigningCertificateSheet.Input(p12: Data([1]), profiles: [Data([2])], name: "A.zip")
        var draft = ImportedSigningCertificateSheet.Draft(input: input)
        draft.password = "example"
        draft.apply(.archive(Data([3]), [Data([4])], "A.zip"))
        #expect(draft.certificate == Data([3]) && draft.profiles == [Data([4])])
        #expect(draft.isArchive && draft.canImport && draft.password.isEmpty)
        draft.invalidate(.certificate)
        #expect(!draft.canImport)
    }
}
