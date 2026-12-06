import Foundation
import Testing
@testable import Seal

struct TemporaryCacheCleanupPolicyTests {
    @Test
    func protectsCurrentFilesAndPersistentDataWhileReclaimingAbandonedWork() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let cache = root.appendingPathComponent("Cache/Seal")
        let now = Date()
        let old = now.addingTimeInterval(-3600)
        func fixture(_ path: URL, modified: Date) throws -> URL {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            let file = path.appendingPathComponent("Input.ipa")
            try Data("fixture".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: path.path)
            return file
        }
        let abandoned = cache.appendingPathComponent("Temp/\(UUID())")
        _ = try fixture(abandoned, modified: old)
        let oldExport = cache.appendingPathComponent("Exports/\(UUID())")
        _ = try fixture(oldExport, modified: old)
        let current = cache.appendingPathComponent("Temp/\(UUID())")
        _ = try fixture(current, modified: now)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: current.path)
        let recent = cache.appendingPathComponent("Temp/\(UUID())")
        _ = try fixture(recent, modified: now.addingTimeInterval(-450))
        let icons = try fixture(cache.appendingPathComponent("SourceIcons/\(UUID())"), modified: old)
        let protected = try fixture(root.appendingPathComponent("Documents/Apps/\(UUID())"), modified: old)
        try fm.createSymbolicLink(at: cache.appendingPathComponent("Signing"), withDestinationURL: protected.deletingLastPathComponent().deletingLastPathComponent())
        let unknown = try fixture(cache.appendingPathComponent("Temp/unknown-download"), modified: old)
        let linked = cache.appendingPathComponent("Temp/\(UUID())")
        _ = try fixture(linked, modified: old)
        try fm.createSymbolicLink(at: linked.appendingPathComponent("external"), withDestinationURL: protected)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: linked.path)
        let count = try TemporaryCacheCleanupPolicy.removeAbandonedDirectories(in: cache, before: now.addingTimeInterval(-300), now: now)
        #expect(count == 2)
        #expect(!fm.fileExists(atPath: abandoned.path) && !fm.fileExists(atPath: oldExport.path))
        for keep in [current, recent, icons, protected, unknown, linked] { #expect(fm.fileExists(atPath: keep.path)) }
        let repeated = try TemporaryCacheCleanupPolicy.removeAbandonedDirectories(in: cache, before: now.addingTimeInterval(-300), now: now)
        #expect(repeated == 0)
    }
}
