import Testing
@testable import Seal

struct ArchivePathValidatorTests {
    @Test(arguments: [
        "Payload/Demo.app/Info.plist",
        "Payload/Demo.app/PlugIns/Share.appex/Info.plist",
        // Dot components, doubled separators and trailing-slash
        // directory entries from third-party packers are harmless.
        "Payload/.",
        "./Payload/",
        "Payload//Demo.app/",
        "Payload/Demo.app/./Info.plist",
        "./Payload/Demo.app/Info.plist"
    ])
    func acceptsRelativeIPAPaths(path: String) {
        #expect(ArchivePathValidator.isSafe(path) == true)
    }

    @Test(arguments: [
        (".", ""),
        ("./", ""),
        ("Payload/.", "Payload"),
        ("./Payload/", "Payload"),
        ("Payload//Demo.app/", "Payload/Demo.app"),
        ("Payload/Demo.app/./Info.plist", "Payload/Demo.app/Info.plist"),
        ("./Payload//Demo.app//Info.plist", "Payload/Demo.app/Info.plist")
    ])
    func normalizesDotAndEmptyComponents(path: String, expected: String) {
        #expect(ArchivePathValidator.normalizedArchivePath(path) == expected)
    }

    @Test(arguments: [
        "/Payload/Demo.app/Info.plist",
        "../outside",
        "Payload/../outside",
        "./../outside",
        "Payload/./../../outside",
        "Payload\\Demo.app\\Info.plist",
        "C:/Payload/Demo.app/Info.plist",
        "./C:/Payload/Demo.app/Info.plist",
        "",
        ".",
        "./"
    ])
    func rejectsTraversalAndPlatformSpecificPaths(path: String) {
        #expect(ArchivePathValidator.isSafe(path) == false)
    }

    @Test(arguments: [
        "/Payload/Demo.app/Info.plist",
        "../outside",
        "Payload/../outside",
        "C:/Payload/Demo.app/Info.plist",
        ""
    ])
    func normalizationRejectsEscapes(path: String) {
        #expect(ArchivePathValidator.normalizedArchivePath(path) == nil)
    }

    @Test
    func mainInfoPlistRecognitionNormalizes() {
        #expect(IPAArchivePathPolicy.isMainInfoPlist("./Payload/Demo.app/Info.plist"))
        #expect(IPAArchivePathPolicy.isMainInfoPlist("Payload//Demo.app/./Info.plist"))
        #expect(!IPAArchivePathPolicy.isMainInfoPlist("Payload/Demo.app/PlugIns/Share.appex/Info.plist"))
        #expect(!IPAArchivePathPolicy.isMainInfoPlist("../Payload/Demo.app/Info.plist"))
    }
}
