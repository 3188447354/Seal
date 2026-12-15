import XCTest
@testable import Seal

final class BoxHomePresentationTests: XCTestCase {
    func testSearchByNameOrBundleID() {
        let app = BoxAppRowModel(id: UUID(), name: "轻小说文库", version: "0.5.6",
                                 bundleIdentifier: "org.mewx.wenku8Flutter")
        XCTAssertTrue(app.matches("  "))
        XCTAssertTrue(app.matches("轻小说"))
        XCTAssertTrue(app.matches("WENKU8"))
        XCTAssertFalse(app.matches("录音机"))
    }

    func testUnknownMetadataIsNotFabricated() {
        let app = BoxAppRowModel(id: UUID(), name: "Test", version: "1.0",
                                 bundleIdentifier: "com.example.test")
        XCTAssertEqual(app.identitySubtitle, "v1.0")
        XCTAssertEqual(app.iconStatusTitle, "—")
        XCTAssertNil(app.activeContainerName)
        XCTAssertNil(app.runtimeModeTitle)
        XCTAssertNil(app.pluginCount)
    }

    func testDrawerIdentityUsesRealMetadata() {
        var app = BoxAppRowModel(id: UUID(), name: "Test", version: "1.0",
                                 bundleIdentifier: "com.example.test",
                                 packageSize: 1_000_000, usesCustomIcon: false)
        XCTAssertEqual(app.iconStatusTitle, "使用原图")
        XCTAssertTrue(app.identitySubtitle.hasPrefix("v1.0 · "))
        app.usesCustomIcon = true
        XCTAssertEqual(app.iconStatusTitle, "已自定义")
        XCTAssertEqual(BoxAppDrawerAction.allCases.map(\.rawValue),
                       ["App 名称", "App 图标", "容器管理", "运行设置", "插件", "关闭客应用", "移除应用"])
    }
}
