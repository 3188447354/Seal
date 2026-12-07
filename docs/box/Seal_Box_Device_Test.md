# Seal Box device test — not general IPA runtime

This explicitly separate test project embeds the existing independently compiled
native Guest and plugin fixtures inside Seal via ExtensionKit, exposes the Box
tab and routes a user-confirmed request for the exact running test extension PID
through the existing Seal JIT service. The service fails closed if device
ProcessControl does not report the same PID for that extension bundle identity.
No extra app group, keychain access, imported executable, or signing bypass is
introduced. The test extension may fail to register after a third-party signer
rewrites app identifiers: test on iOS 26.2+ using consistent authorized signing
identities and inspect ExtensionKit registration. Do not test against real
credentials; use a blank test environment and synthetic sentinel data.
The build deliberately has no public update manifest or Release publication.

Test the native module without JIT, plugin enabled/disabled on fresh process,
container A/B data, then request verified JIT through Seal and execute the return
value test in the same process. Distinguish debugger service success from actual
execution. The full arbitrary compatible IPA Guest Loader, runtime signing of
downloaded binaries and independent protection of long-lived Seal credentials
are still not established; the ordinary IPA launch action remains unavailable.

## Imported modular IPA (test only)

The extension can import a developer-owned IPA with an independently built
signed framework. Its Info.plist must contain integer SealBoxNativeGuestABI=1,
SealBoxNativeGuestModule (relative executable path inside Frameworks/) and,
optionally, SealBoxNativeGuestPlugin (a different embedded dynamic library).
The fixed C ABI is the existing fixture entry BoxProbeCreateGuest(const char *,
int32_t) returning a retained UIViewController pointer; the optional plugin
exports BoxProbePluginRun(void) returning int32_t. Sign all executable code
using authorized signing identities before import. The runtime makes a bounded
copy, runs the existing archive and Mach-O validators, and attempts ordinary
dlopen/dlsym in the test extension; it never disables signature checks. A
signature command is not proof of valid signing. Test A/B Documents directories
are keyed by the IPA SHA-256. No host credentials or host data directories are
passed to the extension. One loaded package and plugin choice per process;
loaded frameworks are never unloaded.

This path does not run the ordinary MH_EXECUTE entry, does not implement
runtime signing, and may be refused by iOS. It is NOT a general-purpose
Guest Loader or general JIT-Less implementation. Only test own source and
empty test data. Device execution and isolation still need validation.

## Box 列表到独立运行扩展（实验接入）

长按 Box 内已导入应用，选择「运行自有模块（不请求 JIT）」。运行页显示所选包 SHA-256，导出经原包核验的副本，使用系统文件选择器在独立扩展内导入同一文件，粘贴预期 SHA-256 后才能执行 ABI 1 原生入口。所选版本发生变化时拒绝导出。该入口不提供 JIT 请求按钮，不自动授予宿主目录访问权；扩展进程是否曾被外部调试器启用 JIT 仍须真机确认。A/B 数据是扩展测试容器，不是 Box 生产容器。

Tools/BoxGuestFixtures/build.sh 额外构建 BoxGuestModular-unsigned.ipa，包含实际 ABI 1 动态库和可选插件。开发者须正常签名，再以签名后的 IPA 哈希导入。不要将未签名测试包当作可以运行的产品。普通 MH_EXECUTE Guest Loader 和通用 JIT-Less 尚未接入；本次只接通签名模块实验运行路径。
