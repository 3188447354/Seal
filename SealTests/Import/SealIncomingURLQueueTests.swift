import Foundation
import Testing
@testable import Seal

@MainActor
struct SealIncomingURLQueueTests {
    @Test func coldAndWarmDeliveryCoalesceUntilFinished() {
        let queue = SealIncomingURLQueue()
        let file = URL.temporaryDirectory.appending(path: "Example.ipa")
        var events = 0
        queue.diagnostic = { _ in events += 1 }
        queue.enqueue(file)
        queue.enqueue(file)
        #expect(queue.requests.count == 1)
        let request = queue.take(at: 0)
        queue.enqueue(file)
        #expect(queue.requests.isEmpty)
        queue.finish(request, accepted: false)
        queue.enqueue(file)
        #expect(events == 2)
        #expect(queue.requests.first?.id != request.id)
    }

    @Test func separateFilesAndDeepLinksSurvive() throws {
        let queue = SealIncomingURLQueue()
        let first = URL.temporaryDirectory.appending(path: "A/Test.ipa")
        let second = URL.temporaryDirectory.appending(path: "B/Test.ipa")
        let link = try #require(URL(string: "seal://example"))
        for url in [first, second, link] { queue.enqueue(url) }
        #expect(queue.take(at: 2).url == link)
        #expect(queue.requests.map(\.url) == [first, second])
    }

    @Test func onlyAcceptedInboxCopiesAreRemoved() async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let file = inbox.appending(path: "Test.IPA")
        let external = root.appending(path: "Test.IPA")
        for url in [file, external, inbox.appending(path: "note.txt")] { try Data([1]).write(to: url) }
        let queue = SealIncomingURLQueue(inbox: inbox)
        queue.recoverInbox()
        for _ in 0..<100 where queue.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(queue.requests.count == 1)
        #expect(queue.requests.first?.url.lastPathComponent == "Test.IPA")
        queue.finish(queue.take(at: 0), accepted: false)
        #expect(files.fileExists(atPath: file.path))
        for url in [file, external] {
            queue.enqueue(url)
            queue.finish(queue.take(at: 0), accepted: true)
        }
        #expect(!files.fileExists(atPath: file.path))
        #expect(files.fileExists(atPath: external.path))
    }

    @Test func deliveryAliasesShareOneKey() {
        let queue = SealIncomingURLQueue()
        queue.enqueue(URL(fileURLWithPath: "/private/var/mobile/Example.ipa"))
        queue.enqueue(URL(fileURLWithPath: "/var/mobile/Example.ipa"))
        #expect(queue.requests.count == 1)
    }

    @Test func inboxAndExternalCopyImportOnceButDifferentContentsSurvive() async throws {
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let inbox = root.appending(path: "Inbox", directoryHint: .isDirectory)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let one = root.appending(path: "Seal.ipa")
        let two = inbox.appending(path: "Seal 2.ipa")
        let three = inbox.appending(path: "Seal.ipa")
        try Data([1,2,3]).write(to: one)
        try fm.copyItem(at: one, to: two)
        try Data([1,2,4]).write(to: three)
        let queue = SealIncomingURLQueue(inbox: inbox)
        var imported: [URL] = []
        for url in [one, two, three] { queue.enqueue(url) }
        while !queue.requests.isEmpty {
            let request = queue.take(at: 0)
            _ = await queue.importOnce(request) { _ in imported.append(request.url); return true }
        }
        #expect(imported == [one, three])
        #expect(fm.fileExists(atPath: one.path))
        #expect(!fm.fileExists(atPath: two.path))
        #expect(!fm.fileExists(atPath: three.path))
    }

    @Test func failureAndLaterNewShareCanRetry() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".ipa")
        try Data([4,5,6]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = SealIncomingURLQueue(duplicateWindow: .milliseconds(80))
        var attempts = 0
        func submit(_ succeeds: Bool) async {
            queue.enqueue(url)
            let request = queue.take(at: 0)
            _ = await queue.importOnce(request) { _ in attempts += 1; return succeeds }
        }
        await submit(false)
        await submit(true)
        await submit(true)
        #expect(attempts == 2)
        try await Task.sleep(for: .milliseconds(120))
        await submit(true)
        #expect(attempts == 3)
    }

    @Test func temporaryFileCanDisappearBeforeCallbackReturnsToProvider() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".IPA")
        let bytes = Data([1, 4, 5, 8])
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let queue = SealIncomingURLQueue()
        var messages = [String]()
        queue.diagnostic = { messages.append($0) }
        queue.enqueue(file, via: "场景副本")
        try FileManager.default.removeItem(at: file)
        let request = queue.take(at: 0)
        let copy = await request.importURL
        #expect(SealPickedFileCopy.owns(copy))
        #expect(try Data(contentsOf: copy) == bytes)
        #expect(messages.count == 1 && !messages[0].contains(file.lastPathComponent))
        queue.finish(request, accepted: true)
    }

    @Test func snapshotRejectsSymlinksEmptyFilesAndDirectories() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString + ".ipa", directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let link = root.appending(path: "Alias.ipa")
        let file = root.appending(path: "Empty.ipa")
        try Data().write(to: file)
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(SealPickedFileCopy.cloneTemporaryArchive(root) == nil)
        #expect(SealPickedFileCopy.cloneTemporaryArchive(file) == nil)
        try Data([1]).write(to: file)
        #expect(SealPickedFileCopy.cloneTemporaryArchive(link) == nil)
    }

    @Test func providerCanRemoveOriginalWhileConfirmationIsPending() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".ipa")
        let contents = Data([9, 7, 6, 4])
        try contents.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let queue = SealIncomingURLQueue()
        queue.enqueue(url)
        let request = queue.take(at: 0)
        let copy = await request.importURL
        try #require(SealPickedFileCopy.owns(copy))
        try FileManager.default.removeItem(at: url)
        let accepted = await queue.importOnce(request) { delivered in
            (try? Data(contentsOf: delivered)) == contents
        }
        #expect(accepted)
    }

    @Test func recoversLateNonemptyInboxDeliveryOnlyOnceEvenAfterFailure() async throws {
        let fm = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let inboxFile = root.appending(path: "Delivery.ipa")
        try Data().write(to: inboxFile)
        let queue = SealIncomingURLQueue(inbox: root)
        queue.recoverInbox()
        try await Task.sleep(for: .milliseconds(120))
        #expect(queue.requests.isEmpty)
        try Data([1, 2, 3]).write(to: inboxFile)
        for _ in 0..<100 where queue.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(queue.requests.count == 1)
        let request = queue.take(at: 0)
        let delivered = await request.importURL
        #expect(SealIncomingURL.identity(delivered) == SealIncomingURL.identity(inboxFile))
        queue.finish(request, accepted: false)
        try await Task.sleep(for: .milliseconds(1_350))
        #expect(queue.requests.isEmpty)
        #expect(fm.fileExists(atPath: inboxFile.path))
    }

    @Test func temporaryAndDocumentsInboxCoalesceAndCleanUpOnlyAcceptedCopies() async throws {
        let manager = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: root) }
        let documents = root.appending(path: "Documents/Inbox", directoryHint: .isDirectory)
        let temporary = root.appending(path: "tmp/org.example.seal-Inbox", directoryHint: .isDirectory)
        for directory in [documents, temporary] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let first = documents.appending(path: "Shared.ipa")
        let second = temporary.appending(path: "Shared 2.ipa")
        let other = temporary.appending(path: "Unrelated.txt")
        for url in [first, second, other] { try Data([8, 6, 4]).write(to: url) }
        let queue = SealIncomingURLQueue(inbox: documents, temporaryInbox: temporary)
        queue.recoverInbox()
        for _ in 0..<100 where queue.requests.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        try #require(queue.requests.count == 2)
        var delivered = 0
        while !queue.requests.isEmpty {
            let request = queue.take(at: 0)
            _ = await queue.importOnce(request) { _ in delivered += 1; return true }
        }
        #expect(delivered == 1)
        #expect(!manager.fileExists(atPath: first.path))
        #expect(!manager.fileExists(atPath: second.path))
        #expect(manager.fileExists(atPath: other.path))
    }

    @Test func pickerReservationTracksIndependentPresentations() {
        let queue = SealIncomingURLQueue()
        let first = NSObject()
        let second = NSObject()
        #expect(!queue.temporaryInboxReserved)
        queue.beginPickingFiles(first)
        queue.beginPickingFiles(second)
        queue.endPickingFiles(first)
        #expect(queue.temporaryInboxReserved)
        queue.endPickingFiles(second)
        #expect(!queue.temporaryInboxReserved)
        queue.isPickingFile = { true }
        #expect(queue.temporaryInboxReserved)
    }

    @Test func temporaryInboxLeavesManualPickerAndSymbolicLinksAlone() async throws {
        let manager = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let temporary = root.appending(path: "org.example.seal-Inbox", directoryHint: .isDirectory)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let file = temporary.appending(path: "Manual.ipa")
        let link = temporary.appending(path: "Alias.ipa")
        try Data([9]).write(to: file)
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        let documents = root.appending(path: "Documents/Inbox")
        let queue = SealIncomingURLQueue(inbox: documents, temporaryInbox: temporary)
        let picker = NSObject()
        queue.beginPickingFiles(picker)
        queue.recoverInbox()
        try await Task.sleep(for: .milliseconds(450))
        #expect(queue.requests.isEmpty)
        #expect(manager.fileExists(atPath: file.path))
        queue.endPickingFiles(picker)
        let next = SealIncomingURLQueue(inbox: documents, temporaryInbox: temporary)
        next.recoverInbox()
        for _ in 0..<100 where next.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(next.requests.map(\.url.lastPathComponent) == ["Manual.ipa"])
        let request = next.take(at: 0)
        next.finish(request, accepted: false)
        #expect(manager.fileExists(atPath: file.path))
    }
}
