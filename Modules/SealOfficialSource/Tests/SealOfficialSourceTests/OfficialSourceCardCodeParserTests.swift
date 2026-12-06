import XCTest
@testable import SealOfficialSource

final class OfficialSourceCardCodeParserTests: XCTestCase {
    private let code = "A1B2-C3D4-E5F6-0123-4567-89AB"

    func testRecognizesSupportedServerFormatsAndSurroundingText() {
        for input in [code, code.lowercased(), "a1b2c3d4e5f60123456789ab",
                      "卡密：\(code)\n请在 Seal 中兑换。", "A1B2 C3D4 E5F6\n0123 4567 89AB"] {
            XCTAssertEqual(OfficialSourceCardCodeParser.recognize(input), .found(code))
        }
    }

    func testRejectsUnrelatedIdentifiersAndPartialTokens() {
        for input in ["", "普通文字", "E20300101000000ABCDEF12", "00008000-0011223344556677",
                      "A1B2-C3D4-E5F6-0123", "FA1B2C3D4E5F60123456789AB0",
                      "XYZ\(code)END"] {
            XCTAssertEqual(OfficialSourceCardCodeParser.recognize(input), .notFound, input)
        }
    }

    func testRejectsCodesEmbeddedInLinksOrEmailAddresses() {
        for input in ["https://example.com/\(code)", "seal://redeem?code=\(code)",
                      "www.example.com/?code=\(code)", "a1b2c3d4e5f60123456789ab@example.com"] {
            XCTAssertEqual(OfficialSourceCardCodeParser.recognize(input), .notFound)
        }
    }

    func testDoesNotChooseBetweenDistinctCodes() {
        XCTAssertEqual(OfficialSourceCardCodeParser.recognize(
            "\(code)\n0123-4567-89AB-CDEF-0123-4567"), .multiple)
    }

    func testRepeatedSameCodeIsNotAmbiguous() {
        XCTAssertEqual(OfficialSourceCardCodeParser.recognize("\(code)\n\(code.lowercased())"), .found(code))
    }
}
