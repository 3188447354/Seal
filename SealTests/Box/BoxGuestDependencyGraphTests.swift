import Foundation
import XCTest
@testable import Seal

final class BoxGuestDependencyGraphTests: XCTestCase {
    private func withBundle(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = root.appendingPathComponent("Guest")
        try body(root, main)
    }

    func testClassifiesSystemAndMissingDependenciesWithoutExecutingCode() throws {
        try withBundle { root, main in
            let image = BoxGuestImageInfo(architecture: "arm64", minimumOS: 0x001a0000,
                entryOffset: 128, dependencies: ["/usr/lib/libSystem.B.dylib", "@rpath/missing.dylib",
                    "@loader_path/weak.dylib", "@loader_path/../outside.dylib"],
                weakDependencies: ["@loader_path/weak.dylib"], runpaths: ["@executable_path/Frameworks"])
            let result = try BoxGuestDependencyGraph.inspect(bundle: root, executable: main, images: [image])
            XCTAssertEqual(result, [.init(architecture: "arm64", bundledImages: 0, systemReferences: 1,
                                          missingRequired: 2, missingWeak: 1)])
        }
    }

    func testCancellationAndInvalidBundledImage() throws {
        try withBundle { root, main in
            let path = root.appendingPathComponent("Broken.dylib")
            try Data(repeating: 0, count: 32).write(to: path)
            let image = BoxGuestImageInfo(architecture: "arm64", minimumOS: 0x001a0000,
                entryOffset: 128, dependencies: ["@loader_path/Broken.dylib"],
                weakDependencies: [], runpaths: [])
            XCTAssertThrowsError(try BoxGuestDependencyGraph.inspect(bundle: root, executable: main, images: [image]))
            XCTAssertThrowsError(try BoxGuestDependencyGraph.inspect(bundle: root, executable: main, images: [image], cancelled: { true })) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
    }
}
