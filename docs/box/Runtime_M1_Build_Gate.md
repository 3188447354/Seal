# Box M1 — 构建基线（未完成原生运行）

## 本轮交付

- 新增手动触发 `.github/workflows/box-runtime-baseline.yml`，不改 Seal 的既有发布工作流。
- 真实执行 Xcode 构建的 `Tools/BoxRuntimeLab/ci_build.py`，独立检查上游 Runtime、隔离 Probe 和自有 Guest 测试 IPA。逐阶段保存日志和报告，非零退出或缺失产物均不能判定为通过。
- 修复 `Tools/BoxGuestFixtures/build.sh` 对 macOS Bash 3.2 空数组展开的兼容问题。
- 四个构建证据判定单元测试。它们不是 iOS 功能测试。

## 如何推进

把本补丁按路径覆盖到此前的完整累计源码 `Seal_Box_Current_Source_Not_Complete.zip` 解压后的 Seal 根目录。提交到自己的仓库。在 GitHub Actions 中选择 **Box Runtime Baseline (unsigned, development only)**，手动运行。默认设置沿用 Seal CI 的 macos-15 / Xcode 26.5；若该 runner 未安装指定版本，工作流明确失败，不自动降级。上游指定 Xcode 27.2；若需要该版本，必须使用实际安装它的可用 macOS runner（`xcode-27` 不是保证存在的 GitHub 托管 runner）。

先用 `archive` 模式验证用户提供的源码；该模式的子模块 gitlink 仍未验证。`checkout` 模式要求网络可达并获取精确上游 commit 与递归子模块。工作流生成的测试产品均为未签名实验产物，不是可发布 Seal IPA。

下载 `box-runtime-baseline-logs`，其中包含 `report.json` 和各阶段日志。若环境选择或依赖安装提前失败，直接提供 Actions 失败日志。构建成功后仍需真机签名运行隔离 Probe；只用合成凭据，不使用 Seal 账号或私钥。

Mac 本地亦可执行（先安装 XcodeGen 2.45.4，并选择适当 Xcode）：

```sh
python3 Tools/BoxRuntimeLab/ci_build.py --source-mode archive --output build/box-ci-local
```

每轮必须指定新的输出目录，避免旧产物使验收误通过。

## 验收状态与下一步

1. M1a 上游 Runtime、独立 Probe、自有 Guest IPA 均真实通过 Xcode 构建：待 macOS 执行。
2. M1b 真机独立进程和合成凭据隔离检查：待真机，不能以 PID 不同代替隔离证据。
3. M2 设计并集成经过验证的 Guest 运行边界、JIT-Less 签名/加载；保持 Seal 生产敏感数据不向 Guest 开放。
4. M3 复用 Seal JIT 服务验证目标进程真实执行动态代码。
5. M4 实际运行时插件加载、停用复测、多容器及崩溃恢复。

所有生产运行功能仍未完成。此轮没有更改生产启动入口，Linux 构建报告不证明任何 iOS 运行能力。
