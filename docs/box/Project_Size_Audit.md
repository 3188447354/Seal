# Seal 项目体积审计（2026-12-07）

## 基线
原始源码 ZIP 约 166 MiB；展开的工程占用约 397 MiB（du，含文件系统分配开销）。upstream 约 195 MiB，Vendor 约 178 MiB，Seal 约 14 MiB。原始 Seal 1.1.1.9 IPA 约 27 MiB；不代表当前修改版构建体积。

## 已实施的低风险优化
- 16 个经静态引用检查的私有无用符号，11 个文件，共 191 行（含注释/空行）。保留预览、回退逻辑和公开接口。需 Xcode 回归确认。
- 四个 PNG 仅重压缩 IDAT，逐像素比对及其他 chunk 字节比对通过。总共减少 408346 字节（约 399 KiB），没有缩小分辨率或改变图像视觉。原图标 977833 → 918540 bytes；三份品牌图标各 678463 → 562112 bytes。

## 进一步优化候选（未执行）
- RustBridge.xcframework 两份静态库：真机 45570416 bytes，模拟器 90846360 bytes。独立的模拟器库不应随 iOS 真机 IPA 发布；不可直接删除构建依赖。可考虑可复现的按需获取机制，但需 Mac/CI 验证。
- upstream/AltStore/Pods 约 89 MiB；Vendor/ZIPFoundation/Tests 约 28 MiB。原项目明确要求保留上游比对源码，且 upstream/AltSign 实际参与构建。保留全部上游、测试、许可证和编译依赖。若另做轻量分发包，应标明仅供特定场景、保留恢复路径并验证 CI，不应删除完整仓库中的参考源。
- Live Activity 图标备用 PNG 在旧 IPA 压缩后 625147 bytes，同时还存在资源目录中的品牌图标。源码有运行时回退链路，暂保留。移除需要实测 Widget 和配对码界面。
- 旧 IPA 压缩体积分项：Seal 主二进制 13.77 MiB，Assets.car 3.94 MiB，Live Activity 2.66 MiB，OpenSSL 1.95 MiB，StikJIT 1.64 MiB，Anisette 两库合计 2.49 MiB。优先用 Xcode linker map 排查主程序的大型符号和依赖贡献。Release 已启用 -O、wholemodule、dead stripping、符号剥离；可对比 -Osize 的体积/性能，但不能未经测试改默认配置。
- 不移除 JIT、签名、设备连接、配对、Live Activity、诊断、测试及许可证以追求数字。
- Box 存储将来应审计旧版本快照、重复 IPA 和临时解包产物的占用；采用可验证的保留策略，不能破坏回滚和用户数据。

## 验证边界
本轮只测得源码 PNG 文件节省和私有代码清理数量。没有 macOS/Xcode/iPhone 环境，不声称新版 IPA 已瘦身或真机功能已验收。完整工程仍含原依赖、上游和测试。Box 的真实 Guest 运行尚未完成。
