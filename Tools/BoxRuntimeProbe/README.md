# Box M1 独立进程验证

此工程用于验证文档 M1 中的一个前置条件：iOS 能启动随宿主编译的独立原生扩展进程，并由宿主呈现其原生界面。工程独立于 Seal，不要求访问 Seal 账户、配对文件、App Groups 或钥匙串访问组。它没有导入或执行外部 IPA 的入口。

在仓库根目录生成和编译：

```sh
mkdir -p build/BoxRuntimeProbe
xcodegen generate --spec Tools/BoxRuntimeProbe/project.yml --project build/BoxRuntimeProbe
xcodebuild -project build/BoxRuntimeProbe/BoxRuntimeProbe.xcodeproj \
  -target BoxRuntimeProbe -configuration Debug -sdk iphoneos \
  "SYMROOT=$PWD/build/BoxRuntimeProbe/Products" \
  "OBJROOT=$PWD/build/BoxRuntimeProbe/Objects" CODE_SIGNING_ALLOWED=NO build
```

真机验证使用 iOS 26.2 或以上。在 Xcode 给宿主和扩展选同一个开发团队，然后运行宿主。若需要替换标识，保持宿主、扩展以及 `ProbeScene.swift` 的 `Identifier(host:name:)` 对应。点「打开测试界面」，检查两个 PID 不同。填入一段测试文字，点「写入文件」，确认写入并读回成功。返回宿主，再打开扩展检查原数据可读。记录系统、设备和连续三轮结果。

本工程依赖 iOS 26.2 SDK 的编译期扩展绑定，不能推断 iOS 17.4–26.1 的表现。即使这个验证通过，也还需在真机验证 IPA Guest 自己的 UI、容器数据路径、退出和恢复，才达到文档 M1。扩展进程 PID 不同只证明进程独立，凭据隔离另行验收。

## 合成凭据隔离验证（本轮新增）

在独立测试宿主创建合成测试凭据。宿主先验证自身 Documents 文件及默认访问组中的钥匙串测试项都能读回，然后显示测试 UUID 与文件路径（不显示秘密值）。复制这两项，在扩展中输入，点击「验证读取限制」。扩展先验证自身钥匙串正向对照，失败则不能判定隔离。若能读取宿主文件或钥匙串，记录失败；若未读取到，确认输入和宿主凭据仍有效后重复三轮，记录具体 OSStatus。关闭扩展后使用宿主的清除按钮清理合成测试项。测试过程中不使用 Seal 真实账户、证书或配对数据。

此轮仅在 Linux 上完成两个 Swift 文件语法解析；未用 iOS SDK 类型检查、签名、安装或执行。即使合成测试通过，也不能证明实际 Seal/Guest 的访问权限与此独立测试工程完全一致，更不证明外部 IPA 能运行。
