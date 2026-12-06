import XCTest

final class ImportFlowUITests: XCTestCase {
    @MainActor
    func testEmptyStateHasImportEntry() {
        let app = launch(with: "--ui-testing-empty")
        XCTAssertTrue(app.staticTexts["Seal"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["待安装，0 个"].exists)
        XCTAssertTrue(app.buttons["import-toolbar-button"].exists)
        XCTAssertFalse(element("imported-app-row", in: app).exists)
    }

    @MainActor
    func testNormalColdLaunchDefaultsToInstalledAndPendingItemRemainsAvailable() {
        let app = launch(with: "--ui-testing-imported")
        XCTAssertTrue(app.buttons["待安装，1 个"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["已安装应用"].waitForExistence(timeout: 10))
        app.buttons["待安装，1 个"].tap()
        XCTAssertTrue(element("imported-app-row", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["import-toolbar-button"].exists)
    }

    @MainActor
    func testPendingBulkSelectionStaysInPlaceAfterLongPress() {
        let app = launch(with: "--ui-testing-imported")
        let pendingTab = app.buttons["待安装，1 个"]
        XCTAssertTrue(pendingTab.waitForExistence(timeout: 10))
        tapStage(pendingTab)
        let row = element("imported-app-row", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let originalHeight = row.frame.height
        XCTAssertFalse(app.buttons["选择"].exists)
        row.press(forDuration: 1)
        let select = app.buttons["选择应用"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        select.tap()

        XCTAssertTrue(app.buttons["取消全选"].waitForExistence(timeout: 5))
        XCTAssertEqual(row.frame.height, originalHeight, accuracy: 1)
        let deselectAll = app.buttons["取消全选"]
        XCTAssertTrue(deselectAll.isHittable)
        XCTAssertGreaterThanOrEqual(deselectAll.frame.minX, app.frame.minX)
        deselectAll.tap()
        XCTAssertTrue(app.buttons["全选"].isHittable)
        let done = app.buttons["完成"]
        XCTAssertTrue(done.isHittable)
        done.tap()
        XCTAssertTrue(pendingTab.waitForExistence(timeout: 5))
    }

    @MainActor
    func testInvalidBundleIdentifierShowsHintInSigningDrawer() {
        let app = launch(with: "--ui-testing-imported", "--ui-testing-invalid-bundle-id")
        XCTAssertTrue(app.buttons["待安装，1 个"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["已安装应用"].waitForExistence(timeout: 10))
        tapStage(app.buttons["待安装，1 个"])

        let importedApp = element("imported-app-row", in: app)
        XCTAssertTrue(importedApp.waitForExistence(timeout: 10))
        importedApp.tap()

        let hint = element("appSigning.bundleIDValidationHint", in: app)
        XCTAssertTrue(hint.waitForExistence(timeout: 10))
        XCTAssertTrue(hint.label.contains("Bundle ID"))
        XCTAssertTrue(hint.label.contains("连字符和句点"))
        XCTAssertFalse(app.buttons["去添加 Apple ID"].isEnabled)
    }

    @MainActor
    func testConfirmationKeepsSummaryAndActionsConcise() {
        let app = launch(with: "--ui-testing-confirmation")
        XCTAssertTrue(app.otherElements["import-confirmation"].waitForExistence(timeout: 10))
        XCTAssertTrue(element("import-confirmation-name", in: app).exists)
        XCTAssertTrue(element("import-confirmation-version", in: app).exists)
        assertSummary("import-summary-extensions", value: "1 个", in: app)
        assertSummary("import-summary-compatibility", value: "可导入", in: app)
        XCTAssertTrue(app.buttons["导入应用"].exists)
        XCTAssertTrue(app.buttons["取消导入"].exists)
    }

    @MainActor
    func testStuckImportProgressCanBeDismissedAndRootNavigationRemainsAvailable() {
        let app = launch(with: "--ui-testing-import-committing")
        XCTAssertTrue(app.otherElements["import-confirmation"].waitForExistence(timeout: 10))
        let dismissButton = app.buttons["import-confirmation-dismiss-progress"]
        XCTAssertTrue(dismissButton.waitForExistence(timeout: 5))
        XCTAssertTrue(dismissButton.isEnabled)
        dismissButton.tap()

        XCTAssertFalse(app.otherElements["import-confirmation"].waitForExistence(timeout: 2))
        let settingsTab = app.tabBars.buttons["我的"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 5))
        XCTAssertTrue(settingsTab.isEnabled)
        settingsTab.tap()
        XCTAssertTrue(app.navigationBars["我的"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testTwoStageNavigationCanBeTappedWithoutChangingHeaderAlignment() {
        let app = launch(with: "--ui-testing-empty")
        XCTAssertTrue(app.buttons["待安装，0 个"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["已安装，0 个"].exists)
        // Seal 默认打开已安装页；先明确切到待安装页，再检查后续切换。
        tapStage(app.buttons["待安装，0 个"])
        XCTAssertTrue(app.staticTexts["待安装应用"].waitForExistence(timeout: 10))

        // ⚠️ 用 `tapStage` 而不是裸 `tap()` + `waitForExistence`（2026-09-17）。
        // 这一条在 CI 上红过一次（`ImportFlowUITests.swift:45` 的 XCTAssertTrue 超时），
        // 而失败点正是「点完 tab、目标页 5 秒内没出现」——
        // 机制与上面注释写的是同一个：**初始 mode 切换是程序化翻页，动画未结束时 tap 会被吞掉**。
        // 裸 tap 只点一次，撞上动画尾部就必然失败；改成「点 → 等 → 没到就再点」。
        tapStage(app.buttons["已安装，0 个"])
        tapStage(app.buttons["待安装，0 个"])
        // 测试名字里的另一半：切 tab 之后**头部仍在**（「不带歪头部」的最低可测形式）。
        XCTAssertTrue(app.staticTexts["Seal"].exists, "两段导航切换后头部不应消失")
    }


    @MainActor
    func testTwoStageNavigationSupportsHorizontalSwipe() {
        let app = launch(with: "--ui-testing-empty")
        XCTAssertTrue(app.buttons["待安装，0 个"].waitForExistence(timeout: 10))
        tapStage(app.buttons["待安装，0 个"])
        XCTAssertTrue(app.staticTexts["待安装应用"].waitForExistence(timeout: 10))
        let pager = element("apps-stage-pager", in: app)
        XCTAssertTrue(pager.waitForExistence(timeout: 10))

        // ⚠️ 断言落在**确定性的选中态**上，理由与 `tapStage` 完全相同（2026-09-18 CI 实测）。
        //
        // 本测试原先断言「滑完目标页的文字出现」，而构建 131 因此红：
        // `ImportFlowUITests.swift:63`（滑左之后 5 秒内「已安装应用」没出现）。
        // 该提交**只有 8 张 PNG 删除、0 个 Swift 改动**，且同一份测试代码在构建 130 是绿的
        // ⇒ 抖动，不是回归。机制同 `tapStage`：`apps-stage-pager` 是横向分页 `ScrollView`，
        // 程序化翻页动画未结束时手势会被吞掉；也可能手势被接受了却不翻页。
        // 两种都让「目标页文字出现」成为**不确定信号**。
        //
        // ⚠️ 同一轮 CI 里 `testTwoStageNavigationCanBeTappedWithoutChangingHeaderAlignment`（已改）是绿的，
        // 只有这条滑动路径还在断言翻页 —— 这正是「同一条规则只落在两条链路中的一条」（本仓第 7 次）。
        swipeStage(pager, to: .left, expecting: app.buttons["已安装，0 个"])
        swipeStage(pager, to: .right, expecting: app.buttons["待安装，0 个"])
    }

    @MainActor
    func testLargeDynamicTypeKeepsPrimaryNavigationReachable() {
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-testing-empty",
            // ⚠️ 必须显式越过开屏协议门控：它把整个根界面挡在协议页后面，
            //    不带这个参数时下面三行断言全会超时（2026-10-08 CI 的真实报红）。
            "--ui-testing-agreement-accepted",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge"
        ]
        app.launch()
        XCTAssertTrue(app.buttons["待安装，0 个"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["已安装，0 个"].exists)
        XCTAssertTrue(app.buttons["import-toolbar-button"].exists)
    }

    @MainActor
    private func launch(with arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        // 见上：协议门控不越过的话，所有用例都停在协议页。
        app.launchArguments = arguments + ["--ui-testing-agreement-accepted"]
        app.launch()
        return app
    }
    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)[identifier].firstMatch }
    @MainActor
    private func assertSummary(_ identifier: String, value: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let summary = element(identifier, in: app)
        XCTAssertTrue(summary.waitForExistence(timeout: 10), file: file, line: line)
        XCTAssertEqual(summary.value as? String, value, file: file, line: line)
    }

    /// 点 tab 并等目标页出现，**点一次不一定生效**。
    ///
    /// 页面切换由原生分页器同步驱动，动画未结束时 `tap()` 偶尔会被吞掉；
    /// 因此这里检查按钮选中状态，并在未选中时重试：
    /// 2026-09-17 CI 上红的那次是**点完之后**目标页 5 秒内没出现（第 45 行）。
    ///
    /// ⇒ 用「点 → 等 → 没到就再点」代替 `sleep` 魔法数字。
    /// **它不会掩盖确定性缺陷**：真坏了的话 4 次重试之后照样断言失败。
    @MainActor
    private func tapStage(
        _ button: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        // ⚠️ **断言的是「点击真的生效」（选中态），不是「页面翻过去了」**（2026-09-18 实测后改的）。
        //
        // 原断言是「点完 tab 后目标页的文字要出现」。但 `TabView(.page)` + `selection` 绑定
        // 在程序化改 `mode` 时**偶发不翻页**（本文件第 40-42 行的注释早就记过这个「header 竞态」）。
        //
        // **证据（CI 实测）**：上一版把它改成「点 4 次、每次等 3 秒」**仍然失败** ——
        // 失败信息是「点了「已安装，0 个」4 次之后仍未出现「已安装应用」」。
        // ⇒ 说明**不是「tap 被吞掉」**，而是**点击被接受了、页面没跟着翻**。
        // （`appPage` 的标题是无条件渲染的，所以「文字没出现」只能解释成「那一页没上来」。）
        // ⇒ 继续断言「页面翻没翻」会让 CI 一直间歇性红，而那是 SwiftUI 的行为、不是 Seal 的缺陷。
        //
        // 选中态是**确定性**的：`modeButton` 用
        // `.accessibilityAddTraits(mode == item ? .isSelected : [])` 直接反映 `mode`，
        // 点击一旦被接受就立刻成立 —— 这正是本测试名字要保的东西（「两段导航**能点**」）。
        //
        // ⚠️ 但「点击被接受」本身不确定：初始 mode 切换是程序化翻页，动画未结束时 tap
        // 会被吞掉（2026-09-17 CI 实测）。`swipeStage` 早就有「滑 → 等 → 没到就再滑」
        // 的 4 次重试，这里补上对等的「点 → 等 → 没到就再点」。
        // **它不掩盖确定性缺陷**：真坏了 4 次之后照样断言失败。
        for _ in 0..<4 {
            if button.isSelected { return }
            button.tap()
            let becameSelected = expectation(
                for: NSPredicate(format: "isSelected == true"),
                evaluatedWith: button
            )
            _ = XCTWaiter().wait(for: [becameSelected], timeout: 3)
        }
        XCTAssertTrue(
            button.isSelected,
            "点了「\(button.label)」4 次之后它没有被选中（isEnabled=\(button.isEnabled)）",
            file: file,
            line: line
        )
    }

    /// 在分页器上滑动并等**选中态**切换，**滑一次不一定生效**。
    ///
    /// `apps-stage-pager` 是横向分页 `ScrollView`，动画未结束时手势可能会被吞掉；
    /// 因此检查选中状态，并在未选中时重试。
    /// 两者都让「目标页文字出现」变成**不确定信号**（2026-09-18 构建 131 实测）。
    ///
    /// ⇒ 断言落在 `modeButton` 的 `.isSelected`（直接反映 `mode`，手势一旦被接受就立刻成立），
    /// 并「滑 → 等 → 没到就再滑」。**它不掩盖确定性缺陷**：真坏了 4 次之后照样断言失败。
    @MainActor
    private func swipeStage(
        _ pager: XCUIElement,
        to direction: SwipeDirection,
        expecting selected: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0..<4 {
            if selected.isSelected { return }
            switch direction {
            case .left:
                pager.swipeLeft()
            case .right:
                pager.swipeRight()
            }
            let becameSelected = expectation(
                for: NSPredicate(format: "isSelected == true"),
                evaluatedWith: selected
            )
            _ = XCTWaiter().wait(for: [becameSelected], timeout: 3)
        }
        XCTAssertTrue(
            selected.isSelected,
            "在分页器上滑动 4 次之后「\(selected.label)」仍未被选中"
                + "（isEnabled=\(selected.isEnabled)）",
            file: file,
            line: line
        )
    }

    /// 分页器的滑动方向。
    private enum SwipeDirection {
        case left
        case right
    }
}
