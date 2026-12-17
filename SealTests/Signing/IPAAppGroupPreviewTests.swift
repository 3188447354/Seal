import Foundation
import Testing
import ZIPFoundation
@testable import Seal

struct IPAAppGroupPreviewTests {
    @Test func previewMapsMainAndExtensionsFromAnUnsignedArchive() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ipa")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            let archive = try Archive(url: file, accessMode: .create)
            func add(_ path: String, _ data: Data) throws {
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                                     compressionMethod: .deflate) { offset, count in
                    data.subdata(in: Int(offset)..<(Int(offset) + count))
                }
            }
            // Minimal unsigned Mach-O header, no load commands or executable instructions.
            let header = Data([0xcf, 0xfa, 0xed, 0xfe]) + Data(repeating: 0, count: 28)
            let base = "Folder/Payload/Demo.app/"
            for (path, suffix) in [("", ""), ("PlugIns/Share.appex/", ".share"),
                                   ("Watch/Watch.app/PlugIns/Watch.appex/", ".watch")] {
                let info = ["CFBundleIdentifier": "org.example.demo" + suffix, "CFBundleExecutable": "Test"]
                try add(base + path + "Info.plist",
                        PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0))
                try add(base + path + "Test", header)
            }
        }
        let items = try IPAAppGroupPreview.read(file, bundleID: "org.example.copy")
        #expect(items.map(\.id) == ["org.example.copy", "org.example.copy.share"])
        #expect(items.allSatisfy { $0.permissions.isEmpty })
    }
}
