import Darwin
import UIKit

@main
final class FixtureDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        let message = UILabel()
        message.text = "Box UIKit fixture"
        let button = UIButton(type: .system)
        button.setTitle("读写测试文件", for: .normal)
        button.addAction(UIAction { _ in
            message.text = Self.runProbe()
        }, for: .touchUpInside)
        let pluginButton = UIButton(type: .system)
        pluginButton.setTitle("测试内置原生插件", for: .normal)
        pluginButton.addAction(UIAction { _ in
            message.text = Self.runPluginProbe()
        }, for: .touchUpInside)
        let externalPluginButton = UIButton(type: .system)
        externalPluginButton.setTitle("检测外部插件", for: .normal)
        externalPluginButton.addAction(UIAction { _ in
            message.text = seal_box_test_external_plugin() == 1
                ? "外部测试插件已在当前进程执行" : "未检测到外部测试插件"
        }, for: .touchUpInside)
        let jitButton = UIButton(type: .system)
        jitButton.setTitle("测试动态代码执行", for: .normal)
        jitButton.addAction(UIAction { _ in
            var systemError: Int32 = 0
            let result = seal_box_test_jit(&systemError)
            message.text = result == 0 ? "动态代码返回 42" : "动态代码测试失败：\(result) / errno \(systemError)"
        }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [message, button, pluginButton, externalPluginButton, jitButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor)
        ])
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    private static func runPluginProbe() -> String {
        guard let framework = Bundle.main.privateFrameworksURL?.appending(
            path: "BoxFixturePlugin.framework/BoxFixturePlugin", directoryHint: .notDirectory
        ), let handle = dlopen(framework.path, RTLD_NOW | RTLD_LOCAL) else {
            return "系统未加载测试插件"
        }
        defer { dlclose(handle) }
        guard let address = dlsym(handle, "seal_box_fixture_value") else { return "测试插件缺少入口" }
        let probe = unsafeBitCast(address, to: (@convention(c) () -> UInt32).self)
        return probe() == 0x5345414c ? "原生插件执行通过" : "测试插件结果不符"
    }

    private static func runProbe() -> String {
        do {
            guard let resource = Bundle.main.url(forResource: "Fixture", withExtension: "txt") else {
                return "找不到 Guest 资源"
            }
            let text = try String(contentsOf: resource, encoding: .utf8)
            let file = URL.documentsDirectory.appending(path: "BoxFixture.txt")
            let prior = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            let next = prior + text
            try next.write(to: file, atomically: true, encoding: .utf8)
            return "已写入 \(next.utf8.count) 字节"
        } catch {
            return "读写失败"
        }
    }
}
