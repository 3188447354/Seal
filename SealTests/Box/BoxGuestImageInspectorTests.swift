import Foundation
import XCTest
@testable import Seal

final class BoxGuestImageInspectorTests: XCTestCase {
    private func withImage(encrypted: Bool = false, badEntry: Bool = false,
                           _ body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data()
        func word(_ n: UInt32) {
            var le = n.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func wide(_ n: UInt64) {
            word(UInt32(truncatingIfNeeded: n)); word(UInt32(truncatingIfNeeded: n >> 32))
        }
        word(0xfeedfacf); word(0x0100000c); word(0); word(2)
        word(4); word(72 + 24 + 24 + 24); word(0); word(0)
        word(0x19); word(72)
        data.append(Data(repeating: 0, count: 16))
        wide(0); wide(4096); wide(0); wide(256)
        word(5); word(5); word(0); word(0)
        word(0x80000028); word(24); wide(badEntry ? 4096 : 240); wide(0)
        word(0x32); word(24); word(2); word(0x001a0000); word(0x001a0000); word(0)
        word(0x2c); word(24); word(0); word(0); word(encrypted ? 1 : 0); word(0)
        data.append(Data(repeating: 0, count: 256 - data.count))
        try data.write(to: url)
        try body(url)
    }

    func testReadOnlyExecutableEntryAndArchitecture() throws {
        try withImage { url in
            let before = try Data(contentsOf: url)
            let images = try BoxGuestImageInspector.inspect(url)
            XCTAssertEqual(images.first?.architecture, "arm64")
            XCTAssertEqual(images.first?.entryOffset, 240)
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    func testUnsignedImageCannotPassSystemSignatureValidation() throws {
        try withImage { url in
            XCTAssertNoThrow(try BoxGuestImageInspector.inspect(url))
            XCTAssertThrowsError(try BoxGuestImageInspector.inspect(url, verifySystemSignature: true))
        }
    }

    func testRejectsEncryptedOrInvalidEntry() throws {
        try withImage(encrypted: true) { XCTAssertThrowsError(try BoxGuestImageInspector.inspect($0)) }
        try withImage(badEntry: true) { XCTAssertThrowsError(try BoxGuestImageInspector.inspect($0)) }
    }
}
