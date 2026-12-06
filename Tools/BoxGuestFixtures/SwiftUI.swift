import SwiftUI

@main
struct FixtureApp: App {
    @State private var input = ""
    @State private var result = ""

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Box SwiftUI fixture")
                TextField("输入容器测试值", text: $input)
                    .textFieldStyle(.roundedBorder)
                Button("写入并读回") {
                    do {
                        let path = URL.documentsDirectory.appending(path: "BoxFixture.txt")
                        try input.write(to: path, atomically: true, encoding: .utf8)
                        UserDefaults.standard.set(input, forKey: "FixtureValue")
                        result = try String(contentsOf: path, encoding: .utf8)
                    } catch {
                        result = "读写失败"
                    }
                }
                Button("读取已有数据") {
                    let path = URL.documentsDirectory.appending(path: "BoxFixture.txt")
                    let document = (try? String(contentsOf: path, encoding: .utf8)) ?? "无文件"
                    let preference = UserDefaults.standard.string(forKey: "FixtureValue") ?? "无偏好"
                    result = "文件 \(document) · 偏好 \(preference)"
                }
                Text(result)
            }
            .padding(24)
        }
    }
}
