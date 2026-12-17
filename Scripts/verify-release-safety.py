#!/usr/bin/env python3
"""Small source-regression guard. This is NOT compilation or a runtime test."""
from pathlib import Path
import os
import re
import sys
import runpy

HANDOFF_GUARD = runpy.run_path(str(Path(__file__).with_name("verify-certificate-handoff.py")))

ROOT = Path(__file__).resolve().parents[1]

def read(path):
    return (ROOT / path).read_text(encoding="utf-8-sig")

def section(text, start, end):
    # 标记找不到时必须报错，不能静默退化成「返回整段」—— 那会让守卫悄悄失去约束力，
    # 而且表现是「检查全绿」，比直接失败危险得多（2026-09-14 真实踩到一次）。
    if start not in text:
        raise AssertionError("section start marker not found: " + start)
    tail = text.split(start, 1)[1]
    if end not in tail:
        raise AssertionError("section end marker not found after " + start + ": " + end)
    return tail.split(end, 1)[0]

def section_or_empty(text, start, end):
    """`section()` 的**断言专用**变体：标记找不到时返回空串。

    为什么需要它（2026-09-17 实际踩到）：变异检查会对**每一个**变异重跑
    `violations()`。如果某个变异恰好删掉了某条 `section()` 的标记，`section()`
    就会 `raise` ⇒ **整轮守卫崩掉**，一条失败都报不出来，而真实原因是
    「那个变异确实破坏了被断言的结构」。

    返回**空串**（而不是整段）是关键：调用处一律写成 `"片段" in body` 的形式，
    空串会让断言**失败**。所以它既不会静默通过、也不会把整轮守卫带崩。

    ⚠️ 不要用它替换 `section()` 本身：`section()` 在「读源码做判断」的场合
    必须响亮失败，静默返回整段会让断言假通过。
    """
    try:
        return section(text, start, end)
    except AssertionError:
        return ""

def squash(text):
    """把连续空白（含换行与缩进）压成单个空格。

    多行代码的断言写成 `"case .inactive: return .waitForForeground"` 这种一行式，
    比在守卫里拼换行符 + 数缩进空格可靠得多 —— 缩进一改守卫就会莫名其妙地红。
    """
    return " ".join(text.split())

def strip_comments(text):
    """去掉 // 与 /* */ 注释，保留字符串字面量原样（字符串里的 // 不是注释）。"""
    out = []
    i = 0
    in_string = False
    while i < len(text):
        ch = text[i]
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < len(text):
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "/":
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "*":
            i += 2
            while i + 1 < len(text) and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)

def strip_yaml_comments(text):
    """去掉 YAML 的 `#` 注释（引号内的 `#` 不是注释，例如 URL 片段 `#changelog`）。

    为什么不能复用 `strip_comments()`：那个只认 `//` 与 `/* */`（Swift / Rust 用），
    对 YAML **完全无效** —— 而 workflow 正是 YAML。

    为什么非要去注释：直接对整份 YAML 做 `in` 断言时，**一句注释就能满足它** ✗
    （R85⑦ / R89⑤ 都实测踩过：把代码注释掉、断言照样全绿，变异因此失去判别力）。
    """
    lines = []
    for line in text.splitlines():
        quote = None
        for index, ch in enumerate(line):
            if quote is not None:
                if ch == quote:
                    quote = None
                continue
            if ch in "\"'":
                quote = ch
                continue
            if ch == "#":
                line = line[:index]
                break
        lines.append(line)
    return "\n".join(lines)

_SIMULATOR_POSITIVE = re.compile(r"^targetEnvironment\s*\(\s*simulator\s*\)$")
_SIMULATOR_NEGATIVE = re.compile(r"^!\s*targetEnvironment\s*\(\s*simulator\s*\)$")

def simulator_activity(condition):
    """该条件在**模拟器切片**下的真假；不认识的写法返回 None（= 两片都算编译）。

    只认识 `targetEnvironment(simulator)` 这一种条件，是刻意的：`#if DEBUG`、
    `#if os(iOS)` 之类的取值不取决于目标平台，把它们当成「两片都编译」既不会漏掉
    真正的问题，也不会制造误报。
    """
    condition = condition.strip()
    if _SIMULATOR_POSITIVE.match(condition):
        return True
    if _SIMULATOR_NEGATIVE.match(condition):
        return False
    return None

def mask_inactive_on_simulator(text):
    """把「模拟器切片不编译」的行抹成等长空白，返回 (抹后文本, 被抹掉的行号集合)。

    为什么要连 `#if targetEnvironment(simulator)` 的 `#else` 分支一起抹掉：那段同样
    不在模拟器上编译。第一版只认 `!targetEnvironment(simulator)`，于是
    `bindTunnelConfiguration()`（定义在 `#if !simulator` 里、调用点却在
    `#if simulator` 的 `#else` 里）被误报成「模拟器缺符号」—— 两处都是设备专属，
    根本没有问题。误报比漏报更坏：它会逼着后来的人把守卫删掉。
    """
    out = list(text)
    frames = []
    blanked = set()
    offset = 0
    for index, line in enumerate(text.splitlines(keepends=True), start=1):
        stripped = line.strip()
        if stripped.startswith("#"):
            head = stripped.split(None, 1)[0]
            if head == "#if":
                frames.append(simulator_activity(stripped[3:]))
            elif head == "#elseif" and frames:
                frames[-1] = simulator_activity(stripped[len("#elseif"):])
            elif head == "#else" and frames:
                frames[-1] = None if frames[-1] is None else (not frames[-1])
            elif head == "#endif" and frames:
                frames.pop()
        if any(frame is False for frame in frames):
            blanked.add(index)
            for k in range(offset, offset + len(line)):
                if out[k] != "\n":
                    out[k] = " "
        offset += len(line)
    return "".join(out), blanked

# 只匹配**缩进恰好 4 空格**的声明，即顶层类型的成员。函数体内的局部变量缩进更深，
# 必须排除：`let ipaMB` / `let detail` 这类名字在设备专属分支与模拟器分支里各有一份，
# 按「名字出现在抹后文本里」判定会把它们全部误报成缺符号。
_SIMULATOR_MEMBER = re.compile(
    r"^    (?:@\w+[^\n]*\n    )*"
    r"(?:private\s+|fileprivate\s+|internal\s+|public\s+|open\s+)?"
    r"(?:static\s+)?(?:func|let|var)\s+([A-Za-z_][A-Za-z0-9_]*)",
    re.M,
)

def match_paren(text, open_index):
    """返回与 text[open_index] == '(' 配对的 ')' 下标；找不到返回 -1。"""
    depth = 0
    i = open_index
    in_string = False
    while i < len(text):
        ch = text[i]
        if in_string:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1

def split_top_level(text):
    """按深度 0 的逗号切分（括号 / 方括号 / 花括号都算深度）。"""
    parts = []
    depth = 0
    in_string = False
    start = 0
    i = 0
    while i < len(text):
        ch = text[i]
        if in_string:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
        elif ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append(text[start:i])
            start = i + 1
        i += 1
    parts.append(text[start:])
    return parts

def argument_labels(inner):
    """从参数列表文本里取出标签序列（`label: value` 形式）。"""
    labels = []
    for part in split_top_level(inner):
        matched = re.match(r"([A-Za-z_][A-Za-z0-9_]*)\s*:", part.strip())
        if matched:
            labels.append(matched.group(1))
    return labels

_SWIFT_SOURCES = None

def swift_sources():
    """Seal/ 与 SealTests/ 下的全部 Swift 文件（进程内只枚举一次）。

    变异检查会把 `violations()` 跑 70+ 遍，每遍都 rglob 一次目录纯属浪费；
    实测这一步和下面的 strip_comments 缓存一起把守卫从近 3 分钟压回 40 秒内。
    """
    global _SWIFT_SOURCES
    if _SWIFT_SOURCES is None:
        _SWIFT_SOURCES = sorted(
            list((ROOT / "Seal").rglob("*.swift"))
            + list((ROOT / "SealTests").rglob("*.swift"))
        )
    return _SWIFT_SOURCES

_LOG_CODES = None

def all_log_codes():
    """源码里出现过的全部 `SEAL-XXX-NNN` 码（进程内只算一次）。

    只服务「日志码索引与源码一致」这一条断言 —— 它守的是**文档漂移**，不是运行时行为，
    所以刻意**不**走每遍的 `load`（否则每遍要读 165 个文件，变异检查会慢一个量级）。
    """
    global _LOG_CODES
    if _LOG_CODES is None:
        codes = set()
        for path in swift_sources():
            try:
                text = read(path)
            except OSError:
                continue
            codes.update(re.findall(r'"(SEAL-[A-Z]+-[0-9]+[a-z]?)"', text))
        _LOG_CODES = codes
    return _LOG_CODES


def violations(load=read):
    failures = []
    checks = 0
    def check(ok, message):
        nonlocal checks
        checks += 1
        if not ok:
            failures.append(message)

    # 每遍（= 每个变异）内的读取与去注释结果都只算一次。
    # 注意缓存必须在**单遍**作用域内：变异检查每遍喂进来的 load 都指向被改写过的内容，
    # 跨遍缓存会读到陈旧文本，让变异检查静默失效。
    _raw_cache = {}
    _stripped_cache = {}
    # 必须先把原始 loader 绑到另一个名字再重绑 `load`：闭包里引用 `load` 会指向
    # 重绑后的自己，直接 RecursionError（实测踩到）。
    original_load = load

    def load_cached(path):
        if path not in _raw_cache:
            _raw_cache[path] = original_load(path)
        return _raw_cache[path]

    def strip_cached(path):
        if path not in _stripped_cache:
            _stripped_cache[path] = strip_comments(load_cached(path))
        return _stripped_cache[path]

    load = load_cached

    rust = load("Vendor/Minimuxer/RustBridge/src/idevice_support/install.rs")
    install = section(rust, "pub(crate) async fn run_install_chain", "fn is_missing_package_path")
    check(".uninstall(" not in install, "R01: installation recovery must not uninstall")
    swift = load("Vendor/Minimuxer/Sources/Install.swift")
    legacy = section(swift, "public class LockDownInstall", "public class RPInstall")
    legacy = section(legacy, "public func installIpa", "public func removeApp")
    check(".uninstall(" not in legacy, "R01: legacy installation must not uninstall")

    signing = load("Seal/Core/Signing/SigningCoordinator.swift")
    install = section(signing, "private func installSignedIPA(", "private func settleLateInstall(")
    check("InstalledAppDeviceVerifier.isInstalled" not in install,
          "R02: lookup cannot turn failed replacement into success")
    portal = load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    rotation = section(portal, "private func rotateCertificatesAndCreateIdentity(", "static func externalSealIdentityFailure(")
    check("revokeCertificate(" in rotation
          and "persistRevokedSigningMaterial(updatedSecret, [candidate.serialNumber])" in rotation
          and "createSigningIdentity(" in rotation,
          "R03: capacity recovery must revoke, persist, then create in one portal transaction")
    create = section(portal, "private func createSigningIdentity(", "private func waitForCreatedCertificate(")
    check("revokeCertificate(" not in create and "cleanUpNewCertificate(" in create,
          "R03: only cleanup of this operation's new certificate is allowed")

    # R04: Apple Portal 的超时必须走 HardTimeout（非结构化任务竞速）。用 withThrowingTaskGroup 时，
    # 任务组退出前必须等所有子任务结束，ALTAppleAPI 回调不返回会让超时错误被无限期拖住
    # —— 等于没有超时，UI 无限等待。此处 2026-09-14 修正过，别再退回去。
    timeout_fn = section(portal, "func withAppleTimeout", "\n}")
    check("HardTimeout.run" in timeout_fn and "withThrowingTaskGroup" not in timeout_fn,
          "R04: withAppleTimeout must use HardTimeout, not withThrowingTaskGroup")

    # R05: Apple 免费账号的请求节流 + 1100 退避重试（2026-09-16）。
    # 抖音这类「主 App + 8 个扩展」的 IPA 需要在 App ID 阶段连续注册 9 个号
    #（每个还要 updateFeatures），再连续申请 9 个描述文件 —— 短时间二十余次连发请求
    # 会触发 Apple 侧掐断会话，返回 1100 "Your session has expired. Please log in."。
    #
    # 判定它是限流而非真过期的依据：用户日志里每一次 AUTH-107 报错前 1–3 秒都有一条
    # 「证书决策」成功。证书申请能成功说明 session 在 Apple 服务端仍然有效，
    # 所以让用户「去重新验证 Apple ID」是死循环（重新登录后密集请求再次触发限流）——
    # 这正是用户反馈的「无论怎样在验证 Apple ID 就报错失效」。
    check("actor AppleRequestThrottle" in portal and "minimumInterval" in portal,
          "R05: Apple requests must be throttled to avoid rate-limit session drops")
    check("await AppleRequestThrottle.shared.wait()" in timeout_fn,
          "R05: every Apple request must pass through the throttle (single entry point)")
    recovery_fn = section(portal, "private func withSessionRecovery", "func sign(")
    check("sessionRecoveryBackoffNanoseconds" in recovery_fn
          and "Self.isSessionExpiredError(error)" in recovery_fn
          # 判据必须**真的在把守抛出**，而不是只出现在函数体里（2026-09-18 加固：
          # 判据被挪进 `let retryable = …` 之后，只查「有没有出现过」会失去约束力）。
          and "guard retryable else { throw error }" in recovery_fn,
          "R05: 1100 must back off and retry instead of failing immediately")
    check("static func isSessionExpiredError" in portal,
          "R05: session expiry classification must stay testable")
    # 逐行检查并跳过注释：文件里刻意留了「为什么不用 contains("1100")」的说明注释，
    # 直接对整段文本做 `not in` 会被自己的注释触发（2026-09-16 实际踩到）。
    substring_matches = [
        line for line in portal.splitlines()
        if 'contains("1100")' in line and not line.strip().startswith("//")
    ]
    check(not substring_matches,
          "R05: 1100 must be matched by error code/message, never by substring")

    # R06: 安装通道的失败熔断 + 批量续签不再前置阻塞（2026-09-16）。
    # 批量续签原先在进入循环前 `await refreshSigningChannel()`，把整段隧道诊断
    #（reset + 18s RSD 握手 + 36×500ms 轮询，硬超时 75s）压在「正在连接设备」上，
    # 这是「点续签后卡很久」的第二个入口。去掉前置等待的前提是通道层有熔断，
    # 否则通道不可用时 N 个 App 会各自重跑一遍 75s 诊断（N×75s）。
    renewal_view_model = load("Seal/Features/Apps/AppsViewModel.swift")
    batch_start = section(renewal_view_model, "private func startBatchRefresh(", "private func runBatchRefresh(")
    check("beginSigningChannel()" not in batch_start
          and "await installChannel.verifiedDeviceIdentifier()" in load("Seal/Core/Signing/SigningCoordinator.swift"),
          "R06: batch renewal must reuse verified pairing before starting a device connection")
    check("await self.refreshSigningChannel()" not in batch_start,
          "R06: batch renewal must not block on the tunnel diagnosis up front")
    install_channel_source = load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    check("failureCooldownSeconds" in install_channel_source
          and "lastFailureAt" in install_channel_source,
          "R06: install channel must fuse repeated tunnel diagnosis failures")
    check("clearFailureCooldown()" in renewal_view_model,
          "R06: user-initiated sessions must clear the fuse")
    # 熔断方法必须留在 protocol 主体里：只写在 extension 的话，`any InstallChannel`
    # 会静态派发到默认空实现，MinimuxerInstallChannel 的覆写永远不会被调用 ——
    # 表现是「用户手动重试也一直被拒」，且守卫全绿（同类坑见 install(onProgress:)）。
    protocol_source = load("Seal/Core/Installation/InstallChannel.swift")
    protocol_body = section(protocol_source, "protocol InstallChannel: Actor {", "\n}")
    check("func clearFailureCooldown() async" in protocol_body,
          "R06: clearFailureCooldown must be a protocol requirement (dynamic dispatch)")

    # R07: `UIControl.sendAction(_:to:for:)` 的返回类型是 Void，不是 Bool。
    # 2026-09-16 CI 因 `return UIControl().sendAction(...)` 编译失败（exit 65）：
    #   SigningProgressView.swift:645:28: error: cannot convert return expression of
    #   type 'Void' to return type 'Bool'
    # 「借 UIControl 发消息」是触发私有 selector 的经典写法，很容易顺手当成返回 Bool 用。
    # 需要判断「转场是否生效」时必须换判据（本项目改成「给足时间后进程是否仍存活」）。
    signing_progress_view = load("Seal/Features/Apps/SigningProgressView.swift")
    check("return UIControl().sendAction" not in signing_progress_view,
          "R07: UIControl.sendAction returns Void, not Bool — cannot be returned")

    # R08: 设备端旧描述文件清理必须覆盖扩展，且必须「有明确记录才删」（2026-09-16）。
    # 真机现象（StikDebug 的 App Expiry 页）：Seal 自己累积 17 份 profile，
    # LiveContainer 的 ShareExtension 一天内累积 6 份。两个原因：
    #   1. 安装后的清理只按**主** Bundle ID 匹配，扩展的 profile 从头到尾没人管；
    #   2. 清理只在安装成功那一刻触发，维护作业里根本没有这一步，所以历史堆积清不掉。
    # 反面约束同样重要：删错 profile 会让已安装的 App 立刻无法启动（iOS 启动时校验
    # profile 是否还在设备上），所以「拿不到可信的保留 UUID」时必须整条跳过，
    # 绝不能猜「保留最新那份」。
    profile_reader = load("Seal/Infrastructure/Installation/SignedArtifactProfileReader.swift")
    check("static func embeddedProfiles" in profile_reader
          and "isInstalledAppProvision(entry.path)" in profile_reader,
          "R08: cleanup must know every installed profile, including extensions")
    # 扩展包后缀是 .appex（本仓 SigningWorkspace / AppBundleSigningIdentityReader /
    # ApplePortalSigningService 都用 pathExtension == "appex"）。只认 .app 会静默漏掉
    # 全部扩展 —— 守卫全绿但扩展清理根本没生效，是「绿着坏掉」的典型。
    check('container.hasSuffix(".app") || container.hasSuffix(".appex")' in profile_reader,
          "R08: extensions are .appex — matching only .app silently disables extension cleanup")
    cleaner_source = load("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift")
    check("skipped-no-managed-bundle-ids" in cleaner_source,
          "R08: an empty keep-map must delete nothing")
    sweep_body = section(
        cleaner_source,
        "private static func removeProfiles(",
        "extension DeviceProfileCleaner: StaleProfileSweeping"
    )
    sweep_clean = squash(strip_comments(sweep_body))
    # 删除的**唯一**入口是局部函数 `removeProfile`（避免两条路径各写一遍 do/catch ——
    # 那种重复迟早漂移成「修了一条、漏了另一条」）。两条路径都必须先取得「凭什么可以删」：
    #   路径 1：keep-map 命中 ⇒ 知道该留哪一份；
    #   路径 2：设备端核验通过 ⇒ 见 R11。
    # 2026-09-17 重构成「先本地筛候选、再统一核验」之后，原「lookup 必须在 remove 之前」的
    # **行序**断言不再成立（`removeProfile` 被抽成局部函数、定义在循环之前），改成守这个形状。
    check("if let keepingUUID = keepingByBundleID[loweredBundleID]" in sweep_clean,
          "R08: a profile may only be deleted after its managed bundle-id lookup succeeded")
    coordinator_source = load("Seal/Core/Signing/SigningCoordinator.swift")
    check("SignedArtifactProfileReader.embeddedProfiles(in: signedData)" in coordinator_source,
          "R08: post-install cleanup must use the whole embedded profile set")
    maintenance_source = load("Seal/Core/Maintenance/AppMaintenanceJob.swift")
    check("profileSweeper" in maintenance_source and "profileKeepMap" in maintenance_source,
          "R08: idle maintenance must sweep stale device profiles")
    check("guard let uuid = record.provisioningProfileUUID" in maintenance_source,
          "R08: records without a profile UUID must be skipped, never guessed")
    # 自替换结算清理（R11 里要用）：它是**唯一**能回收 Seal 自己那批 Team 变体的路径，
    # 而它的保留集合只有 Seal 一个条目 ⇒ 其它 App 全靠宽松受保护集合兜住。
    registrar_source = load("Seal/Core/Renewal/SelfAppRegistrar.swift")
    # 扩展记录是「乐观值」：applySigningResult 在签名阶段就写它，不等安装校验。
    # 签名成功但安装失败时，扩展记录指向一份设备上不存在的 profile ——
    # 拿它当保留集合会删掉真正在用的那一份，扩展当场失效。
    check("guard record.signedArtifactStatus == .installed else { continue }" in maintenance_source,
          "R08: extension profile ids are optimistic — only trust them after a verified install")
    # R08: 清理链路的两个「静默失效」入口（2026-09-17 真机取证）。
    #
    # 真机日志：`描述文件清理：扫描 0，匹配 0，删除 0，中断于 dump，首个错误：NoDevice`。
    # 15 秒正好是 `MuxerConstants.deviceFetchTimeoutMs`，说明 `Provision.dumpProfiles`
    # 内部轮询超时后**一次都没重试**就整轮放弃。而两个触发点的时机都**不保证设备已连上**：
    # 安装后清理紧随安装（RSD 连接可能正在重建），维护期清理在 App 启动时
    #（LocalDevVPN 隧道可能还没起来）。同一账号的历史日志里清理是有成功记录的
    #（`删除 1` / `删除 3`）—— 所以问题不是「清理不可用」，而是「撞上瞬时不可达就白丢一次
    # 机会」，而下一次机会要等到下次安装或下次启动，profile 在此期间继续累积。
    check("private static let dumpAttemptLimit = 3" in cleaner_source,
          "R08: a transient NoDevice must not throw away the whole cleanup round")
    # 重试必须真的「先重置 provider 再等一等」：provider 可能缓存着一条已经断开的 RSD 连接，
    # 不重置的话三次重试全走同一条死路，等于没重试（函数还在、循环还在，约束已经失效）。
    dump_body = squash(strip_comments(section(
        cleaner_source,
        "private static func dumpProfiles(",
        "private static func removeProfiles("
    )))
    check("for attempt in 1...dumpAttemptLimit" in dump_body
          and "Minimuxer.invalidateRemotePairingConnection()" in dump_body
          and "Task.sleep(nanoseconds: dumpRetryDelayNanoseconds)" in dump_body,
          "R08: retrying the dump must invalidate the cached RSD connection before retrying")
    # 调用点必须走这个带重试的包装。直接调 `Provision.dumpProfiles` 会让重试形同虚设。
    check("dump = try await dumpProfiles(" in sweep_clean
          and "Provision.dumpProfiles" not in sweep_clean,
          "R08: the sweep must go through the retrying dump wrapper")
    # 试了几次必须进摘要 —— 否则下次真机还是「扫描 0，匹配 0，删除 0」，
    # 看不出是设备没连上还是清理逻辑本身坏了。
    check("summary.dumpAttempts = dump.attempts" in cleaner_source,
          "R08: the retry count is the only evidence that the device was unreachable")
    # 源码断言只能证明字段被赋值，证明不了它**真的出现在日志里** —— 那是单测的活。
    # 同时断言「单测文件里的关键断言确实存在」，防止测试被删空后守卫仍然全绿。
    profile_cleaner_tests = load("SealTests/Installation/DeviceProfileCleanerTests.swift")
    check("dumpAttempts: 3" in profile_cleaner_tests
          and 'contains("，dump 尝试 3 次")' in profile_cleaner_tests
          and "func retriedDumpIsReported()" in profile_cleaner_tests,
          "R08: the retry count must stay covered by a real unit test")
    # R08: 「维护为什么没跑」必须可归因（同一次真机取证）。
    #
    # `AppMaintenanceJob` 第 4 步是**唯一覆盖全部 Seal 管理 App** 的描述文件清理路径，
    # 它那条日志是无条件写的，但真机日志里一次都没出现过（而 `系统` 类别在导出里确实存在，
    # 有 9 条）⇒ 维护要么根本没被调用，要么落在 `.skipped` / `.failed` 上。
    # 而这两个分支原先一个只有 `break`、一个只弹窗，**都不写日志** ⇒ 完全无法归因，
    # profile 堆积看起来像清理逻辑坏了（实际可能只是每轮都撞上前台操作）。
    apps_clean = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))
    maintenance_body = section(apps_clean, "func runMaintenanceIfIdle()", "func fullEmail(for account:")
    for case_start, case_end, code in (
        ("case .skipped:", "case .completed(let report):", "SEAL-STORAGE-009"),
        ("case .aborted(let stage, let reason):", "case .failed(let failure):", "SEAL-STORAGE-006"),
        ("case .failed(let failure):", "return outcome", "SEAL-STORAGE-010"),
    ):
        branch = section(maintenance_body, case_start, case_end)
        check("logStore?.append(" in branch and code in branch,
              "R08: every non-.completed maintenance outcome must leave a trace — "
              "otherwise profile buildup is unattributable (" + code + ")")
    # R08: 自替换结算清理也必须落日志（同一次真机取证）。
    #
    # 这是**唯一**会回收 Seal 自己那份堆积的路径 —— Seal 的自更新不走 `installSignedIPA`，
    # 所以「安装后旧描述文件清理」那条根本轮不到它。而它原先只把摘要写进**事务审计**
    #（`finishCleanup` → `store.close(cleanupSummary:)`），事务审计只在 App 内部可读，
    # 排障时能拿到的只有日志 ⇒ 真机上 Seal 堆了 16 份旧 profile，日志里查不出任何原因。
    registrar_clean = squash(strip_comments(load("Seal/Core/Renewal/SelfAppRegistrar.swift")))
    check("try? await logStore?.append(" in registrar_clean
          and "自替换结算清理：" in registrar_clean
          and registrar_clean.index("自替换结算清理：") < registrar_clean.index("finishCleanup(cleanup)"),
          "R08: the self-replacement cleanup must log before closing the transaction — "
          "the transaction audit is not readable during triage")
    # 同上：源码断言证明不了「日志真的落下来了」（`logStore` 没注入 / 消息被脱敏吃掉都会静默失效）。
    handoff_tests = load("SealTests/Renewal/SelfAppPendingHandoffTests.swift")
    check("func confirmedReplacementLogsCleanupSummary()" in handoff_tests
          and 'hasPrefix("自替换结算清理：")' in handoff_tests,
          "R08: the self-replacement cleanup log needs a real unit test")

    # R11: 「换 Apple ID 后旧 Team 后缀」的 profile 回收（2026-09-17）。
    #
    # 起因：用户轮换多个 Apple ID 突破免费账号「3 个自签应用」上限，而 `BundleIDMapper`
    # 强制附加**当前** team 后缀 ⇒ 每换一个账号，每个 App 就多一个 Bundle ID。
    # 从 19 份真机日志量化：**19 个 base × 13 个 team = 39 个 Seal 生成过的 Bundle ID**，
    # 而 keep-map 的 key 只有当前在用的那些 ⇒ 历史后缀的 profile 永远进不了 `matched`，
    # `删除` 恒为 0（真机 `扫描 325，匹配 1，删除 0`）。
    #
    # 这是**设备端破坏性操作**：删错一份，对应 App 立刻无法启动（iOS 启动时校验 profile）。
    # 所以判据必须钉死，而且要注意「绿着坏掉」的写法 —— 形态判据、单测、日志全都还在，
    # 但安全性已经被悄悄抽掉的那种改法。
    reclaim_source = strip_comments(load("Seal/Core/Maintenance/ProfileReclaimPolicy.swift"))
    # ① 形态判据只认 `.seal.` 中缀。其它工具（AltStore / SideStore）用 `<原始>.<teamID>`，
    #    没有这个中缀 ⇒ 天然不会碰别人的 App。
    check('static let sealGeneratedMarker = ".seal."' in reclaim_source,
          "R11: the orphan marker must stay the dotted form — '.seal' would also match xseal.y")
    # ①b keep-map 的命中判断必须**大小写不敏感**。
    #    写成 `keepingByBundleID[lowered] == nil` 这种精确查表时，只要 key 的大小写
    #    与设备端不一致，就会把「正在用的那个」判成可回收 ⇒ 删掉活着的 profile。
    #    调用方目前确实会把 key 归一化成小写，但**这条判断的错法方向是删数据**，
    #    不能靠调用方约定来保证安全 —— 2026-09-17 就是被单测当场证伪的。
    check("keepingByBundleID.keys.contains(where: { normalized($0) == lowered })"
          in reclaim_source,
          "R11: the keep-map membership test must be case-insensitive — a case mismatch "
          "would classify a live profile as reclaimable")
    # ①c **两个集合必须分开**（2026-09-17 真机事故的修法）。
    #
    #    判据是「不在保留集合里 ⇒ 成为候选」，所以「保留集合漏了谁」会直接变成「删掉谁」。
    #    严格集合（`keepingByBundleID`）刻意宁缺勿滥 —— 拿不到可信 UUID 就不进集合；
    #    宽松集合（`protectedBundleIDs`）宁滥勿缺 —— 记录里出现过就进。
    #    一旦有人把后者合并进前者（或干脆删掉后者），**已装 App 的扩展 profile 会被删掉**：
    #    扩展不是独立安装的 App，`isAppInstalled` 对它恒为 `false`，
    #    设备端核验这道安全网对扩展完全是瞎的。
    #    真机日志（构建 95）：`候选 4，回收 3，已装保留 1`，示例里主 App 与它的三个扩展并列。
    check("protectedBundleIDs: Set<String>" in reclaim_source
          and "protectedBundleIDs.contains(where: { normalized($0) == lowered })"
          in reclaim_source,
          "R11: the candidate rule needs a separate protected set — without it, extension "
          "profiles of installed apps are reclaimed (device probing can't see extensions)")
    # ①d 宽松集合的构造**不得**受 `signedArtifactStatus` 门槛影响。
    #    严格 keep-map 要求 `.installed` 才收扩展（那个取舍是对的），但那个标记一旦陈旧，
    #    扩展 ID 就掉出保护范围 ⇒ 被当孤儿删掉。
    protected_parts = reclaim_source.split("static func protectedBundleIDs(records:", 1)
    protected_body = squash(protected_parts[1]) if len(protected_parts) > 1 else ""
    check(protected_body != ""
          and "signedArtifactStatus" not in protected_body
          and "record.extensions" in protected_body,
          "R11: the protected set must collect extensions unconditionally — gating it on "
          "signedArtifactStatus is exactly how live extension profiles got deleted")
    # ①e 两个集合必须真的**贯通到设备层**，不能只在判据里存在。
    #    判据再对，调用方传个空集合也等于没有保护。
    for name, source in (("idle maintenance", maintenance_source),
                         ("post-install cleanup", coordinator_source),
                         ("self-replacement settle", registrar_source)):
        check("ProfileReclaimPolicy.protectedBundleIDs(records:" in squash(strip_comments(source)),
              f"R11: {name} must pass a record-derived protected set")
    # ①f 受保护集合为空时**整轮不回收**（fail closed）。
    #    记录读不到 ⇒ 保护范围未知 ⇒ 宁可这一轮不回收，也不能按「现有信息尽量删」办。
    check("let reclaimEnabled = reclaimSealOrphans && protectedBundleIDs.isEmpty == false"
          in squash(strip_comments(cleaner_source)),
          "R11: an empty protected set must disable reclaim entirely (fail closed)")
    # ② 决策函数是**唯一**的安全边界，三个分支缺一不可。
    #    `.notInstalled` 必须**问过阳性对照**才可能返回 `.reclaim` —— 这是最容易被
    #    「简化」掉的一句：直接 `return .reclaim` 之后，形态判据与单测全都还在，
    #    功能看起来完全正常，但「隧道抖动 ⇒ 全部答成未安装 ⇒ 全删」的路径就敞开了。
    decision_parts = reclaim_source.split("static func decision(", 1)
    decision_body = squash(decision_parts[1]) if len(decision_parts) > 1 else ""
    check("case .unavailable: return .abortPass" in decision_body,
          "R11: a failed probe must abort the pass — it must never be read as 'not installed'")
    check("case .installed: return .keepInstalled" in decision_body,
          "R11: an installed app's profile must always be kept")
    check("return positiveControlPassed ? .reclaim : .abortPass" in decision_body,
          "R11: .reclaim must require a passed positive control")
    # ③ 设备层必须用会**抛错**的 `isAppInstalled`，而不是 `lookupApp`：
    #    `Minimuxer.lookupApp` 返回 `String?`，把「没装」与「查询失败」**折叠成同一个 nil**
    #    （`Minimuxer.swift:254` 里 `try?` 吞掉错误、`Device.getFirstDevice()` 失败也返回 nil）。
    #    拿它当判据 ⇒ 隧道一抖动，所有候选都被读成「没装」⇒ 删掉正在用的 profile。
    reclaim_body = squash(strip_comments(section(
        cleaner_source,
        "private static func probeInstalled(",
        "extension DeviceProfileCleaner: StaleProfileSweeping"
    )))
    check("try Minimuxer.isAppInstalled(bundleId: bundleID)" in reclaim_body,
          "R11: the reclaim path must use the throwing isAppInstalled")
    check("Minimuxer.lookupApp(" not in reclaim_body,
          "R11: lookupApp's nil means both 'not installed' and 'query failed' — "
          "reading it as 'not installed' deletes profiles of installed apps")
    # ④ 阳性对照必须**真的是设备查询**，且必须在删任何一份之前跑完。
    #    把 `== .installed` 改成 `= true` 能让对照永远通过 —— 通道不可信时照样全删。
    # ⚠️ **2026-09-20 跟进**：阳性对照改成「**带耗时的**探测 ＋ 再问一次同一个 ID」（R58 ✓）
    # ⇒ 这里的两处文本要**一起**更新 ✗ —— 否则断言与锚点都会失配 ✓
    #（**教训**：改任何一行之前，grep 守卫时不能只搜注释文案，**代码行本身就是锚点** ✗）。
    check("let firstControlProbe = await probeInstalledWithDuration(" in reclaim_body
          and "bundleID: controlBundleID" in reclaim_body
          and "operationCoordinator: operationCoordinator" in reclaim_body
          and "let positiveControlPassed = firstControlProbe.probe == .installed" in reclaim_body,
          "R11: the positive control must be an actual probe of a definitely-installed app")
    control_at = reclaim_body.find("let firstControlProbe = await probeInstalledWithDuration(")
    candidate_at = reclaim_body.find("for candidate in reclaimCandidates {")
    check(control_at != -1 and candidate_at != -1 and control_at < candidate_at,
          "R11: the positive control must run before any candidate is probed or deleted")
    # ⑤ `.abortPass` 必须**中止整轮**，而不是只跳过当前这一条。
    #    只跳过的话，后面的候选会继续被一条已经不可信的通道「判定」，等于没有保护。
    #
    #    2026-09-17 改成「先问完所有候选、再决定」之后，中止的形状变成
    #    「循环外 `guard … else { 记录原因; return }`」—— 语义比原来更强：
    #    **连已经问过的那几条也不删**（半路删掉一部分再中止，等于用一条已判定不可信的
    #    通道做了一半不可逆的事）。所以断言也跟着改成这个形状。
    check("case .abortPass:" in reclaim_body
          and "guard reclaimAbortReason == nil else { summary.reclaimAborted = "
              "reclaimAbortReason return summary }" in reclaim_body
          and reclaim_body.count("summary.reclaimAborted =") >= 2,
          "R11: .abortPass must record why and stop the whole pass")
    # ⑥ 中止必须进日志，且不能借用 `中断于`（那会让人以为整轮清理白跑了，
    #    而路径 1 的成绩其实仍然有效）。
    check("if let reclaimAborted" in cleaner_source
          and '"，回收中止：' in cleaner_source,
          "R11: an aborted reclaim must be visible — otherwise '回收 0' is misread "
          "as 'no candidate matched the marker'")
    # ⑦ 两个调用点都必须**显式**开启回收；默认值必须仍是 false（默认删设备数据是不可接受的）。
    check(cleaner_source.count("reclaimSealOrphans: Bool = false") == 2,
          "R11: orphan reclaim must stay opt-in at every entry point")
    check(squash(strip_comments(maintenance_source)).count("reclaimSealOrphans: true") == 1,
          "R11: idle maintenance must opt in explicitly")
    check(squash(strip_comments(coordinator_source)).count("reclaimSealOrphans: true") == 1,
          "R11: post-install cleanup must opt in explicitly")
    # ⑧ 源码断言只能证明「逻辑在」，证明不了每个分支**真的被测过** —— 那是单测的活。
    reclaim_tests = load("SealTests/Maintenance/ProfileReclaimPolicyTests.swift")
    check("func notInstalledWithHealthyChannelIsTheOnlyReclaimPath()" in reclaim_tests
          and "func unavailableNeverReclaims()" in reclaim_tests
          and "func failedPositiveControlAbortsTheWholePass()" in reclaim_tests
          and "func noCandidateIsEverReclaimedWhenPositiveControlFails()" in reclaim_tests,
          "R11: every branch of the reclaim decision needs a real unit test")
    # 大小写不敏感那条必须有**用混合大小写 key** 的单测。把 key 改成小写就能让
    # 上面那条源码断言（断言实现里写了 `lowercased()` 比较）继续绿着 ——
    # 所以这里要单独钉住「测试用的确实是混合大小写的 key」。
    case_test = section(
        reclaim_tests,
        "func currentBundleIdentifierIsNeverACandidate()",
        "func matchingIsCaseInsensitive()"
    )
    check('"com.kdt.livecontainer.seal.TEAM000009": "LIVE-UUID"' in case_test,
          "R11: the keep-map case-insensitivity needs a real unit test with a mixed-case key")
    check("func reclaimAbortIsVisibleWithoutClaimingTheWholeRunFailed()" in profile_cleaner_tests,
          "R11: the reclaim summary needs a real unit test")
    # 「开关漏传」是这条功能最典型的静默失效：`reclaimSealOrphans` 是个 Bool，
    # 漏传时编译不失败、别的单测也不红，只是旧 Team 的 profile 永远清不掉 ——
    # 而这正是用户报的那个现象。所以要有一条专门断言「调用方真的开了」的单测。
    maintenance_tests = load("SealTests/Maintenance/AppMaintenanceJobTests.swift")
    check("func maintenanceSweepEnablesSealOrphanReclaim()" in maintenance_tests
          and "receivedReclaimFlags" in maintenance_tests,
          "R11: the opt-in flag must stay covered by a real unit test")
    # 受保护集合必须有单测，而且必须覆盖**两个方向**：
    #   ① 扩展 ID 在集合里 ⇒ 不是候选（真机事故的直接修法）；
    #   ② 同一个 ID **不**在集合里 ⇒ 确实是候选（否则 ① 可能只是因为「形态没匹配上」而通过，
    #      也就是绿着坏掉 —— 判据被删空时测试照样全绿）。
    check("func protectedExtensionIsNeverACandidate()" in reclaim_tests
          and "func extensionIsCollectedEvenWhenRecordIsNotMarkedInstalled()" in reclaim_tests,
          "R11: the protected set needs real unit tests (extension protected / still a "
          "candidate without protection)")
    protected_test_body = section(
        reclaim_tests,
        "func protectedExtensionIsNeverACandidate()",
        "func protectedSetMatchingIsCaseInsensitive()"
    )
    check(protected_test_body.count("protectedBundleIDs: [extensionID]") >= 1
          and protected_test_body.count("protectedBundleIDs: []") >= 1,
          "R11: the protected-set test must assert both directions — with and without "
          "protection — or it passes for the wrong reason")
    # 构造侧：不得出现 `signedArtifactStatus` 门槛（源码断言已守实现，这里守**单测真的钉住了它**）。
    check("func extensionIsCollectedWhenStatusIsNil()" in reclaim_tests,
          "R11: the protected set must be tested with a nil install status")
    # 三个调用点各自要有单测证明「真的传下去了」。
    check("func protectedSetCoversExtensionsEvenWhenRecordIsNotMarkedInstalled()" in maintenance_tests,
          "R11: idle maintenance must prove it passes the protected set")
    settle_tests = load("SealTests/Renewal/SelfAppPendingHandoffTests.swift")
    check("func settleCleanupCarriesProtectedBundleIDsForOtherAppsExtensions()" in settle_tests,
          "R11: self-replacement settle cleanup must prove it passes the protected set — "
          "its keep-map only holds Seal itself, so extensions have no other protection")

    # R12: 批量续签的逐项成功日志 + 轮询日志降噪（2026-09-17 真机日志驱动）。
    #
    # ① 批量续签原来**一条逐项结果都不写** —— 「续签并安装成功」只在**单签**的
    #    `AppsViewModel.signAndInstall` 里写，而批量走的是 `RenewalCoordinator` →
    #    `SigningCoordinator.signAndInstall`。后果是真机上「某个 App 到底成没成」
    #    只能靠推断：2026-09-17 用户续签 LiveContainer 后界面停在「安装中」，
    #    取消后看到 App 像是重装了，却无法确认装没装上、描述文件是不是新申请的。
    #    排障入口只有导出的日志，而当时日志里**一个字都没有**。
    renewal_source = strip_comments(load("Seal/Core/Renewal/RenewalCoordinator.swift"))
    check('"SEAL-RENEW-020"' in renewal_source
          and "Self.describeProfile(updated)" in renewal_source,
          "R12: the batch renewal path must log a per-item success line")
    # 这条日志必须带上**描述文件身份**（UUID + 创建/到期时间）。
    # 只写「成功」两个字回答不了那个真正的问题：「换的是新申请的那份，还是旧的那份」。
    # 断言的是 `describeProfile` 的**函数体**而不是整个文件 —— 后者在函数被改成
    # `return ""` 时照样通过（定义还在，只是不再产出任何字段）。
    # 用 `section()` 而不是 `split(...)[1]`：后者会取到**文件尾**，
    # 于是「函数体里有没有这个字段」变成了「文件后面还有没有这个字段」。
    profile_body = squash(section(
        renewal_source,
        "static func describeProfile(",
        "private func emitFailure("
    ))
    check(profile_body != ""
          and "provisioningProfileUUID" in profile_body
          and "provisioningProfileCreationDate" in profile_body
          and "provisioningProfileExpirationDate" in profile_body
          and profile_body.count("SealLogTextFormatter.diagnosticTimestamp") == 2,
          "R12: the per-item success line must carry the profile identity (UUID + creation "
          "+ expiry), Beijing ISO8601-formatted so it can be compared with Apple's portal")
    # 实参漏传不会编译失败，只会让这条日志重新变成空白 —— 与 `reclaimSealOrphans`
    # 属同一类静默失效（见 R11 ⑦）。必须限定在 `RenewalCoordinator` 的构造块里查：
    # `logStore: logStore` 在 `AppContainer` 里出现 8 次，全局匹配会让
    # 「只删掉这一处」的变异检不出来。
    renewal_init = section(
        load("Seal/Application/AppContainer.swift"),
        "let renewalCoordinator = RenewalCoordinator(",
        "let appRecordRecovery"
    )
    check("logStore: logStore" in squash(renewal_init),
          "R12: the batch coordinator must be given a log store — a missing argument "
          "compiles fine and silently blanks the per-item log again")
    # 源码断言只能证明「字段被写出来了」，证明不了格式化真的产出了 UUID 与时间
    # （可能被脱敏吃掉、字段可能是 nil）。所以那条日志里唯一可测的纯函数要有单测，
    # 而且单测必须断言**完整**的 ISO8601 形态 —— 断言 `contains("T")` 这种单字符会
    # 同时匹配 `contains(_: Character)` 与 `contains(_: String)`，宏展开难以预料。
    log_tests = load("SealTests/Renewal/RenewalCoordinatorLogTests.swift")
    check("func profileIdentityIncludesUUIDAndBothDates()" in log_tests
          and "func missingDatesAreSpelledOutRatherThanOmitted()" in log_tests,
          "R12: the per-item success line needs a real unit test for its profile identity")

    # ② 轮询日志必须保持删除状态（2026-09-17 真机日志量化）。
    #
    # `restorePendingBatchResultIfNeeded` 由 `load()` 每 ~9 秒调用一次，而
    # 「没有待恢复的数据」与「当前有会话在进行」都是**正常路径**。
    # 那两条是 09-16「93 秒空白」排查时加的临时脚手架，实测占了全部日志的
    # **30%（73/244 行）**，把真实信号挤出了只保留 1000 条的环形缓冲。
    view_model_code = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))
    check("[BatchDebug]" not in view_model_code,
          "R12: the temporary [BatchDebug] scaffolding must stay removed — it was 30% of "
          "the log ring buffer and pushed real signal out")
    # 但「**确实有待恢复的数据、却被跳过**」是异常，仍要留痕 —— 那才是「结果丢了」的
    # 征兆。两条一起断言：正常路径静默（裸 `return`）＋ 异常路径有条件日志。
    # 2026-09-17 又加了第二个条件 `hasRestoredPendingBatchResult == false`：
    # 「已经恢复进会话」不是跳过（载荷要等抽屉关闭才清），否则每次 `load()` 轮询
    # 都会重复报同一条警告 —— 真机实测就是 1 条真警报 + 若干条重复。
    restore_body = squash(section(
        view_model_code,
        "private func restorePendingBatchResultIfNeeded(replacingRestoredSession: Bool = false)",
        "private func clearPendingBatchResult("
    ))
    check(restore_body != ""
          and "guard let payload = pendingPayload else { return }" in restore_body
          and "if pendingPayload != nil, hasRestoredPendingBatchResult == false {"
              in restore_body,
          "R12: the restore poll path must stay silent on the normal path — only "
          "'pending data exists and the restore was genuinely skipped' deserves a log line")
    check("hasRestoredPendingBatchResult = true" in restore_body
          and "hasRestoredPendingBatchResult = false" in view_model_code,
          "R12: the already-restored flag must be set on restore and cleared on dismiss, "
          "otherwise the skip warning either repeats or goes missing")
    # 2026-09-23：Seal 自替换结算会让同一份持久化载荷从「等待核验」更新为
    # 「已完成」。此时若重建一个 UUID，`.sheet(item:)` 会先撤掉旧抽屉、再呈现新抽屉，
    # 真机表现为等待抽屉闪一下后又弹一次结果。更新内容必须保留既有 sheet 身份。
    check("PendingBatchResultPayload.roundID(in: payload)" in restore_body
          and "?? batchRefreshSession?.id" in restore_body
          and "?? UUID()" in restore_body,
          "R12: a settled pending result must preserve the visible batch sheet identity — "
          "a new UUID makes SwiftUI dismiss and present a second drawer")

    # R13: 「Apple 要求双重认证」必须走专门的分类与提示（2026-09-17 真机取证，构建 95）。
    #
    # 加这条之前，Apple 返回 `Code：3018 / requires signing in with two-factor
    # authentication` 时界面给的是「Apple ID 验证失败 / 重试；如持续失败请核对
    # Apple ID 与密码」—— 而**密码完全没问题**：Apple 已经接受了密码，只是要求走第二步。
    # 用户会在一个正确的密码上反复试，甚至跑去重置密码。
    # 这类错法不崩、不编译失败，只在真机上把用户引错方向 ⇒ 判据与文案抽成纯函数
    # （`AppleAuthenticationDiagnosis`）+ 单测 + 守卫。
    diagnosis_source = strip_comments(
        load("Seal/Infrastructure/Accounts/AppleAuthenticationDiagnosis.swift")
    )
    check("static let twoFactorRequiredCode = 3018" in diagnosis_source,
          "R13: the two-factor error code must stay 3018 — it is the only stable "
          "identifier Apple gives (the description is localised and gets reworded)")
    # 判据必须**先认错误码**：描述会随 Apple 的措辞与语言变，错误码不会。
    # 描述只做兜底（万一 Apple 换码），不能成为唯一依据。
    check("if nsError.code == twoFactorRequiredCode { return true }" in diagnosis_source,
          "R13: the code check must come first and stand on its own — matching only on "
          "the description breaks the moment Apple rewords or localises it")
    # 这是整条功能的**全部意义**：提示里不能把用户引向一个正确的密码。
    # 源码断言只能证明「有这么个工厂」，证明不了它的文案 ⇒ 真正的护栏是单测（见下），
    # 这里额外钉住那个工厂没有去复用泛化文案。
    check("核对 Apple ID 与密码" not in diagnosis_source,
          "R13: the two-factor prompt must not reuse the generic 'check your Apple ID "
          "and password' advice — the password is exactly what is NOT the problem")
    check('code: "SEAL-AUTH-101a"' in diagnosis_source,
          "R13: the two-factor failure needs its own code so it is greppable in logs")

    # 三个映射入口：`make`（新账号登录）、`validate`（已存 session 重新验证）、
    # `failure(from:)`（Anisette 前置失败后的通用兜底）。
    # 「只在其中一条链路上加」是这类修复最容易犯的错，而且不崩、不编译失败。
    client_source = strip_comments(load("Seal/Infrastructure/Accounts/AppleAccountClient.swift"))
    check(client_source.count("AppleAuthenticationDiagnosis.isTwoFactorRequired(error)") == 3,
          "R13: every error-mapping entry point must route the two-factor error — "
          "covering only one path silently re-introduces the wrong advice elsewhere")
    check(client_source.count("AppleAuthenticationDiagnosis.twoFactorFailure(for: error)") == 3,
          "R13: every entry point must use the shared factory, not a hand-written prompt — "
          "two copies drift and only one of them gets fixed")

    # 顺序也是设计：双重认证是最具体的诊断（Apple 已接受密码），必须排在限流/网络之前。
    # 两个入口顺序不一致时，同一个错误在两条路径上会给出不同提示。
    # 断言的是**每个函数体内的相对位置**，不是「文件里有没有这两个字符串」。
    for entry_name, start_marker, end_marker in (
        ("AppleAuthenticationFailure.make",
         "static func make(stage: AppleAuthenticationStage, error: Error) -> ImportFailure {",
         "case .teamLookup:"),
        ("AppleAccountClient.validate",
         "func validate(",
         "nonisolated static func mask(_ appleID: String) -> String {"),
        ("AppleAccountClient.failure(from:)",
         "static func failure(from error: Error) -> ImportFailure {",
         "private struct AuthObjects"),
    ):
        entry_body = section(client_source, start_marker, end_marker)
        two_factor_at = entry_body.find("isTwoFactorRequired(error)")
        temporary_rejection_at = entry_body.find("isTemporaryAuthenticationRejection(error)")
        rate_limit_at = entry_body.find("isRateLimited(error)")
        check(two_factor_at != -1 and temporary_rejection_at != -1 and rate_limit_at != -1
              and two_factor_at < temporary_rejection_at < rate_limit_at,
              f"R13: {entry_name} must check two-factor before rate-limit/network — "
              "the more specific diagnosis has to win")

    # 新错误码**不能**落进「凭据失效」那一组：那会把账号标成需要重新验证，
    # 而这里账号和密码都是好的，只是第二步没走完。
    policy_source = strip_comments(
        load("Seal/Core/Accounts/AppleServiceFailurePolicy.swift")
    )
    check("SEAL-AUTH-101a" not in policy_source,
          "R13: the two-factor failure must not be classified as credentials-rejected — "
          "the password is fine, marking the account as needing re-verification is wrong")

    # 源码断言只能守「形状」，守不住「文案真的没把用户引错」。所以那几条必须由单测承担，
    # 守卫反过来钉住「这些单测确实存在」—— 防止测试被删空后仍然全绿。
    diagnosis_tests = load("SealTests/Accounts/AppleAuthenticationDiagnosisTests.swift")
    check("func code3018IsRecognisedAsTwoFactorRequired()" in diagnosis_tests
          and "func descriptionMarkerIsTheFallbackWhenTheCodeDiffers()" in diagnosis_tests,
          "R13: the two-factor classification needs a real unit test")
    check("func twoFactorFailureNeverTellsTheUserToCheckThePassword()" in diagnosis_tests,
          "R13: the 'never send the user to check the password' rule is the whole point "
          "of this fix — it must be pinned by a unit test, not just by prose")
    check("func makeRoutes3018ToTheTwoFactorFailure()" in diagnosis_tests,
          "R13: testing the classifier alone would not catch a removed branch in `make` — "
          "the routing itself needs an end-to-end assertion")
    check("func twoFactorFailureIsNotClassifiedAsCredentialsRejected()" in diagnosis_tests,
          "R13: the 'not credentials-rejected' boundary needs a unit test")

    # R14: 两条安装路径共用同一个心跳 + 扩展随父 App 保留（2026-09-17 真机，构建 97）。
    #
    # ① 普通安装卡了 **9 分多钟**，日志里从「开始安装」到用户导出日志**一行都没有** ——
    #    因为心跳当时只加在**自替换**那条路径上。同一条规则只落在两条链路中的一条，
    #    是本仓库反复踩到的形态（`InstallStageTimeline` 那次也是）。
    #    判据：心跳必须是一个共用实现，两条路径都走它。
    install_source = strip_comments(
        load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    )
    check("private func beginInstallHeartbeat(" in install_source,
          "R14: the install heartbeat must be ONE shared helper — two copies drift, "
          "and only one of them gets fixed")
    check(install_source.count("beginInstallHeartbeat(") == 3,
          "R14: BOTH install paths must use the shared heartbeat "
          "(1 definition + 2 call sites). A normal install that hangs logs nothing without it")
    check('let heartbeat = beginInstallHeartbeat("安装", budget: mergedTimeout)' in install_source
          and 'beginInstallHeartbeat("自替换安装", budget: budget)' in install_source,
          "R14: each path needs its own label, and the normal path must start the "
          "heartbeat before it blocks on the synchronous FFI")
    check("selfReplacementHeartbeatNanoseconds" not in install_source,
          "R14: the old inline heartbeat must stay gone — a second copy is exactly how "
          "the two paths drifted apart")

    # ② 扩展随父 App 保留。扩展不是独立安装的 App，`isAppInstalled` 对它恒为 false ⇒
    #    设备端核验对扩展完全瞎。此前扩展**只**靠 `protectedBundleIDs`（记录里出现过的 ID）
    #    保护，于是「主 App 不在记录里」时扩展失去全部保护 —— 主 App 却被核验救下。
    #    真机：`候选 4，回收 3，已装保留 1`，示例里主 App 与它的三个扩展并列。
    reclaim_source = strip_comments(
        load("Seal/Core/Maintenance/ProfileReclaimPolicy.swift")
    )
    check("static func isExtensionBundleID(" in reclaim_source,
          "R14: extensions of an installed app must be recognised via the parent prefix")
    check('if lowered.hasPrefix(parent + ".") { return true }' in reclaim_source,
          "R14: the parent prefix must end on a DOT boundary — without it sibling "
          "variants would 'protect' each other and reclaim would stop working entirely")
    cleaner_source = strip_comments(
        load("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift")
    )
    check("installedCandidates.insert(ProfileReclaimPolicy.normalized(entry.bundleID))"
          in cleaner_source,
          "R14: the 'installed parent' set must be built from THIS pass's candidates — "
          "a general installed-app list would let an ordinary app's ID prefix-match "
          "every orphan and silently disable reclaim")
    # 「先问完所有候选、再决定」是这条规则的**结构前提**：扩展要等父 App 的探测结果。
    # 顺序断言用相对位置，不是「文件里有没有这几个字符串」。
    reclaim_pass = section(
        cleaner_source,
        "var probes: [(uuid: String, bundleID: String, probe: ProfileReclaimPolicy.InstallProbe)] = []",
        "extension DeviceProfileCleaner: StaleProfileSweeping"
    )
    probe_at = reclaim_pass.find("probes.append(")
    abort_at = reclaim_pass.find("guard reclaimAbortReason == nil else {")
    installed_at = reclaim_pass.find("var installedCandidates: Set<String> = []")
    remove_at = reclaim_pass.find("removeProfile(entry.uuid)")
    check(probe_at != -1 and abort_at != -1 and installed_at != -1 and remove_at != -1
          and probe_at < abort_at < installed_at < remove_at,
          "R14: the reclaim pass must probe EVERY candidate before deleting any — "
          "the extension rule needs the complete 'which candidates are installed' set, "
          "and an abort must land before anything irreversible")
    check("ofAnyOf: installedCandidates" in reclaim_pass,
          "R14: the pass must consult the parent rule with the real candidate set — "
          "passing an empty set leaves the call in place while protecting nothing")
    # 受保护集合的规模是「候选为什么这么多」的第一归因：记录读不到时它会是 0/极小。
    # 2026-09-17 的日志里只有 `候选 4，回收 3`，看不出那一刻保护范围到底有多大。
    check('，受保护 \\(protectedCount)' in cleaner_source,
          "R14: the protected-set size must be in the log — without it, 'many candidates' "
          "cannot be told apart from 'the records were not read'")

    # ③ 安装超时分支的提取（文案与实现一致性的原文案断言已于 2026-10-23
    #    守卫瘦身时移除：MJ 裁定纯文案钉子去除，只保留结构断言）。
    # 用 `section_or_empty`：变异锚点 `if Self.isTimeoutInstallError(error) {` → `if false {`
    # 会**删掉这个标记**，用 `section()` 会让整轮守卫崩掉而不是报一条失败。
    timeout_branch = squash(section_or_empty(
        install_source,
        "if Self.isTimeoutInstallError(error) {",
        "if Self.isSelfReplacementBusyError(error) {"
    ))
    check("throw error" in timeout_branch,
          "R14: a timed-out install must be re-thrown, not retried (R05) — the underlying "
          "FFI may still be running, and a retry would put a second installd command on "
          "the same bundle id")

    # 两个新的归因计数必须有单测：源码断言证明不了「值真的被算出来了」。
    extension_tests = load("SealTests/Maintenance/ProfileReclaimPolicyTests.swift")
    check("func extensionOfAnInstalledCandidateIsRecognised()" in extension_tests
          and "func prefixMustEndOnADotBoundary()" in extension_tests
          and "func extensionOfANonInstalledParentIsNotProtected()" in extension_tests,
          "R14: the parent-prefix rule needs real unit tests — source assertions cannot "
          "prove the boundary behaviour")
    cleaner_tests = load("SealTests/Installation/DeviceProfileCleanerTests.swift")
    check("func protectedSetSizeIsReported()" in cleaner_tests
          and "func extensionKeptCountIsReportedSeparately()" in cleaner_tests,
          "R14: the new attribution counters need real unit tests")

    # R15: 脱敏不得吃掉 ISO 时间戳（2026-09-17 从真机日志发现）。
    #
    # 手机号模式的字符类里有数字与连字符，于是 `2026-09-17T06:38:18Z` 被整段当成号码，
    # `AppleAccountClient.mask` 对 6 / 8 位数字给出 `20****09` / `202****917`
    # ⇒ **日志里所有 ISO 时间戳的年月都没了**。日志是唯一的排障通道，时间戳被毁代价很大：
    # 证书的 notBefore / notAfter 相差一年，脱敏后几乎一模一样（只差 1 秒），
    # 看上去像「到期早于生效」，排查时差点被当成 bug 报上去。
    redactor_source = strip_comments(load("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift"))
    check('(?![A-Za-z0-9\\-:])' in redactor_source,
          "R15: the phone pattern must not stop inside a date — without excluding `-` and "
          "`:` from the trailing lookahead it matches `2026-09-17 14` and mangles timestamps")
    check("static func looksLikeDateFragment(" in redactor_source
          and '^(?:19|20)\\d{2}-(?:0[1-9]|1[0-2])(?:-(?:0[1-9]|[12]\\d|3[01]))?$' in redactor_source,
          "R15: a date-shaped match must be left alone — tightened to a real year + month so "
          "it cannot become a hole for phone numbers (1234-5678 / 2026-13 are not dates)")
    check("guard looksLikeDateFragment(match) == false else { return match }" in redactor_source,
          "R15: the phone redactor must actually consult the date guard")
    # 单测必须钉住「时间戳原样保留」与「真手机号照旧脱敏」两侧 ——
    # 只钉一侧时，把日期识别器放宽到吃掉手机号也不会红。
    redactor_tests = load("SealTests/Diagnostics/LogPrivacyRedactorTests.swift")
    check("func keepsISOTimestampsIntact()" in redactor_tests
          and "func certificateValidityPeriodStaysReadable()" in redactor_tests,
          "R15: keeping ISO timestamps intact needs a real unit test")
    check("func stillRedactsRealPhoneNumberShapes()" in redactor_tests
          and "func dateShapeDetectorRejectsPhoneLikeNumbers()" in redactor_tests,
          "R15: relaxing the date rule must not leak phone numbers — both sides need a test")
    # 纯数字 UUID 同样满足手机号模式字符类：被 mask 认领会保留区分个体的尾段，
    # 「脱敏后同键」的日志去重（R145）对这类日志静默失效（2026-10-23 CI 实证）。
    # 手机号规则必须把整段 UUID 让给 UUID 规则归一化，两侧都要有单测钉住。
    check("guard isUUIDShaped(match) == false else { return match }" in redactor_source
          and "static func isUUIDShaped(" in redactor_source,
          "R15: the phone redactor must leave UUID-shaped matches to the UUID rule — "
          "masking a numeric UUID keeps its distinguishing tail, so post-redaction "
          "dedup keys diverge and LogDedupPolicy silently stops merging")
    check("func numericUUIDsNormalizeToSameUUIDPlaceholder()" in redactor_tests,
          "R15: numeric UUIDs normalizing to one placeholder needs a real unit test")

    # R16: 缓存设备会话的活性探测（2026-09-17 加，**只取证不改变行为**）。
    #
    # 安装复用 `connect_to_rsd_services` 的缓存隧道会话，而这条链路上**没有任何一处**
    # 验证会话还活着：`start()` 的 900 秒缓存只查 `Minimuxer.ready()` 标志位，
    # `installSignedIPA` 的唯一漏斗 `if !isReady() { start() }` 同样只查标志位
    # ⇒ 标志为真时连 `start()` 都不调。而本仓注释**三处**都记着「死连接」这个失败模式。
    # 死会话上跑同步 FFI 会阻塞到 OS 放弃 —— 真机实测普通安装静默 9 分多钟。
    check("private func probeCachedSessionIfStale() async {" in install_source,
          "R16: the cached RSD session needs a liveness probe before an install")
    check("if attempt == 1 { await probeCachedSessionIfStale() }" in install_source,
          "R16: the probe must run before the FIRST attempt — that is the attempt that "
          "reuses whatever cached session happens to exist")
    # ⚠️ 探测**自己也不能卡住**：它要验证的正是「死连接会阻塞」。
    check("private static let cachedSessionProbeTimeoutSeconds: Double = 5" in install_source,
          "R16: the probe must be bounded (5s) — an unbounded probe on a dead session "
          "reproduces the very hang it is meant to diagnose")
    check("offThread(seconds: Self.cachedSessionProbeTimeoutSeconds)" in install_source,
          "R16: the probe must go through the bounded wrapper, not call the FFI directly")
    # ⚠️ 这一步**只记日志**：真正的补救是重建连接，而它会拆掉可能仍在跑的上一笔安装
    # 连接（R05）。没有直接证据之前不许动行为 —— 探测就是为了拿到那条证据。
    # ⚠️ 区间终点必须是 `probeCachedSessionIfStale` 的**下一个函数**，不能沿用 `init(`：
    # 2026-09-27 在两者之间插入了 `cachedSessionIsAlive`（它也调用 `fetchUDIDDetailed()`），
    # 沿用旧终点会把新函数**并进** `probe_body` ⇒ 「探测必须用真实往返」那条变异
    # （把 `fetchUDIDDetailed()` 换成 `ready()`）会被新函数里的 `fetchUDIDDetailed()` 救活，
    # 变异不再报红、R16 悄悄失去约束力。
    probe_body = squash(section_or_empty(
        install_source,
        "private func probeCachedSessionIfStale() async {",
        "\n    private func cachedSessionIsAlive("
    ))
    check(probe_body != ""
          and "Minimuxer.reset()" not in probe_body
          and "resetProvider()" not in probe_body,
          "R16: the probe must stay observation-only — resetting here would tear down a "
          "possibly still-running install (R05) before we even know the session is dead")
    check("fetchUDIDDetailed()" in probe_body,
          "R16: the probe must use a real round-trip that throws — a cached/flag-based "
          "check cannot tell a dead session from a live one")

    # R17: 「批量续签被自己替换中断」不许自相矛盾（2026-09-17 真机，构建 102）。
    #
    # Seal 自己替换自己时，进程**必然**在队列项还是 `running` 的时候被杀。旧进程只可写
    # `awaitingSealConfirmation`，新进程核验真实运行包身份后才可结算终态。
    #   日志「上次续签被中断，1 个应用的结果未知，需要重新核验」   ← 假警报
    #   队列文件里留下一个幽灵条目（其实成功的那一项）
    #   结果抽屉同时显示 completed(total: 2, succeeded: 2, failed: 0)
    # ⇒ 先恢复载荷、再结算队列；载荷里已定论的项按结果结算，只有真没结论的才降级。
    payload_source = strip_comments(
        load("Seal/Core/Renewal/PendingBatchResultPayload.swift")
    )
    # 这里自己加载一份（`store` 要到后面 G 段才定义）。
    queue_store_source = strip_comments(
        load("Seal/Infrastructure/Renewal/RefreshQueueStore.swift")
    )
    # 状态↔字符串的映射住在类型自己的文件里（2026-09-17 从 `AppsViewModel` 挪出来：
    # 原先它是 `private extension`，写入侧、读取侧、单测**三个文件**都要用 ⇒ 编译不过）。
    batch_session_source = strip_comments(
        load("Seal/Core/Renewal/BatchRefreshSession.swift")
    )
    # ⚠️ 两个条件都必须落在**新文件**上：`"extension X {"` 是 `"private extension X {"`
    # 的**子串**，只在别处查「有没有 private」是抓不到「被收回成 file 级」这个变异的。
    check("extension BatchRefreshSession.Item.State {" in batch_session_source
          and "private extension BatchRefreshSession.Item.State" not in batch_session_source
          and "BatchRefreshSession.Item.State {" not in view_model_code,
          "R17: the payload mapping must be internal and live with the type — it is used by "
          "the writer, the reader AND the tests; a file-private copy is exactly how this "
          "broke the build once")
    check("static func settledQueueStates(from payload: [String: Any]?)" in payload_source,
          "R17: the pending payload must be mappable to queue states — that mapping is "
          "what lets the queue recovery settle instead of guessing")
    # 只映射「已定论」的两态。把 `running` 或 `awaitingSealConfirmation` 映射上都等于
    # 替那个尚未由新进程核验的项宣布结果。
    check("case .completed: return .completed" in batch_session_source
          and "case .failed: return .failed" in batch_session_source
          and "case .waiting, .running, .preparingSealUpdate, .awaitingSealConfirmation: return nil" in batch_session_source,
          "R17: only settled states may be mapped — mapping `running` would claim a result "
          "for the very item that was killed mid-flight")
    check("if let known = settled[items[index].appID] {" in queue_store_source
          and "items[index].state = known" in queue_store_source,
          "R17: an interrupted item with a known result must be SETTLED, not downgraded")
    check("outcome.settledFromResult > 0" in view_model_code
          and "outcome.downgraded > 0" in view_model_code,
          "R17: the two outcomes must be reported separately — `settledFromResult` is a "
          "normal path (info), `downgraded` deserves the user-facing re-verification warning")
    # ⚠️ **顺序就是这条修复本身**：先恢复载荷、读出已定论的项，再结算队列。
    # 顺序反了的话，队列里那个 running 项会在载荷被读之前就被标成 unknown。
    recovery_body = squash(section_or_empty(
        view_model_code,
        "func recoverInterruptedQueueIfNeeded() async {",
        "private func settledQueueStates(from payload:"
    ))
    restore_at = recovery_body.find("restorePendingBatchResultIfNeeded(replacingRestoredSession: true)")
    settle_at = recovery_body.find("settledQueueStates(from:")
    recover_at = recovery_body.find("recoverInterruptedQueue(settled:")
    check(restore_at != -1 and settle_at != -1 and recover_at != -1
          and restore_at < settle_at < recover_at,
          "R17: the payload must be restored and read BEFORE the queue is settled — "
          "Seal kills itself mid-batch, so the running item's result only exists in the "
          "payload; settling first marks it 'unknown'")
    # 首开还必须先完成自替换结算，不能由根标签页抢先 load 并展示旧的 awaiting 载荷。
    # 这是 2026-09-23 真机首开仍显示“等待新版本核验”的根因：两条启动任务并发，
    # 结算后的载荷虽已落盘，首屏却已经拿到旧结果。应用页是唯一结果恢复入口。
    root_tab_code = strip_comments(load("Seal/App/RootTabView.swift"))
    apps_root_code = strip_comments(load("Seal/Features/Apps/AppsRootView.swift"))
    startup_maintenance_at = apps_root_code.find("await viewModel.runEssentialMaintenanceIfIdle()")
    startup_recovery_at = apps_root_code.find("await viewModel.recoverInterruptedQueueIfNeeded()")
    startup_load_at = apps_root_code.find("await viewModel.load(", startup_recovery_at)
    check("appsViewModel.performLightweightLaunchCheck()" not in root_tab_code
          and startup_maintenance_at != -1
          and startup_recovery_at != -1
          and startup_load_at != -1
          and startup_maintenance_at < startup_recovery_at < startup_load_at,
          "R17: first launch must settle self replacement before restoring the batch result; "
          "RootTabView must not race it with an AppsViewModel load")
    check("static func restoredResult(from payload: [String: Any]) -> BatchRefreshResult" in payload_source
          and "static func restorationFingerprint(from payload: [String: Any]) -> String?" in payload_source
          and "func settledSealPayloadRestoresAsFullyCompletedResult() throws" in load("SealTests/Renewal/PendingBatchResultPayloadTests.swift")
          and "func settledPayloadHasADifferentRestorationFingerprint() throws" in load("SealTests/Renewal/PendingBatchResultPayloadTests.swift"),
          "R17: a Seal result settled by the new process must restore as final, not retain the old awaiting count")
    queue_tests = load("SealTests/Renewal/RefreshQueueStoreTests.swift")
    check("func recoverInterruptedSettlesItemsThatAlreadyHaveAResult()" in queue_tests
          and "func settledItemsLeaveOutstanding()" in queue_tests,
          "R17: settling instead of downgrading needs real unit tests — source assertions "
          "cannot prove the state that comes out")
    payload_tests = load("SealTests/Renewal/PendingBatchResultPayloadTests.swift")
    check("func onlySettledStatesAreMapped()" in payload_tests
          and "func awaitingSealConfirmationIsNotSettled()" in payload_tests
          and "func newProcessCanSettleOnlyTheAwaitingSealItem() throws" in payload_tests,
          "R17: the payload mapping needs real unit tests")

    # R18: 安装等待「明显超常」的记录（2026-09-17 加，**只记日志、不改变行为**）。
    #
    # 普通小包安装 7–11 秒，而等待上限按包大小算（小包 804 秒、大包 2400 秒）。
    # 「慢」与「死」在没有设备端进度信号时**无法区分** ⇒ 不能据此提前放弃；
    # 能做的是把「卡在传输还是卡在 installd」写清楚，让下一次真机日志可判读
    # （界面还显示上传百分比 = 卡在传输；显示「设备正在安装」= 卡在 installd）。
    #
    # ⚠️ 阈值**必须按本次等待上限算**（2026-09-17 修正）：第一版写死 120 秒 ——
    # 那是按小包定的，而**大包本来就慢**（抖音 779 MB 等两分钟完全正常）
    # ⇒ 写死会对大包报**假警报**，而假警报会把真信号埋掉。
    check("private static func abnormalInstallWaitSeconds(budget: Double) -> Double" in install_source
          and "max(120.0, budget / 4.0)" in install_source,
          "R18: 阈值必须**按本次等待上限**算 —— 写死 120 秒会对大包报假警报"
          "（抖音 779 MB 的上限是 2400 秒，等两分钟完全正常）")
    heartbeat_body = squash(section_or_empty(
        install_source,
        "private func beginInstallHeartbeat(",
        "private static let cachedSessionProbeThresholdSeconds"
    ))
    check("didReportAbnormal == false, Double(waited) >= threshold" in heartbeat_body,
          "R18: the abnormal record must fire exactly ONCE — a 13-minute wait would "
          "otherwise write six copies of the same warning and bury the real signal")
    check("throw " not in heartbeat_body and "reset()" not in heartbeat_body,
          "R18: the heartbeat must stay observation-only — turning it into a watchdog that "
          "gives up early would fail genuinely slow installs (上限按包大小算)")
    # ⚠️ 两个调用点必须**各自**传自己的预算：漏传一个会让那条链路退回写死阈值。
    check('beginInstallHeartbeat("自替换安装", budget: budget)' in install_source
          and 'beginInstallHeartbeat("安装", budget: mergedTimeout)' in install_source,
          "R18: both install paths must pass their OWN budget to the heartbeat — "
          "少传一个，那条链路就会用错阈值（自替换 892 秒 vs 普通 804 秒不是同一个数）")

    # R19: Seal 早期的**裸** Bundle ID `com.mjorb.seal` 也要能回收（2026-09-17 真机截图）。
    #
    # 它不含 `.seal.` 中缀 ⇒ 旧实现下永远回收不掉：keep-map 的 key 是**当前**形态
    # （`com.mjorb.seal.<team>`），形态判据又不认它。设备上会长期留着一份陈旧的「Seal」profile，
    # 而**两份同名**会让用户手动清理时删错正在用的那一份（对应 Seal 立刻无法启动）。
    policy_source = strip_comments(load("Seal/Core/Maintenance/ProfileReclaimPolicy.swift"))
    check("if lowered == SelfManagedSealMigrationPolicy.canonicalBundleIdentifier { return true }"
          in policy_source,
          "R19: Seal 早期的裸 Bundle ID 也必须能回收 —— 否则那份陈旧 profile 永远清不掉，"
          "而两份同名的「Seal」会让人删错正在用的那一份")
    # 引用既有常量，不抄第二份字面量（同一条规则两份实现，迟早漂移）。
    check('canonicalBundleIdentifier = "com.mjorb.seal"' not in policy_source,
          "R19: 必须引用 SelfManagedSealMigrationPolicy.canonicalBundleIdentifier，"
          "不要在回收策略里再抄一份字面量")
    # ⚠️ 精确相等，不能前缀匹配：`com.mjorb.sealX` 不是 Seal 生成过的任何形态。
    check("hasPrefix(SelfManagedSealMigrationPolicy.canonicalBundleIdentifier)" not in policy_source,
          "R19: 裸 ID 必须精确相等 —— 前缀匹配会把 `com.mjorb.sealX` 这类无关 ID 也放进来")
    # ⚠️ **顺序就是安全本身**：两条守卫（keep-map / 宽松受保护集合）必须先跑。
    # 裸 ID 分支若跑到前面，「正在用的那一份」会被判成候选 ⇒ 删掉 Seal 自己。
    orphan_body = squash(section_or_empty(
        policy_source,
        "static func isReclaimableOrphan(",
        "static func normalized(_ bundleID: String) -> String {"
    ))
    keep_at = orphan_body.find("keepingByBundleID.keys.contains")
    protect_at = orphan_body.find("protectedBundleIDs.contains")
    bare_at = orphan_body.find("lowered == SelfManagedSealMigrationPolicy.canonicalBundleIdentifier")
    check(keep_at != -1 and protect_at != -1 and bare_at != -1
          and keep_at < bare_at and protect_at < bare_at,
          "R19: the bare-ID branch must come AFTER both guards — otherwise the profile Seal "
          "is actually using gets treated as a candidate, i.e. you delete Seal itself")
    policy_tests = load("SealTests/Maintenance/ProfileReclaimPolicyTests.swift")
    check("func sealCanonicalBareIdentifierIsACandidate()" in policy_tests
          and "func sealCanonicalBareIdentifierRespectsTheKeepMap()" in policy_tests
          and "func sealCanonicalBareIdentifierIsNotAPrefixMatch()" in policy_tests,
          "R19: 三个方向都要有单测 —— 认得出、受 keep-map 保护、且不前缀匹配")

    # R20: 把 anisette 准备这段静默括起来（2026-09-17 真机，构建 105）。
    #
    # 真机日志实测：`证书检查` 之后**直接跳到 2 分钟后的失败**，中间一行都没有 ——
    # 而这一步恰好最可能慢（`anisetteProvider.fetch()` 要本地签名内核生成设备环境，
    # 代码在 `SEAL-AUTH-107t` 的文案里就写明「本地签名内核生成设备环境时卡住」）。
    # 与安装心跳同一条纪律：**长等待必须留下可判读的时间线**。
    portal_source = strip_comments(
        load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    )
    sign_once_body = squash(section_or_empty(
        portal_source,
        "private func signOnce(",
        "var session = ALTAppleAPISession("
    ))
    before_at = sign_once_body.find('"签名：正在准备设备环境（anisette）"')
    fetch_at = sign_once_body.find("anisetteProvider.fetch()")
    after_at = sign_once_body.find('"签名：设备环境已就绪，耗时')
    check(before_at != -1 and fetch_at != -1 and after_at != -1
          and before_at < fetch_at < after_at,
          "R20: the anisette step must be bracketed — 日志里「证书检查」到失败之间曾空白 2 分钟，"
          "而这一步是最可能慢的那一步；没有这两行就无法归因")
    check("Int(Date().timeIntervalSince(anisetteStartedAt))" in sign_once_body,
          "R20: 完成那条必须带耗时 —— 「是不是这步慢」只能靠它判断")

    # R21: 「证书轮换失败」必须说清**后果**（2026-09-17 真机）。
    #
    # 轮换循环是「先撤销、再创建」，而创建只在「3022 + 还有下一张」时才继续 ——
    # **其它错误直接抛出，而证书已经撤销了**。所以走到这条失败时，
    # **用那些证书签名的 App 已经无法启动**（真机实测：某个账号 `证书检查：远端 0 张`，
    # 就是上一轮这么留下的）。旧文案只说「已释放 N 张」+「稍后重试」：
    # ① 用户不会知道「为什么我的 App 突然打不开了」；
    # ② 若失败原因是会话失效（`SEAL-AUTH-102c` 那条路径），「稍后重试」是**无效建议**。
    rotation_failure = squash(section_or_empty(
        portal_source,
        'title: "证书轮换失败"',
        'code: "SEAL-CERT-227"'
    ))
    check("用这些证书签名的 App 现在无法启动" in rotation_failure,
          "R21: 「证书轮换失败」必须写明后果 —— 走到这里时用那些证书签的 App 已经打不开了，"
          "不写用户只会看到「App 莫名启动不了」")

    # R22: 日志码索引必须与源码一致（2026-09-17 加）。
    #
    # 用户发来日志时靠 `docs/qa/log-code-index.md` 把 `[SEAL-XXX-NNN]` 翻译成人话。
    # **手工维护的索引一定会漂移** —— 真实踩到：`SEAL-APPID-305`（刻意去掉的本地硬拦）
    # 与 `SEAL-CERT-224` 已不在源码里，而旧日志里还留着它们，很容易误判成「现在还在报」。
    # ⇒ 两侧都断言：主表里的码必须仍在源码里；「已移除」表里的码必须**确实**不在。
    index_source = load("docs/qa/log-code-index.md")
    live_part, separator, removed_part = index_source.partition("## 已从源码移除")
    check(separator != "", "R22: 日志码索引必须有「已从源码移除」一节（旧日志会看到历史码）")
    # ⚠️ 只从**表格行**取码：前言里会引用历史码（用来解释「防的就是这种漂移」），
    # 把前言也算进来会让这条断言永远红（2026-09-17 实际踩到）。
    def table_codes(part):
        rows = "\n".join(
            line for line in part.splitlines() if line.lstrip().startswith("|")
        )
        return set(re.findall(r"`(SEAL-[A-Z]+-[0-9]+[a-z]?)`", rows))
    live_codes = table_codes(live_part)
    removed_codes = table_codes(removed_part)
    known_codes = all_log_codes()
    stale = sorted(live_codes - known_codes)
    check(len(live_codes) >= 20 and not stale,
          "R22: 索引里这些码在源码里已不存在（文档漂移，会误导排查）：" + "、".join(stale[:6]))
    resurrected = sorted(removed_codes & known_codes)
    check(not resurrected,
          "R22: 「已移除」表里的码又回到源码里了（要么删掉该行、要么它其实没被移除）："
          + "、".join(resurrected[:6]))

    # R23: 证书阶段的宽泛认证文本不许被推断为确定的账号失效或服务限流。
    #
    # `unauthorized` / `authentication` / `session` / `forbidden` 仅说明 Apple 没有
    # 完成当前证书请求；源码无法从中确认凭据、服务端限流或设备网络。用户反馈过
    # 「反复重新验证仍失败」，因此该出口先给等待后重签，只有提示持续时才建议验证。
    cert_failure = squash(section_or_empty(
        portal_source,
        'if normalized.contains("unauthorized")',
        "\n\n        return ImportFailure("
    ))
    check('code: "SEAL-AUTH-102c"' in cert_failure
          and "condition: .unexpected" in cert_failure
          and "action: .waitThenRetry" in cert_failure
          and "retryDisposition: .manual" in cert_failure,
          "R23: 证书阶段宽泛认证失败必须保留未分类事实与等待后手动重试合同")

    # R24: **跑在 per-bundle-ID 循环里的**每一个 portal 写入、App Group 预检读取，
    # 以及签名/续签写操作前的只读会话核验，都必须过 `withSessionRecovery`。
    #
    # 为什么这条最要紧：多扩展 App 的 Phase 1 每个 bundle ID 要发**两次**写请求，
    # 抖音（主 App + 8 扩展）就是 18 次突发 ⇒ 撞上 Apple 的短时限流返回 1100 ⇒
    # 被归类成「账号需要重新验证」⇒ 用户去重新验证、再签、又被限流（死循环）。
    #
    # ⚠️ **2026-09-17 修正：原来的断言是 `count(...) == 3`，而那个 3 是从当时的代码里数出来的**
    # —— 它把「覆盖不全」固化成了期望值，于是 `updateFeatures`（`ALTAppleAPI.shared.update`）
    # 一直没接退避重试，守卫却全绿。漏掉它的两种后果**都不报错**：
    # ① 主 App 撞 1100 ⇒ `guard ... else { throw error }` ⇒ **整个签名失败**；
    # ② 扩展撞 1100 ⇒ 走降级分支把 entitlements **清空**继续签 ⇒ 签名「成功」但扩展缺权限。
    #
    # ⇒ 期望值改为**按操作逐个点名**（缺哪个报哪个），再用计数兜住新增的 Portal 调用。
    # 刻意**不**覆盖的：`revoke`（证书轮换时单发一次）、`registerDevice` 及其他 `fetch*` ——
    # 它们不在 per-bundle-ID 热路径里。本团队已有 App Groups 的预检读取是例外：必须可退避恢复，
    # 否则读取一旦撞 1100，就无法计算映射后的权限并会让整轮签名失败。
    for label, why in (
        ('withSessionRecovery("创建 App ID \\(mappedBundleID)")',
         "创建 App ID"),
        ('withSessionRecovery("更新应用能力 \\(mappedBundleID)")',
         "更新应用能力（updateFeatures）—— Phase 1 里每个 bundle ID 的第二次写请求，"
         "与 addAppID 同等密集；主 App 撞 1100 会直接失败、扩展撞 1100 会被静默清空 entitlements"),
        ('withSessionRecovery("申请描述文件 \\(appID.bundleIdentifier)")',
         "申请描述文件"),
        ('withSessionRecovery("创建证书")',
         "创建证书 —— 它是整条流程里第一个真正落到 Apple 侧的变更，最容易撞上限流；"
         "漏掉它会让限流被误报成「账号需要重新验证」"),
        ('withSessionRecovery("分配 App Group \\(mappedBundleID)")',
         "分配 App Group（免费付费都走，对齐 SideStore freeFeatures）"),
        ('withSessionRecovery("读取 App Groups")',
         "读取 App Groups（签名前读取本团队已有组，识别可直接复用的团队后缀标识）"),
        ('withSessionRecovery("读取 App ID 列表", retriesOnTimeout: true)',
         "读取 App ID 列表（Phase 1 的**第一个**请求；2026-09-18 真机：它撞上 1100 时"
         "会直接让整轮签名失败，而失败点排在名额诊断之前 ⇒ 日志里连走到哪一步都看不出）"),
        ('withSessionRecovery("读取证书列表", retriesOnTimeout: true)',
         "读取证书列表（慢速路径；读操作，2026-09-18 补）"),
        ('withSessionRecovery("核验当前签名证书", retriesOnTimeout: true)',
         "profile-only 的当前签名证书核验（读操作；不确认远端仍有效就不许注入新 profile）"),
        ('withSessionRecovery("验证 Apple ID 会话", retriesOnTimeout: true)',
         "签名/续签写操作前的只读会话核验（允许安全地重试超时，不让一次瞬态读取失败漏过凭据恢复）"),
    ):
        check(label in portal_source, "R24: " + why + " 必须过退避重试")

    # App Group 顺序必须由签名产物规范化，不能靠删 App ID 达成。Apple 删除 App ID
    # 会使关联描述文件失效；任何针对单个三方应用的硬编码删除都是数据破坏风险。
    check("com.kdt.LiveContainer2.seal.CT8QZ7352B" not in portal_source,
          "R24: 不允许为 App Group 顺序硬编码删除 LiveContainer2 App ID")
    check("SealDidRebuildLC2AppIDForGroupOrder" not in portal_source,
          "R24: 不允许保留 App Group 顺序的一次性 App ID 删除迁移")
    # 注意：定义写的是 `withSessionRecovery<T>(`，不带 `<` 的计数只数得到**调用点**。
    check(portal_source.count("withSessionRecovery(") == 10,
          "R24: 退避重试的调用点数量变了（应为 10 个：创建 App ID / 更新应用能力 / 申请描述文件 / "
          "创建证书 / 分配 App Group / 读取 App Groups / 读取 App ID 列表 / 读取证书列表 / profile-only 当前证书核验 / 签名前只读会话核验）—— "
          "新增或删除 portal 调用时请同步这里，别只改这个数字、先确认新调用是不是也在热路径上")

    # R24b: `applications` 字典的查询必须用 mapped ID（2026-09-18 真机日志实锤）。
    #
    # 字典从 `prepared.appURL`（SigningWorkspace 已把 Info.plist 的 CFBundleIdentifier
    # 改写成 mapped ID）解析建键 ⇒ 键是 mapped；历史 bug 用 original ID 查 ⇒ 恒 nil ⇒
    # ① `requestedEntitlements` 恒空（签出的包不带任何能力，付费账号不分配 App Group）；
    # ② features 诊断恒报「本次 []」（build 138 日志「远端 ["TEAM000011"] vs 本次 []」）；
    # ③ 「跳过冗余 updateFeatures」优化永远不可能命中。
    # 注意：mapped 与 original 未必不同（无冲突时不加后缀），所以这条断言只能防**回退**，
    # 不能证明键一定对 —— 真正的判据是真机日志里「本次 []」变成真实能力集。
    r24_phase1 = section_or_empty(
        portal_source,
        "for (originalBundleID, mappedBundleID) in ApplePortalAppIDResolver.preparationOrder(",
        "preparedAppIDs.append((originalBundleID, mappedBundleID, appID))",
    )
    check("guard let application = applications[mappedBundleID]," in r24_phase1,
          "R24b: Phase 1 的 applications 查询必须用 mapped ID —— 用 original ID 查恒 nil，"
          "entitlements 全部静默丢失")

    # R25: 同步阻塞 FFI 的**每一处**等待都要有界（2026-09-17 审计出来的）。
    #
    # 本仓明文规则：「同步阻塞 FFI 的等待必须带超时」。而 `Minimuxer.isAppInstalled`
    # 有两处**只放到 `Task.detached`、没有任何超时** —— 那只把它挪出主线程，
    # **阻塞本身仍然无界**：死会话上不报错、只阻塞到操作系统放弃。
    # 其中一处跑在维护期 ⇒ 一次无界阻塞会让**整轮维护永远完不成**（日志里毫无线索）。
    #
    # ⇒ 抽出共用的 `BlockingCall.bounded`，三处共用；通道里那份重复实现改为委托。
    blocking_source = strip_comments(load("Seal/Infrastructure/Installation/BlockingCall.swift"))
    check("enum BlockingCall {" in blocking_source
          and "static func bounded<T: Sendable>(" in blocking_source,
          "R25: 必须有一个共用的「有界同步 FFI」包装 —— 每处各抄一份迟早漂移")
    check(re.search(r"HardTimeout\.run\(\s*seconds: seconds,", blocking_source) is not None,
          "R25: 有界包装必须真的走硬超时")
    verifier_source = strip_comments(load("Seal/Features/Apps/InstalledAppDeviceVerifier.swift"))
    check("await BlockingCall.bounded(" in verifier_source
          and "seconds: InstalledAppRefreshProbePolicy.timeoutSeconds" in verifier_source
          and "Task.detached" not in verifier_source,
          "R25: 设备核验的同步 FFI 必须有界 —— 只 Task.detached 不够，阻塞本身仍然无界")
    check("onLateCompletion: { _ in" in verifier_source
          and "await InstalledAppRefreshProbeGate.inventory.finish(probeID: probeID)" in verifier_source
          and "onWorkNeverStarted: {" in verifier_source,
          "R25: 设备核验的迟到原生调用必须释放安装代理自己的闸门")
    maintenance_probe = section(
        cleaner_source,
        "private static func probeInstalled(",
        "private static func probeInstalledWithDuration("
    )
    check("DeviceProfileNativeCall.perform(" in maintenance_probe
          and "seconds: BlockingCall.queryTimeoutSeconds" in maintenance_probe,
          "R25: 维护期的设备探测必须有界 —— 一次无界阻塞会让整轮维护永远完不成")
    # 通道那份重复实现必须**委托**，不能再抄一遍（「同一条规则两份实现」已踩过五次）。
    check("await BlockingCall.bounded(" in install_source
          and "cancelsWorkOnTimeout: cancelsWorkOnTimeout," in install_source
          and "            work\n        )" in install_source
          and "OffThreadOutcome" not in install_source,
          "R25: 安装通道的 offThread 必须委托给共用实现，不要保留第二份")
    # 安装后验证里的设备查询也是同步阻塞 FFI，而且**在循环里跑 8 次**。
    #
    # ⚠️ 2026-09-24 起这条判据同时管两件事（都在同一行代码上，分开写必然漂移）：
    #   ① **有界**（R25 本来的主题）—— 死会话上不报错、只阻塞到操作系统放弃；
    #   ② 探测必须走**会抛错**的 `isAppInstalled`，不能用折叠 `nil` 的 `lookupApp`
    #      （「查询失败」与「没装」被折成同一个值 ⇒ 隧道一抖，装好的 App 被判成验证失败）。
    install_probe = section(
        install_source,
        "private func probeInstalled(bundleID: String) async -> ProfileReclaimPolicy.InstallProbe {",
        "    #endif"
    )
    check("DeviceProfileNativeCall.perform(" in install_probe
          and "seconds: BlockingCall.queryTimeoutSeconds" in install_probe
          and "try Minimuxer.isAppInstalled(bundleId: bundleID)" in install_source,
          "R25: 安装后验证的设备查询必须有界，且必须用会抛错的 `isAppInstalled`"
          "（折叠 nil 的 `lookupApp` 会把「查询失败」读成「没装」）")

    # R26: 创建 App ID 的顺序 —— 主 App 必须优先（2026-09-17）。
    #
    # 用户报「只有抖音签不上、重新加 Apple ID 也不行」。抖音 = 主 App + 8 扩展，
    # 一次签名要连发 9 次 `addAppID`，而免费账号的 App ID 名额是主 App 与扩展**共享**的：
    # 扩展创建失败会「丢弃降级」继续签名，**主 App 创建失败则整个签名抛错**。
    # 原实现按 Bundle ID 字母序创建 ⇒ 只要有扩展的字母序排在主 App 之前
    #（`com.x.app-ext` < `com.x.app`，因为 `-` 的码位小于 `.`），
    # 它就会先把名额吃掉，轮到主 App 时名额已空 ⇒ 整个 App 签不上，而名额已经白花。
    #
    # 顺序抽成纯函数 `ApplePortalAppIDResolver.preparationOrder` 以便单测 ——
    # 源码断言只能证明函数存在，证明不了它真的把主 App 排在前面（名额充足时两种顺序结果一样，
    # 只有单测能钉住「主 App 在最前」这个**行为**）。
    check("static func preparationOrder(" in portal_source
          and "ApplePortalAppIDResolver.preparationOrder(" in portal_source,
          "R26: 创建 App ID 的顺序必须抽成 ApplePortalAppIDResolver.preparationOrder 并真的被调用")
    check("mappings.sorted(by: { $0.key < $1.key })" not in portal_source,
          "R26: 不能退回「按 Bundle ID 字母序创建 App ID」—— 扩展会先吃掉共享名额，主 App 反而签不上")
    # 只用于断言：某个变异可能恰好删掉标记，用 section() 会让整轮守卫带栈崩掉。
    app_id_order_body = section_or_empty(
        portal_source,
        "static func preparationOrder(",
        "\n}"
    )
    check("let lhsIsMain = lhs.mapped == mappedMainBundleID" in app_id_order_body
          and "if lhsIsMain != rhsIsMain { return lhsIsMain }" in app_id_order_body,
          "R26: preparationOrder 必须真的把主 App 排到最前（不是只留个名字）")
    check("return lhs.original < rhs.original" in app_id_order_body,
          "R26: 主 App 之外的条目仍要按原序稳定排序，否则同一份输入的顺序会抖、日志对不上")
    # 名额诊断必须**无条件**写：缺了它，「名额不够」与「请求过密被限流」在导出的日志里
    # 长得一模一样（都是 App ID 阶段报会话失效），于是「用户把日志发给我能看出失败原因吗」= 不能。
    check(r'"App ID 名额：本次需 \(portalMappings.count) 个（主 App 1 + 扩展 \(extensionAppIDCount)），"'
          in portal_source,
          "R26: 必须无条件写一条「App ID 名额」诊断 —— 否则两种成因在日志里无法区分")
    app_id_order_tests = load("SealTests/Signing/ApplePortalSigningFailureTests.swift")
    check("func ordersAppIDCreationWithTheMainAppFirst()" in app_id_order_tests
          and "#expect(order.first?.mapped == main)" in app_id_order_tests,
          "R26: 主 App 优先的顺序必须由单测钉住（源码断言证明不了它真的排到最前）")

    # R28: 切 tab 的 UI 测试不能用「裸 tap + 一次等待」（2026-09-17）。
    #
    # 这条在 CI 上红过一次（`ImportFlowUITests.swift:45` 的 XCTAssertTrue 超时），
    # 而**同一份代码重跑就绿** ⇒ 是抖动不是缺陷。机制：初始 mode 由
    # `AppsRootView.resolveInitialModeIfNeeded()` **程序化翻页**决定，
    # pager 动画未结束时 `tap()` 会被吞掉。该测试原有的注释只防住了
    # 「切 mode 之前」那一次点击，没防住「点完之后目标页没出现」。
    # ⇒ 改用 `tapStage`（点 → 等 → 没到就再点；它**不掩盖确定性缺陷** —— 真坏了重试 4 次照样红）。
    #
    # 为什么值得写进守卫：这类回归**只在 CI 上间歇性暴露**，本地（无 Swift 工具链）根本看不出来，
    # 每次误判都要花掉一轮 15 分钟 + 一次人工排查（本次就是）。守卫能把它挡在推送前。
    # `not in` 断言前必须 `strip_comments()` —— 注释里写反面示例是允许的（本文件注释就提到过裸 tap）。
    ui_tests = strip_comments(load("SealUITests/ImportFlowUITests.swift"))
    check("private func tapStage(" in ui_tests
          and 'app.buttons["已安装，0 个"].tap()' not in ui_tests
          and 'app.buttons["待签名，0 个"].tap()' not in ui_tests,
          "R28: 切 tab 的 UI 测试必须用 tapStage —— 裸 tap 会撞上程序化翻页的动画尾部被吞掉，"
          "而这类抖动只在 CI 上间歇性暴露")
    # ⚠️ 断言必须落在**确定性的选中态**上（2026-09-18 实测后加固）。
    # `TabView(.page)` + `selection` 绑定在程序化改 `mode` 时**偶发不翻页**
    # （该测试第 40-42 行的注释早就记过这个「header 竞态」）。实测证据：上一版把它改成
    # 「点 4 次、每次等 3 秒」**仍然失败** ⇒ 不是「tap 被吞」，而是**点击被接受了、页面没翻**。
    # ⇒ 断言「目标页文字出现」会让 CI 间歇性红，而那是 SwiftUI 的行为、不是 Seal 的缺陷。
    # 选中态直接反映 `mode`（`modeButton` 用 `.accessibilityAddTraits(... .isSelected ...)`），
    # 点击一旦被接受就立刻成立 ⇒ 确定性。
    check("XCTAssertTrue( button.isSelected," in squash(ui_tests),
          "R28: 切 tab 的断言必须落在**确定性的选中态**（`button.isSelected`）上 —— "
          "断言「目标页文字出现」依赖 `TabView(.page)` 翻页，会间歇性红")

    # R28b: **滑动**路径也要有同样的保护（2026-09-18 实测）。
    #
    # 上面那条规则原先只落在**点击**这条路径上：`tapStage` 已改成「点 → 等 → 没到就再点 +
    # 断言选中态」，而**滑动**那条仍在断言「目标页文字出现」—— 2026-09-18 构建 131 因此红：
    # `ImportFlowUITests.swift:63`（滑左之后 5 秒内「已安装应用」没出现）。
    # 而该提交**只有 8 张 PNG 删除、0 个 Swift 改动**，同一份测试代码在构建 130 是绿的
    # ⇒ 抖动，不是回归。**这是本仓第 7 次「规则只覆盖两条链路中的一条」**，所以守卫也要覆盖两条。
    #
    # 计数 1 = 裸滑动只允许出现在 `swipeStage` 内部（裸滑动会撞上程序化翻页的动画尾部被吞掉）。
    # 断言用 `squash` 写成一行式，避免数缩进空格（缩进一改守卫就莫名其妙地红）。
    check("private func swipeStage(" in ui_tests
          and ui_tests.count("pager.swipeLeft()") == 1
          and ui_tests.count("pager.swipeRight()") == 1,
          "R28b: 滑动路径也必须走 swipeStage —— 裸滑动会撞上程序化翻页的动画尾部被吞掉，"
          "而这类抖动只在 CI 上间歇性暴露")
    check("XCTAssertTrue( selected.isSelected," in squash(ui_tests),
          "R28b: 滑动路径的断言必须落在**确定性的选中态**（`selected.isSelected`）上 —— "
          "断言「目标页文字出现」依赖 `TabView(.page)` 翻页，会间歇性红")

    # R29: 证书轮换路径的「创建证书」也要过退避重试，且**共用**判据与间隔（2026-09-17）。
    #
    # `ApplePortalCertificateService`（证书轮换 / 孤儿证书清理）与
    # `ApplePortalSigningService`（签名）是**两条链路**，而「遇 1100 就退避」原先只落在签名那条上
    # —— 本仓第 6 次「规则只覆盖一条链路」。
    #
    # 为什么这条后果最严重：轮换的顺序是**先 revoke、再创建**。撤销成功而创建失败
    # （1100 被当成真过期、直接抛）会让这个账号变成 **0 张证书** ⇒
    # **用它签过的所有 App 立刻打不开**（不崩、不编译失败，只在真机上废掉一堆 App）。
    cert_service_source = strip_comments(
        load("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift")
    )
    check('withSessionRecovery("创建证书（证书轮换）")' in cert_service_source,
          "R29: 证书轮换路径的「创建证书」也必须过退避重试 —— 它前面刚 revoke 过，"
          "创建失败会让账号变成 0 张证书，用它签过的 App 全部打不开")
    # 判据与间隔必须**共用**签名服务那一份，不能在新链路里抄一份（抄一份迟早漂移成
    # 「同一个 1100 在一条链路上重试、在另一条上直接失败」）。
    # ⚠️ 断言必须**限定在重试循环体内**：R30 新加的文案分支里也出现了
    # `ApplePortalSigningService.isSessionExpiredError(error)`，用整文件的 `in`
    # 会让变异（把循环里的判据换成 `code == 1100`）**抓不到** —— 另一处出现把它兜住了。
    # 这是技能规矩 4 的实例：「片段在同一文件里出现多次时，`in` 断言就失去约束力」。
    cert_recovery_body = section_or_empty(
        cert_service_source,
        "private func withSessionRecovery<T>(",
        "private static func certificateMachineName("
    )
    check("ApplePortalSigningService.isSessionExpiredError(error)" in cert_recovery_body
          and "ApplePortalSigningService.sessionRecoveryBackoffNanoseconds" in cert_recovery_body,
          "R29: 退避重试的判据与间隔必须共用 ApplePortalSigningService 那一份")

    # R30: 证书创建被限流而失败时，文案必须说清两件事（2026-09-17）。
    #
    # 1100 原先**原样上抛**，落到调用方的通用 catch，变成
    # 「无法完成证书处理 … **没有返回明确失败原因**」+「重新同步证书后确认当前状态」——
    # 既没说清这是限流（不是登录真的失效），也没说清**旧证书已经撤销、
    # 这个账号现在可能没有可用证书**（本仓 R21 / R23 修过同一族的文案问题）。
    # 而这条链路的两个调用方（`revokeCertificateAndCreateLocal` / `executeCertificateCleanup`）
    # 都是**先撤销、再创建** ⇒ 创建失败 = 账号可能 0 张可用证书、已装 App 需要重新签名。
    # ⚠️ 只查文案不够：变异可以把条件改成 `if false` 而**文案原封不动** ——
    # 那样断言仍然全绿，而分支永远走不到。所以必须**同时断言分支条件**。
    # `if ApplePortalSigningService.isSessionExpiredError(error) {` 在文件里唯一
    # （重试循环里那处是 `guard ... else { throw error }`，形状不同）。
    check('code: "SEAL-CERT-233"' in cert_service_source
          and "这个账号现在可能没有可用证书" in cert_service_source
          and "if ApplePortalSigningService.isSessionExpiredError(error) {" in cert_service_source,
          "R30: 证书创建遇 1100 的文案必须写明「撤销已生效、账号可能没有可用证书」—— "
          "否则用户只看到「没有返回明确失败原因」，不知道要立刻重新创建一张")
    # ⚠️ 文案不能假设「一定发生了撤销」：设置页的「创建证书」按钮走的是同一个函数，
    # 那时没有任何撤销，说「撤销已生效」就是新的误导。

    # R31: 2026-09-18 真机（构建 118）——「只有抖音签不上」的真实失败链与三处修复。
    #
    # 日志证据（`Seal-log(14).txt`，构建 118，抖音两次尝试）：
    #   · **`退避` 零命中** ⇒ 退避重试一次都没触发（这些错误不是 `isSessionExpiredError`）；
    #   · 抖音两次**都没有** `App ID 名额` 那行 ⇒ 它根本没走到「建号」——
    #     失败在 Phase 1 的**第一个**请求 `fetchAppIDs`，而它原先既没退避重试、
    #     又排在名额诊断**之前** ⇒ 日志里连「走到哪一步」都看不出；
    #   · `appIDFailure` 给出的正确文案（「本次证书申请刚成功 ⇒ 更可能是限流，先等几分钟重试 /
    #     换账号」）被 `sign()` 的 catch **无差别替换**成「Apple ID 会话已过期 / 去「我的」重新验证」
    #     ⇒ 用户真的去重新加 Apple ID（原话：「重新添加 318***5*** 后我去签另一个应用是签名成功，
    #     我卸载后又签抖音 还是失败」）⇒ **死循环** —— 正是 `appIDFailure` 那段注释要避免的那个；
    #   · 证书列表拉取失败被 `try?` **吞掉错误**，日志只有「暂不可用」，分不出限流/超时/网络；
    #     这段静默在真机上长达 **112 秒**（06:48:46→06:50:38、06:54:37→06:56:29）。
    check("title: failure.title," in portal_source
          and "该 Apple ID 的登录状态已过期。签名过程中无法重新认证" not in portal_source,
          "R31: `sign()` 不能把 SEAL-AUTH-107 无差别替换成「去重新验证」—— "
          "那会覆盖 `appIDFailure` 特意写过的「先等几分钟 / 换账号」，把用户推回死循环")
    check("App ID 阶段开始：" in portal_source,
          "R31: Phase 1 的入口必须先留痕 —— 完整的名额诊断排在 `fetchAppIDs` 之后，"
          "那个请求一失败，日志里就完全看不出「走到了哪一步」")
    check("证书列表拉取失败：耗时" in portal_source
          and "Self.isSessionExpiredError(failure)" in portal_source,
          "R31: 证书列表拉取失败必须记下**原因与耗时** —— 原先 `try?` 把错误吞了，"
          "日志只有「暂不可用」，分不出是限流、超时还是网络")

    # R32: 2026-09-18 真机（构建 118）—— **进度文案撒谎，把用户推进了死循环**。
    #
    # 抖音（779.7 MB）在 `signingWorkspace.prepare()`（解压 / 改写 Bundle / 重签二进制 / 重新打包，
    # **完全不碰 Apple**）上花了 **112 秒**，而它原先被算进 `.preparingAccount`
    # （文案「正在验证 Apple ID」、进度固定 **16%**）⇒ 用户盯着「正在验证 Apple ID 16%」
    # 等了 2 分钟，判断「Apple ID 验证卡住了」，**于是去重新验证 Apple ID** ——
    # 正是「重新验证 → 又被限流」死循环的**入口**。
    # 同一次日志里 3105（4.3 MB）/ LiveContainer（4.9 MB）是秒级 ⇒「只有抖音卡」的真正原因是**包大**。
    #
    # ⇒ 给它单独一个阶段。下面五条断言，每一条漏了都会**静默错**：
    signing_stage_source = strip_comments(load("Seal/Core/Signing/SigningStage.swift"))
    check("case preparingBundle" in signing_stage_source
          and "正在准备应用文件" in signing_stage_source,
          "R32: `preparingBundle` 阶段必须存在，且文案不能是「正在验证 Apple ID」")
    # ⚠️ 2026-09-18：这里原先断言「`SigningProgressView` 的三处 switch
    #（segmentFraction / overallProgress / timelinePosition）都必须处理 `preparingBundle`」。
    # 那三处 switch 已合并成 `SigningProgressBudget` 的**唯一一张表**，
    # 「每个阶段都被进度界面接住」改由 R36 逐个阶段点名 —— 比原来的 `count >= 3` 更强：
    # 后者只能证明「`.preparingBundle` 出现了 3 次」，证明不了「10 个阶段都在」。
    check("case .preparingBundle: .signing" in strip_comments(
              load("Seal/Core/Signing/SigningCoordinator.swift")),
          "R32: `SigningStage.appState` 必须处理 `preparingBundle`")
    check("case preparingBundle" not in strip_comments(load("Seal/Core/Apps/AppState.swift")),
          "R32: **不要**给 `AppState` 加 case —— 它是 `Codable` 且被持久化，加 case 会波及"
          "所有 switch 与旧数据；这里只需要一个正确的**文案**，不需要新状态")
    prepare_count = portal_source.count("let prepared = try signingWorkspace.prepare(")
    progress_count = portal_source.count("await progress(.preparingBundle)")
    check(prepare_count > 0 and progress_count == prepare_count,
          "R32: 每一条 `SigningWorkspace.prepare` 路径都必须先发 `.preparingBundle` —— "
          "否则大 IPA 解压会被误显示成「正在验证 Apple ID」")
    check("应用文件准备完成（解压 + 结构改写；重签与打包另计），耗时" in portal_source,
          "R32: 这段准备必须记耗时 —— 原先它一行日志都没有，「等了 2 分钟」无法归因")
    # ⚠️ **文案不许声称它没做的事**（2026-09-18，由一份第三方审计发现）。
    # `signingWorkspace.prepare(...)` 只做「读中央目录 + 解压 + 结构改写 + 瘦身 + 归一化 +
    # 删旧签名」，**重签与打包都在它之后、不在这个计时窗口里**。
    # 原来那句写「（解压/改写/重签/打包）」会让人把它误读成「四件事加起来 N 秒」，
    # 从而**去优化解压**，而真正可能的大头（1.46 GB 的 deflate 打包）**根本没被计时**。
    check("（解压/改写/重签/打包）" not in portal_source,
          "R32: 「应用文件准备完成」的文案不许声称包含重签/打包 —— 它们不在这个计时窗口里")
    # 两处原本完全没埋点、却可能是耗时大头的阶段，必须有独立计时。
    # （打包：1.46 GB 走 deflate，按移动端单核 20–50 MB/s 估算量级 30–70 秒；
    #   重签：33 个 Mach-O 逐个串行，引擎无任何并发。）
    check("签名：打包完成（deflate），耗时" in portal_source
          and "签名：重签完成（逐 Mach-O 串行），耗时" in portal_source,
          "R32: 打包与重签必须各有独立耗时埋点 —— 它们是本地耗时的大头候选，"
          "原先完全没有埋点 ⇒ 「大包签名慢」只能靠猜")
    # R41: `prepare` 的耗时必须**拆出「解压」那一段**（2026-09-18 真机，构建 133）。
    #
    # 真机实测：抖音的 `prepare` 整体 **118 秒**，而它内部有**四次全树遍历**
    #（解压 / 结构改写 / 瘦身 arm64e / 归一化）⇒ 只报一个总数，**优化方向只能靠猜**
    #（3 号线原来猜「打包是最大头」，实测打包只有 1 秒 ✗）。
    # 拆成「解压 X 秒 / 其余遍历 Y 秒」两个数就足以定方向。
    # ⚠️ 这里**自包含地重新 load**（不依赖 `workspace_source`）—— 那个变量定义在本文件
    # 更靠后的 R35 段里，直接引用会 `UnboundLocalError`（本守卫自己抓到过 ✗）。
    # ⚠️ 锚点**刻意不含反斜杠**（2026-09-19）：Swift 的字符串插值是 `\(...)`，
    # 写进守卫的 Python 字符串要写 `\\(` —— 一旦层数写错，**断言与变异会一个过一个不过**
    # （本轮实际踩到 ✗）。改用不含反斜杠的 `prepared.xxxSeconds` 片段，转义层数为零 ✓。
    check("rewriteSeconds: rewriteSeconds" in strip_comments(
              load("Seal/Infrastructure/Signing/SigningWorkspace.swift"))
          and "prepared.rewriteSeconds" in portal_source
          and "prepared.stripSeconds" in portal_source
          and "prepared.normalizeSeconds" in portal_source,
          "R41: `prepare` 的耗时必须**拆到每一段**（解压 / 改写 / 瘦身 / 归一化）—— "
          "否则 105–120 秒里「解压」与「三趟全树遍历」无法区分，优化只能靠猜"
          "（「打包最大」与「解压最大」两个猜测**都**被实测推翻了 ✗）")

    # R42: **1100 不许被说成「限流」**（2026-09-19 真机，构建 141）。
    #
    # `withSessionRecovery` 的措辞判据就是 `isSessionExpiredError`（Apple 的 **1100 会话已过期**），
    # 而旧文案写「Apple 会话疑似被限流」✗ ⇒ 两个害处：
    #   ① 把用户引向「等一会儿再试」—— 而**退避治不好会话过期** ✗（白等 73 秒）；
    #   ② 日志里**看不到 1100** 这个真正的码 ⇒ 排查时只能看到「疑似限流」这种推测 ✗。
    # 真机证据（构建 141）：**两个不同 Apple ID、两次尝试形态完全相同**
    # ⇒ 那不是账号级的「限流」，是设备身份 / 网络出口级 ✓。
    check("Apple 会话已过期（1100）" in portal_source,
          "R42: 会话过期（1100）的措辞必须说准 —— 写成「疑似被限流」会把用户引向"
          "「等一会儿再试」（治不好），也让日志里看不到 1100 这个真正的码")

    # R43: **本地准备之后必须重建会话（换一份新的 anisette）**（2026-09-19 真机根因）。
    #
    # anisette 里的 `X-Apple-I-MD` 是**一次性验证码**，有效期只有几十秒 ✗；
    # 而 `prepare` 的解压 + 三趟全树遍历要 **105–120 秒** ✗
    # ⇒ 拿两分钟前取的 anisette 去请求 ⇒ Apple 判会话异常返回 **1100** ✗✗。
    #
    # 真机证据（构建 141，两次尝试、**两个不同 Apple ID，失败形态完全相同**）：
    #   23:56:05 「设备环境已就绪」（anisette 在这里取）
    #   → 120 秒本地准备 → 23:58:10 第一次 Apple 请求 ⇒ **1100** ✗
    #   而 gap **之前**的请求（fetchTeams / ensureDevice / 证书检查）**全部成功** ✓
    # ⇒ 时间顺序完全对上；也解释了「换账号也一样失败」（设备身份级，与账号无关）✓
    check("let freshSession = { (label: String) async -> ALTAppleAPISession? in" in portal_source
          and "var session = ALTAppleAPISession(" in portal_source,
          "R43: `prepare` 之后必须**重建会话**（重新取 anisette）—— "
          "anisette 的一次性码有效期只有几十秒，而本地准备要 105–120 秒 ⇒ "
          "不重建就是拿过期 anisette 去请求，Apple 判会话异常返回 1100")

    # R44: 阳性对照失败时必须输出**判别性诊断**（2026-09-19 真机，构建 141）。
    #
# 真机：「阳性对照未通过（com.example.seal.<TEAM_ID> 被答成未安装）」✗ ——
    # Seal 正在运行、它**一定**装着 ⇒ 核验通道在撒谎 ✓
    # 但「通道整体不可信」与「只有 Seal 自己的 ID 查不到」**现象完全相同** ✗
    # ⇒ 失败时必须再问两个**系统 App** 来判别，否则下一次真机日志仍然分不出来 ✓
    cleaner_source = strip_comments(load("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift"))
    check("com.apple.Preferences" in cleaner_source and "com.apple.mobilesafari" in cleaner_source,
          "R44: 阳性对照失败时必须输出**判别性诊断**（拿系统 App 再问一次）—— "
          "否则「通道不可信」与「只有 Seal 自己查不到」在日志里分不开")

    # R58: 阳性对照失败时，诊断里**必须带探测耗时**，并**再问同一个 ID 一次**（2026-09-20 真机）。
    #
    # `InstallProbe.unavailable` 把**超时**（`BlockingCall.bounded` 到点）与
    # **抛错**（`isAppInstalled` throw）**折叠成同一个值** ✗
    # ⇒ 真机日志里那句「阳性对照未通过」**分不出是哪一种** ✗，
    # 而两者的处置完全不同：**超时** ⇒ 通道还没就绪 / 已死；**抛错** ⇒ 查询被拒 ✓。
    #
    # 真机构建 175 实测（`Seal-log(28).txt`）：两次中止都发生在**刚启动**
    #（冷启动后 22 秒 / 自替换重启后 60 秒），且同行都带 `dump 尝试 N 次`；
    # 16 秒后再跑就正常了 ⇒ **强烈指向「启动早期通道还没就绪」** ✓
    # ⇒ **耗时是最便宜的判别器**（超时必然贴近上限、抛错是瞬时的 ✓），
    #   而「再问一次同一个 ID」能把「瞬时失败」与「通道持续撒谎」分开 ✓。
    check("probeInstalledWithDuration" in cleaner_source
          and "第一次=" in cleaner_source
          and "第二次=" in cleaner_source
          and 'String(format: "(%.1fs)", seconds)' in cleaner_source,
          "R58: 阳性对照失败时必须输出**带耗时的**探测结果（并再问同一个 ID 一次）✗ —— "
          "否则「超时」与「抛错」在日志里分不开，"
          "而真机实测中止都发生在刚启动、16 秒后就正常 ⇒ 分不出就没法定位 ✓")
    # R58b: `TimedProbe` **必须显式遵循 `CustomStringConvertible`**（2026-09-20 真机踩到）✗
    #
    # 光有一个 `var description` **不会**让字符串插值用它 —— 插值走的是**合成的**
    # memberwise 描述 ⇒ 真机日志里打出来的是
    # `TimedProbe(probe: Seal.…InstallProbe.unavailable, seconds: 2.4e-05)` ✗
    #（而且长到被日志行**截断** ✗）⇒ **诊断反而把日志变难读了** ✗。
    # ⇒ 这类「加了诊断、但诊断静默降级成噪音」的退化，只有守卫能钉住 ✓。
    check("struct TimedProbe: CustomStringConvertible" in cleaner_source,
          "R58b: `TimedProbe` 必须显式遵循 `CustomStringConvertible` ✗ —— "
          "只写 `var description` 不会被字符串插值采用（插值走合成的 memberwise 描述）⇒ "
          "日志里会打出原始结构体并被截断，诊断变噪音 ✗")

    # R59: 「加入 QQ 群」必须保留**两条路径**（2026-09-20）。
    #
    # `mqqapi://card/show_pslcard?...&uin=<群号>&card_type=group` 是**主路径**
    #（QQ 装了就直接开群资料卡 ✓），短链 `qm.qq.com/q/XXXX` 只在 **QQ 没装**时兜底 ✓。
    # ⚠️ **换群时两处必须一起改** ✗ —— 短链是**不透明**的，从链接本身看不出群号 ✗，
    # 只换短链会让主路径跳进**旧群** ✗✗（2026-09-20 实际踩到 ✓）。
    # ⚠️ 本断言只能钉「两条路径都还在」✓；「两处指向同一个群」**无法静态校验** ✗
    #（要联网解析短链才拿得到群号 ✗）⇒ 只能靠上面那段注释 + 台账提醒 ✓。
    community_source = load("Seal/Features/Settings/SealCommunityView.swift")
    check("private let qqGroupNumber" in community_source
          and "private let qqJoinURL" in community_source
          and "mqqapi://card/show_pslcard" in community_source
          and "openURL(fallback)" in community_source,
          "R59: 「加入 QQ 群」必须保留**两条路径**（`mqqapi` 主路径 ＋ 短链兜底）✗ —— "
          "删掉任一条：**没装 QQ 的用户点进去没有任何反应** ✗")

    # 系统编辑菜单（复制、粘贴、全选）跟随 App 的首选本地化；未声明中文时会
    # 按开发语言回退到英文。QQ PNG 自带浅色不透明底，必须裁成圆角才能适配深色背景。
    app_info_plist = load("Seal/Resources/Info.plist")
    localization_project = load("project.yml")
    check("<key>CFBundleDevelopmentRegion</key>\n\t<string>zh-Hans</string>" in app_info_plist
          and "<key>CFBundleLocalizations</key>\n\t<array>\n\t\t<string>zh-Hans</string>" in app_info_plist,
          "Localization: app bundle must declare Simplified Chinese so native edit menus use Chinese")
    check("developmentLanguage: zh-Hans" in localization_project,
          "Localization: Xcode project development language must remain Simplified Chinese")
    check('if imageName == "BrandTelegram" {' in community_source
          and "image.clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))" in community_source,
          "Community: opaque QQ icon must be clipped to rounded corners while Telegram stays circular")

    # R60: 发布正文必须**只取「第一个版本」那一节**（2026-09-20 修）✗
    #
    # 原来是 `NOTES="$(cat RELEASE_NOTES.md)"` ✗ ⇒ **更新弹窗把所有历史版本全列出来**
    #（实测：整个文件 74 行 / 5 个版本 ✗），而且旧版本文案里带 `installation_proxy` /
    # `installd` 这类**内部术语** ✗✗ —— 那是给开发者看的，不该出现在用户弹窗里 ✓。
    # ⚠️ 两个发布档（完整档 + 快速档）**都有**这段 ✗ ⇒ 必须**同时**钉住 ✓。
    release_workflows = (".github/workflows/ios.yml", ".github/workflows/ios-release.yml")
    check(all('NOTES="$(cat RELEASE_NOTES.md)"' not in load(w) for w in release_workflows)
          and all("if (found) exit; found=1" in load(w) for w in release_workflows),
          "R60: 发布正文必须**只取第一个版本一节** ✗ —— 取整个文件会让更新弹窗"
          "列出所有历史版本（且含内部术语）✗；两个发布档都要改 ✓")

    # R60b: `RELEASE_NOTES.md` 的**第一节版本必须等于 `MARKETING_VERSION`**（2026-09-20）✓
    #
    # 因为正文只取第一节（R60 ✓）⇒ 两者不一致就会**给用户发错版本的说明** ✗✗
    #（例如新版本写好了、版本号没 bump ⇒ 弹窗显示上一版的文案 ✓；
    #  或把新版本**追加到末尾**而不是置顶 ⇒ 同上 ✓）。
    #
    # ⚠️ **第一版判据写成「第一个是最高版本」—— 太弱** ✗：
    # 把第一节的 `# ` 降级成 `## `（等于**删掉**第一节）之后，
    # 剩下的第一个（1.1.16）**自己就是最高** ⇒ 判据照样 PASS ✗✗，
    # 变异检查当场报 `Guard failed mutation check: R60b` ✓。
    # ⇒ 改成跟 `MARKETING_VERSION` **对账** ✓（这才是真正要守的东西 ✓）。
    # Config/Version.xcconfig 是唯一版本源，Base.xcconfig 让主 App 与扩展继承同一值。
    marketing_versions = set(re.findall(
        r"(?m)^\s*MARKETING_VERSION\s*=\s*([^\s/]+)",
        load("Config/Version.xcconfig")))
    notes_first = re.findall(r"^# (\d+\.\d+\.\d+)", load("RELEASE_NOTES.md"), re.M)
    check(len(marketing_versions) == 1
          and len(notes_first) >= 1
          and notes_first[0] in marketing_versions,
          "R60b: `RELEASE_NOTES.md` 的**第一节版本必须等于 `MARKETING_VERSION`** ✗ —— "
          "发布正文只取第一节（R60）⇒ 不一致就会**给用户发错版本的说明** ✗；"
          "新版本必须**置顶**，不能追加到末尾 ✓")

    # R45: 重签前必须有「**分界日志**」（2026-09-19 真机，构建 147）。
    #
    # 真机：Seal 在 `signing` 阶段**直接闪退** ✗（两次都在同一位置，日志到此为止，
    # 没有 error、没有打包、没有安装）⇒ 导出日志里连
    # 「死在重签**前**还是重签**中**」都分不出来 ✗。
    # ⇒ 重签前必须留一行，把问题一分为二 ✓。
    check("签名：开始重签（逐 Mach-O 串行）" in portal_source,
          "R45: 重签前必须有「分界日志」—— 真机上 Seal 在 signing 阶段闪退，" 
          "没有它连「Swift 侧准备」与「签名器内部」都分不开")

    # ⚠️ **R46 已移除**（2026-09-19）：签名器从 `Vendor/rork-sign` 换成了上游
    # `SideSign` + `CodeSignKit` ✓（用户死命令「一个代码不漏地抄，不要打补丁」✓），
    # 而 `Seal/Infrastructure/Signing/RorkAppSigner.swift` **整个文件已删除** ✗
    # ⇒ 这条断言失去了对象 ✓。
    #
    # 🔴 **但它守的知识必须留档** ✗ —— 真机（构建 147）Seal 在 `signing` 阶段被 iOS
    # **按 CPU 预算杀掉**（崩溃日志 `bug_type 202`：90 秒 CPU / 166 秒，
    # 超过「180 秒内 50%」的上限），而当时签名阶段**一行日志都没有** ✗
    # ⇒ 连「死在哪个 bundle」都不知道 ✗。
    #
    # 换签名器之后这个能力**变弱了** ✗（必须如实记录，别让它悄悄消失）：
    #   · `rork-sign` 有 `AppSigningOptions.diagnostics`，Seal 打开后能拿到**逐 bundle** 的诊断 ✓；
    #   · 上游 `SideSign` 只有 `verboseLog`（逐 bundle，但走 `print` ⇒ **进不了 Seal 的日志** ✗）
    #     与 `signApp(progress:)`（`Progress.completedUnitCount` **逐 Mach-O 累加**，
    #     但没有回调、只能轮询 ✗）。
    # ⇒ **现在真机上「死在哪个 bundle」只能靠 `SEAL-STAGE-001` 的阶段边界 + 日志戛然而止推断** ✗。
    # ⇒ **真机回归时必须专门验证**：抖音（9 个 bundle）重签**不再**被 CPU 预算杀掉 ✓；
    #    若再被杀，就去接上游 `progress:`（它是上游自己的 API ✓，不算发明 ✓）。

    # R47: Bundle ID 的报错必须**说清是 Apple 的规定**，并指出「显示名可以带表情」
    #（2026-09-19 用户问「Bundle ID 能不能带符号/表情」）。
    #
    # 带空格 / 中文 / 表情 / 符号的 Bundle ID 会被 **Apple 直接拒绝** ✗ ——
    # 不是 Seal 的限制。而「桌面显示的名字」写在 `CFBundleDisplayName`，**可以带表情** ✓。
    # 不把这两件事分开说，用户会以为「Seal 不支持表情」✗。
    bundle_policy_source = strip_comments(load("Seal/Core/Signing/BundleIDPolicy.swift"))
    check("Apple 规定" in bundle_policy_source and "App 名称" in bundle_policy_source,
          "R47: Bundle ID 的报错必须说清「这是 Apple 的规定」，"
          "并指出想带表情应该改「App 名称」—— 否则用户会以为 Seal 不支持表情")

    # R48: 签名器诊断**必须过滤**（2026-09-19 真机，构建 151 —— 我自己引入的回归 ✗）。
    #
    # 打开签名器诊断后，它对**每个** bundle（含 `BDAlogProtocol.bundle` 这类纯资源包）
    # 和每个 Mach-O 各打一行 ⇒ 抖音一次 **200+ 行** ✗
    # ⇒ 1000 条环形缓冲被占满，把**阶段 / 耗时 / 错误**全挤掉 ✗
    #（实测那一份日志 204/240 行都是「重签：」✗）。
    #
    # ⚠️ 过滤太松会刷爆日志、太紧会丢掉崩溃点 —— 两种都**不编译失败、也不崩**，
    # 所以既要有纯函数 + 单测，也要有这条守卫 ✓。
    portal_filter_source = strip_comments(
        load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    )
    # ⚠️ **2026-09-19 收窄**：签名器已从 `rork-sign` **换成上游 `SideSign`** ✓
    #（用户死命令「照抄」✓），而上游的诊断走它自己的 `debugLog` ✗ ——
    # **不再经过 Seal 的回调** ⇒ 原来的 `guard Self.isUsefulSigningDiagnostic(message)` 调用点**已移除** ✓。
    #
    # ⇒ 断言改成**只要求过滤规则本身还在** ✓（它是对的 ✓，将来若再接诊断出口就直接用 ✓）；
    #    **不再要求调用点存在** ✗（那会把「已换成上游签名器」这件事判成红 ✗）。
    check("static func isUsefulSigningDiagnostic(" in portal_filter_source,
          "R48: 签名器诊断的**过滤规则**必须保留 —— 一旦再接诊断出口，不过滤会刷爆 "
          "1000 条环形缓冲，把阶段 / 耗时 / 错误全挤掉（真机实测 204/240 行都是「重签：」）")

    # R49: 判 Mach-O 时**不许把整个二进制读进内存**（2026-09-19 真机，构建 151）。
    #
    # `rewriteExecutablePathReferences` 对**全树每个 Mach-O** 调用一次，
    # 而它第一步是 `Data(contentsOf:)` ⇒ 抖音 30+ 个 framework、几百 MB 白搬进内存 ✗
    #（紧接着的 `firstRange` 判定在**绝大多数二进制上都会失败** ✗）。
    # 实测：「归一化」段 **45 秒** ✗ + 崩溃日志 `Footprint: +956.91 MB` ✗，
    # 而崩溃点正是最大的 `AwemeCore.framework` ✓。
    # ⇒ 必须用 `.mappedIfSafe`（mmap，不复制、不占常驻内存）✓
    # ⚠️ **2026-09-19 真机崩溃后反转**：这里**必须用普通读取，绝不能用 mmap** ✗✗
    #
    # 崩溃栈：`_platform_memmove` ← `Data._Representation.replaceSubrange` ←
    #         `SigningWorkspace.rewriteExecutablePathReferences`，
    # 异常：`EXC_BAD_ACCESS (SIGBUS)` / `KERN_PROTECTION_FAILURE`，
    # 地址落在 **mapped file** 区域（`vmRegionInfo` 明确指认 ✓）。
    #
    # 原因：本函数会 `replaceSubrange` **原地改写**这份 Data 再 `write` 回盘 ✗；
    # Swift 的 COW 判定「唯一引用」⇒ **直接在映射页上写** ✗ ⇒ 写只读页 ⇒ SIGBUS ✗✗。
    # ⇒ **判据：凡是要改写的 Data 一律不许 mmap；只有纯读的检查才可以用** ✓
    workspace_src = strip_comments(load("Seal/Infrastructure/Signing/SigningWorkspace.swift"))
    check("guard var data = try? Data(contentsOf: machOURL) else { return }" in workspace_src
          and "Data(contentsOf: machOURL, options: .mappedIfSafe)" not in workspace_src,
          "R49: `rewriteExecutablePathReferences` 会**原地改写**这份 Data ⇒ 必须普通读取 ✗ —— "
          "用 mmap 会在写映射页时 SIGBUS（2026-09-19 真机崩溃 ✓）")

    # ⚠️ **R52 已移除**（2026-09-19）：签名器从 `Vendor/rork-sign` 换成了上游
    # `SideSign` + `CodeSignKit` ✓（用户死命令「一个代码不漏地抄，不要打补丁」✓），
    # `Vendor/rork-sign` **整个目录已删除** ✗ ⇒ 这条断言失去了对象 ✓。
    #
    # 🔴 **但它守的知识必须留档** ✗ —— 已核实：
    #   `CodeSignKit/MachOParser.swift:555` 只有「**读** cryptid」没有「清零」✓，
    #   `SideSign` / `SideStore` 也**完全不处理** ✗。
    #
    # 后果（原文照录）：
    #   「a decrypted image that still advertises cryptid=1 makes dyld attempt
    #     FairPlay decryption with the wrong account and **crash at launch**」
    # ⇒ **签名后启动崩溃** ✗✗ —— 最高严重级。
    #
    # ⇒ **真机回归时必须专门验证「装完能不能启动」** ✓（这是换签名器引入的**已知风险** ✓）。
    # ⇒ 若真的启动崩，把原来那个补丁移植到 `CodeSignKit` ✓
    #   （原型见 `Vendor/rork-sign` 的历史提交 `b548021` ✓，
    #    以及 `docs/upstream-alignment.md` 的台账 ✓）。

    # R54: `ios.yml` 的 push 触发路径必须覆盖**整个 `Vendor/`**（2026-09-19 实踩 ✗）
    #
    # 原来只列了 `Vendor/Minimuxer/**` ✗ —— 于是「改了
    # `Vendor/CodeSignKit/Package.swift`（统一 swift-crypto 版本）」**根本不触发 CI** ✗✗，
    # 推上去后干等，还以为 CI 在跑 ✓。
    #
    # ⚠️ 而现在 `Vendor/` 里已经有**签名器本体**（`SideSign` / `CodeSignKit` ✓）
    # 和它的一串依赖（`GSACryptoKit` / `libdeflate` / `AnisetteKit` ✓）
    # ⇒ 改它们却不跑 CI = 可能把坏代码推上去而毫无察觉 ✗。
    #
    # ⇒ 断言必须是 `Vendor/**`（整目录 ✓），不能是某个子目录 ✗。
    #（`paths` 只决定**要不要触发**，不影响构建耗时 ✓。）
    ios_workflow = load(".github/workflows/ios.yml")
    check('"Vendor/**"' in ios_workflow
          and '"Vendor/Minimuxer/**"' not in ios_workflow.split("paths:")[1].split("workflow_dispatch")[0],
          "R54: `ios.yml` 的 push 触发路径必须覆盖整个 `Vendor/**` ✗ —— "
          "只列 `Vendor/Minimuxer/**` 会让「改了签名器却不跑 CI」，推上去干等 ✓")

    # R55: 签名身份读取必须走**上游 `MachOParser`**（2026-09-19，换签名器的一部分 ✓）
    #
    # 背景：Seal 原来用 `RorkSigner.checkMachOCodeSignatures` ✗ —— 它**整块读**可执行文件；
    # 上游 `SideStore/CertificateManager.swift:325` 用的是 `MachOParser(url:)` ✓，
    # 而 `MachOParser` 内部是 `.mappedIfSafe`（**mmap** ✓）⇒ 更省内存 ✓。
    #
    # ⚠️ 这条路径**喂给 `SEAL-CERT-232`** ✗（「读不出身份 ⇒ 中断证书轮换」）
    # ⇒ 影响的是**真实行为**，不是纯诊断 ✓。
    # ⚠️ 实测：把 `RorkSigner` 的引用全删掉后，**原来的守卫照样全绿** ✗
    # ⇒ 说明这条路径**此前没有任何守卫覆盖** ✓ ⇒ 补上 ✓。
    identity_reader = strip_comments(
        load("Seal/Infrastructure/Renewal/AppBundleSigningIdentityReader.swift")
    )
    check("import CodeSignKit" in identity_reader
          and "try? MachOParser(url: executableURL)" in identity_reader
          and "parser.x509Certificates()" in identity_reader
          and "RorkSigner." not in identity_reader,
          "R55: 签名身份读取必须走上游 `MachOParser`（mmap ✓）✗ —— "
          "退回 `RorkSigner` 会变成整块读，且这条路径喂给 SEAL-CERT-232，影响真实行为 ✓")

    # R50: 读**可执行文件**（取 entitlements / 改 load commands）时**不许整块读入**
    #（2026-09-19 真机：崩溃点正是「**刚开始签最大的 `AwemeCore.framework`**」✗）。
    #
    # 这些调用只需要 Mach-O 的**头部 / load commands**，却把整个二进制搬进内存 ✗
    # —— 抖音的 framework 有上百 MB，而崩溃日志里 `Footprint +956.91 MB` ✓。
    # 两条链路（AppBundleSigner / BundleSigner）都要，缺一条就等于没修 ✗。
    # ⚠️ **2026-09-19 真机崩溃后收窄**：mmap **只准用在纯读的地方** ✓
    #
    # 保留（纯读）：`readEntitlementsXML(...)` / `inspectMachO(...)` / 缓存条目 decode ✓
    # 回退（会被改写 ✗）：签名主路径的 `input`（进签名器）/ `var executable`（会被重新赋值）
    #   —— 二者都会 SIGBUS（同 R49 ✓）。
    # ⚠️ **R50 已移除、判据改由 R57 承接**（2026-09-19）：签名器换成上游
    # `SideSign` + `CodeSignKit` 后，`Vendor/rork-sign` **整个目录已删除** ✗
    # ⇒ 原来那两条断言失去了对象 ✓，**但同样的判据已重定向到 `CodeSignKit`** ✓（见下面的 R57 ✓）。
    #
    # 🔴 **但「mmap 判据」必须留档** ✗ —— 这是 2026-09-19 真机 SIGBUS 换来的：
    #   **不是「哪里该用 mmap」，而是「这份 Data 会不会被原地写」** ✓
    #   · **只读 ⇒ mmap 安全** ✓
    #   · **原地写 ⇒ 必须整块读** ✓（`SigningWorkspace.rewriteExecutablePathReferences`
    #     —— 这条**仍然由 R49 钉住** ✓）
    # ⇒ 换成上游签名器后，这条判据在 `CodeSignKit` 里同样适用 ✓
    #   （上游 `MachOParser` 用 mmap 读 ✓、`MachOSigner:301` 用 `subdata` 复制后改 ✓）。
    # ✅ **照抄上游 `mahee96/CodeSignKit`（SideStore 用的签名器）的内存策略**（2026-09-19 ✓）
    #
    # 用户指示「**照抄，禁止乱发明**」✓ —— 上游的做法是：
    #   `MachOParser.swift:154,157` 用 `Data(contentsOf:…, options: .mappedIfSafe)` 读 ✓
    #   `MachOSigner.swift:301` 用 `workingData.subdata(in: 0..<codeLimit)` **复制出新 Data 再改** ✓
    # ⇒ **mmap 读（0 内存）+ 复制后改（1×）⇒ 全程 1 份** ✓
    #
    # ⚠️ **为什么这里 mmap 安全** ✗（本仓 2026-09-19 在别处踩过 SIGBUS ✓）：
    # 本文件的签名入口**全部是 `_ data: Data`（不是 `inout`）** ✓，
    # 改写都发生在 `var output = data` 的 **COW 副本**上 ✓ ⇒ mmap 那份**只被读** ✓。
    # **反面**：`SigningWorkspace.rewriteExecutablePathReferences` **原地改** ⇒ 那里**必须**整块读 ✓（R49）。
    # **⇒ 判据不是「哪里该用 mmap」，而是「这份 Data 会不会被原地写」** ✓。
    # （上面那条断言已随 `Vendor/rork-sign` 删除 ✓ —— 同样的判据现在适用于 `CodeSignKit` ✓。）

    # R53: `rewriteExecutablePathReferences` 必须**先分块预扫描**，命中才整块读 ✓
    #
    # 2026-09-19 两次真机迭代的结论（两个极端都不能选 ✗）：
    #   ① 整块 `Data(contentsOf:)` ⇒ 抖音全树 1.46 GB 白读 ⇒ **45 秒 + 内存峰值** ✗
    #      用户实测：内存峰值让 iOS **jetsam** 批量杀后台（**网易云 + LocalDevVPN 一起被杀** ✗）
    #   ② `.mappedIfSafe` ⇒ 下面要 `replaceSubrange` 原地改写 ⇒ **SIGBUS 崩溃** ✗✗
    #   ③ **分块扫描** ✓ ⇒ 既不吃内存 ✓ 也不 SIGBUS ✓
    #
    # ⚠️ 分块扫描必须排在**整块读之前** ✗ —— 排后面等于没改 ✓。
    # ⚠️ 重叠必须保留 `needle.count - 1` 字节 ✗ —— 漏掉跨块匹配会导致**该改写的没改**
    #    ⇒ 装完闪退 ✗✗（这条最危险，所以也钉住 ✓）。
    #
    # ⚠️ **判据里的实现细节在 2026-09-26 换过**（这条断言原本钉的是
    # `Data(buffer[0..<total]).range(of: needle) != nil`）：那行**每轮都新建一份 `Data`**
    #（= 一次 malloc + memcpy，最大 256 KB），而本函数对**全树每个 Mach-O** 调用
    #（抖音全树 1.46 GB）⇒ 白搬约 1.4 GB ✗。现在改成在缓冲区上直接扫
    #（`Self.bufferContains`，零拷贝 ✓），**语义逐字节不变**。
    # ⇒ 判据跟着换成新实现的调用点 ✓ —— **R91⑦** 另外钉住「不得退回 `Data(buffer[...])`」
    #    以及「跨块 overlap 与 `memmove` 必须保留」。
    check("func containsBytes(" in workspace_src
          and "guard containsBytes(rpathNeedle, in: machOURL) else { return }" in workspace_src
          and "return Self.bufferContains(base, count: total, needle: needleBytes)" in workspace_src
          and 0 <= workspace_src.find("guard containsBytes(rpathNeedle, in: machOURL)")
          < workspace_src.find("guard var data = try? Data(contentsOf: machOURL)")
          and "findsNeedleStraddlingAChunkBoundary" in load(
              "SealTests/Signing/SigningWorkspaceChunkedScanTests.swift"),
          "R53: `rewriteExecutablePathReferences` 必须先**分块预扫描**、命中才整块读 ✗ —— "
          "整块读会让 jetsam 杀后台（网易云 + LocalVPN 一起被杀 ✓），mmap 会 SIGBUS ✗")
    # R57: **换签名器之后，「内存策略」这条判据必须钉在新内核上**（2026-09-19）✓
    #
    # R50 守的是 `Vendor/rork-sign` 的 mmap 读 ✗ —— 那个目录已删 ✓；
    # 而它守的**知识**现在适用于上游 `CodeSignKit` ✓（这是「照抄」能成立的前提 ✓）：
    #   · `MachOParser.swift:154,157` 用 `.mappedIfSafe` 读 ✓（0 常驻内存 ✓）
    #   · `MachOSigner.swift:301` 用 `subdata` **复制出新 Data 再改** ✓（全程 1 份 ✓）
    # ⇒ **整条链路只有 1 份内存** ✓ —— 这正是抖音（780 MB + 8 扩展）不再 jetsam 的原因 ✓。
    #
    # ⚠️ 这条断言**不是形式主义** ✗：本仓 2026-09-19 实测过另一条路 ——
    # 整块 `Data(contentsOf:)` 让抖音签名的内存峰值到 **2.11 GB**
    #（`JetsamEvent`：`largestProcess = "Seal"`，`rpages 129697 × 16KB` ✗），
    # 连带把后台的网易云 / LocalDevVPN 一起杀掉 ✗✗。
    # ⇒ 谁把 `CodeSignKit` 的 mmap 改成整块读，谁就把那个 2 GB 峰值请回来了 ✗。
    codesignkit_parser = load("Vendor/CodeSignKit/Sources/MachOParser.swift")
    codesignkit_signer = load("Vendor/CodeSignKit/Sources/MachOSigner.swift")
    check("Data(contentsOf: execURL, options: .mappedIfSafe)" in codesignkit_parser
          and "Data(contentsOf: url, options: .mappedIfSafe)" in codesignkit_parser,
          "R57: 上游 `CodeSignKit/MachOParser` 必须**用 mmap 读**（`.mappedIfSafe`）✗ —— "
          "改成整块读会把抖音签名的内存峰值请回 2.11 GB，触发 jetsam 批量杀后台")
    check("workingData.subdata(in: 0..<min(codeLimit, workingData.count))" in codesignkit_signer,
          "R57: 上游 `CodeSignKit/MachOSigner` 必须**复制出新 Data 再改**（`subdata`）✗ —— "
          "在 mmap 的那份上原地改会写只读页 ⇒ SIGBUS（本仓 2026-09-19 真机踩过 ✓）")

    filter_test_source = load("SealTests/Signing/SigningDiagnosticFilterTests.swift")
    check("signedCodeAlwaysPasses" in filter_test_source
          and "resourceBundlesAreDropped" in filter_test_source,
          "R48: 过滤规则必须有单测（signedCode 必须放行 / 资源包必须丢掉）—— "
          "过滤太紧会丢掉崩溃点，而那种错法不编译失败、也不崩")

    # R36: 进度条与阶段轨道的数值只许来自 `SigningProgressBudget`（2026-09-18）。
    #
    # 起因：用户反馈「百分比进度条和底部 5 个横杠都是跳着走的，不像 0→100 的丝滑」。
    # 根因不是动效 —— 是**进度只是 `SigningStage` 的纯函数**（10 个阶段 → 10 个写死的
    # 常数、没有任何时间项），于是两次阶段推送之间界面只能冻结、阶段一变就跳一格；
    # 而同一套语义还写在**三处 switch** 里（`segmentFraction` / `overallProgress` /
    # `timelinePosition`），改一处漏两处也不会报错。
    #
    # 现在收敛成路径感知的预算表 + 一组纯函数：完整重签有十个阶段，profile-only
    # 只会走其中六个真实阶段。两条路径要分别守：
    #   ① 路径上每个阶段都必须有预算 —— 漏一个，界面上那个阶段会停在上一阶段的数值上；
    #   ② 每张表内部的连续性 `ceiling_i == floor_{i+1}` —— 破了它，阶段切换时进度会跳一下或往回退。
    # 两条都属于「不崩、不报错、只在真机上看得见」，只能靠守卫 + 单测钉住。
    budget_source = strip_comments(load("Seal/Core/Signing/SigningProgressBudget.swift"))
    stage_source = strip_comments(load("Seal/Core/Signing/SigningStage.swift"))
    stage_names = re.findall(r"^    case (\w+)$", stage_source, re.M)
    # 这条是**正则漂移**的哨兵：取不到阶段名时下面那个循环会变成空集 ⇒ 永远绿。
    check(len(stage_names) >= 10,
          "R36: 没能从 `SigningStage` 里取到阶段名（正则漂移 ⇒ 「每个阶段都有预算」会退化成空检查）")
    full_budget_source, profile_budget_source = budget_source.split(
        "private static func profileOnlyPlan(for stage: SigningStage) -> Plan {", 1
    )
    profile_budget_source = profile_budget_source.split("static func bucketTotal(", 1)[0]
    for stage_name in stage_names:
        check("case .%s:" % stage_name in full_budget_source,
              "R36: 阶段 `%s` 没有进度预算 —— 界面上它会停在上一阶段的数值上" % stage_name)
    budget_rows = re.findall(r"floor: ([0-9.]+), ceiling: ([0-9.]+),", full_budget_source)
    check(len(budget_rows) == len(stage_names),
          "R36: 预算表行数（%d）与阶段数（%d）不一致" % (len(budget_rows), len(stage_names)))
    for row_index in range(len(budget_rows) - 1):
        check(budget_rows[row_index][1] == budget_rows[row_index + 1][0],
              "R36: 阶段预算必须首尾相接（ceiling_i == floor_{i+1}）—— "
              "破了它，阶段切换时进度会跳一下或往回退")
    profile_stage_names = (
        "waitingForChannel", "preparingAccount", "preparingBundle",
        "preparingCertificate", "preparingAppID", "preparingProfiles",
    )
    for stage_name in profile_stage_names:
        check("case .%s:" % stage_name in profile_budget_source,
              "R36: profile-only 阶段 `%s` 没有进度预算" % stage_name)
    profile_rows = re.findall(r"floor: ([0-9.]+), ceiling: ([0-9.]+),", profile_budget_source)
    check(len(profile_rows) == len(profile_stage_names),
          "R36: profile-only 预算表行数（%d）与真实阶段数（%d）不一致" % (
              len(profile_rows), len(profile_stage_names)))
    for row_index in range(len(profile_rows) - 1):
        check(profile_rows[row_index][1] == profile_rows[row_index + 1][0],
              "R36: profile-only 阶段预算必须首尾相接（ceiling_i == floor_{i+1}）")
    budget_view = strip_comments(load("Seal/Features/Apps/SigningProgressView.swift"))
    for budget_symbol, budget_why in (
        ("SigningProgressBudget.bucketCount", "轨道格数"),
        ("SigningProgressBudget.bucketFill(", "轨道每一格的填充"),
        # ⚠️ 2026-09-19：`overallProgress`（**估算**）**不再**被视图使用 ——
        # 用户明确要求「圈圈不要假预估」⇒ 环与数字只取 `confirmedProgress` ✓。
        # 估算函数本身**保留**（`bucketFill` 仍在用），但不再要求视图消费它 ✓。
        ("SigningProgressBudget.confirmedProgress(", "进度环的「已确认」那一段"),
        # ⚠️ 2026-09-19：`isEstimated`（估算态）**不再**被视图使用 ——
        # 扫光与呼吸点都已随「圈圈不要假预估」去掉，它现在没有读者了 ✓。
        # 函数本身**保留**（语义仍是「这个阶段有没有真实进度信号」），只是不再要求视图消费 ✓。
        # ⚠️ 2026-09-26（构建 48 真机，用户要求）：`showsOwnElapsed`（进度卡片是否该显示
        # 「本阶段已用时」）**已整条删除** —— 卡片不再显示自己的计时 ✓。这条正向断言
        # 随之撤掉，换成下面那对「不许再显示 + 安装阶段必须保留」的反向断言 ✓。
        ("SigningProgressBudget.confirmedProgress(", "进度环的「已确认」那一段"),
    ):
        check(budget_symbol in budget_view,
              "R36: `SigningProgressView` 必须用 " + budget_symbol + "（" + budget_why + "）")
    # ⚠️ 2026-09-26（构建 48 真机，用户要求）：进度卡片**不许再显示自己的计时**。
    # 用户原话：「去掉那个阶段上的等待多少时间的文案，设备安装阶段的保留。」
    # ⇒ 原 `elapsedClock(_:)`（「本阶段已用时 m:ss」）与 `SigningProgressBudget.showsOwnElapsed`
    #   / `elapsedDisplayThreshold` 已整条删除；**只有设备安装阶段**保留计时
    #   （`InstallWaitNote` 的「设备正在安装… · 已等待 m:ss」，单签与批量抽屉共用）。
    # 两条都钉：① 卡片上不许再出现「本阶段已用时」（注释已 strip，注释里提它是允许的）；
    #          ② 安装阶段的 `InstallWaitNote` 必须还在（否则连「等了多久」都没了）。
    check("InstallWaitNote(startedAt: session?.installStartedAt)" in budget_view,
          "R36: 设备安装阶段（`.installing` / `.verifying`）必须保留 `InstallWaitNote` 的等待说明")
    # ⚠️ 反向断言（2026-09-19）：**估算函数不许回流到界面**。
    # 用户已明确否掉「圈圈跟着假预估爬」，而 `overallProgress` 就是那份估算的唯一出口
    #（它仍被单测与轨道兜底分支使用，所以函数本身留着）。
    # 只查「视图有没有调它」比只查「视图有没有写死常数」更强 —— 后者挡不住「换了个来源骗人」。
    check("SigningProgressBudget.overallProgress(" not in budget_view,
          "R36: 界面上的百分比只能来自 `confirmedProgress`（有真实信号才有数字）—— "
          "`overallProgress` 是按 τ 收敛的估算，回流到界面就是重新编数字")
    check(budget_view.count("renewalExecutionPath: renewalExecutionPath") >= 2,
          "R36: 单签进度环与轨道必须同时使用实际续签路径，不能只改其中一个")
    batch_view = strip_comments(load("Seal/Features/Apps/BatchRefreshView.swift"))
    # 2026-10-04 并行 UI：headline 改为总进度 + 阶段分布，不再有单项轨道。
    # 因此"批量轨道用实际路径"这条只在仍用 SigningStageTrack 时要求。
    check("renewalExecutionPath: session.currentRenewalExecutionPath" in batch_view
          or "SigningStageTrack(" not in batch_view,
          "R36: 批量续签轨道必须使用当前项的实际续签路径")
    # ⚠️ 刻意**不加**「视图必须调 hasRealSignal」这条正向断言：那个符号在视图里出现两次
    #（环 + 轨道），删掉一处仍会留下另一处 ⇒ 断言失去约束力，而变异锚点又只能打在
    # 「恰好还剩那一处」上，看起来在守、其实没守（本仓已为「同一模式多处出现」踩过一次）。
    # 真正会拦住误删的是编译器 —— 视图不调它就没有那个变量，`swift-regression` 直接红 ✓。
    # 界面里不许再出现写死的进度常数 —— 那正是「跳着走」的来源。
    for stale_progress in (
        "case .preparingBundle: return 0.23",
        "case .preparingCertificate: return 0.30",
        "case .installing: return 0.93",
        "case .verifying: return 0.99",
        "segmentFraction(for stage: SigningStage)",
        "timelinePosition(for stage: SigningStage)",
    ):
        check(stale_progress not in budget_view,
              "R36: `SigningProgressView` 不许再写死进度（%s）—— "
              "数值只许来自 `SigningProgressBudget`" % stale_progress)
    # 单测必须真的在守这两条性质：测试被删空或改宽之后，上面的源码断言照样全绿。
    budget_tests = strip_comments(load("SealTests/Signing/SigningProgressBudgetTests.swift"))
    check("func everyStageBudgetMeetsTheNextOne()" in budget_tests
          and "current.ceiling == next.floor" in budget_tests,
          "R36: 单测必须断言「阶段预算首尾相接」")
    check("func profileOnlyStageBudgetsMeetTheNextOne()" in budget_tests
          and "renewalExecutionPath: .profileOnly" in budget_tests,
          "R36: 单测必须断言「profile-only 阶段预算首尾相接」")
    check("func theTwoLongStagesNoLongerStandStill()" in budget_tests
          and "#expect(bundle > 30)" in budget_tests,
          "R36: 单测必须断言「两个长阶段不再一动不动」")

    # R33: 「**读**可重试超时、**写**绝不可」是硬规则（2026-09-18）。
    #
    # 为什么读要开：读是幂等的（`fetchAppIDs` / `fetchCertificates`），超时重试最坏只是多花时间；
    # 而**限流时 Apple 的响应会变慢**，20 秒超时后直接失败太脆 ——
    # 而且超时**不是**会话过期（`isSessionExpiredError` 为假）⇒ 原先完全不重试。
    #
    # 为什么写绝对不行：`addCertificate` 的注释写明 ——「请求超时**不代表失败**：
    # Apple 可能已经建好证书、只是响应没回来；即使建好了也**拿不回来**（私钥随响应返回）
    # ⇒ **绝不盲目重试（会多占一个证书名额）**」。`updateFeatures` 同理；
    # `fetchProvisioningProfile` 可能在服务端生成新文件，也不重试超时。
    #
    # ⇒ 两侧都要钉：**读必须开**（否则限流时的慢响应直接失败），
    #   **写必须不开**（否则多占证书名额 / 重复写）。只钉一侧会绿着坏掉。
    for read_label in ('withSessionRecovery("读取 App ID 列表", retriesOnTimeout: true)',
                       'withSessionRecovery("读取证书列表", retriesOnTimeout: true)'):
        check(read_label in portal_source, "R33: 读操作必须允许重试超时：" + read_label)
    for write_label in ('withSessionRecovery("创建证书", retriesOnTimeout',
                        'withSessionRecovery("更新应用能力 \\(mappedBundleID)", retriesOnTimeout',
                        'withSessionRecovery("申请描述文件 \\(appID.bundleIdentifier)", retriesOnTimeout',
                        'withSessionRecovery("创建 App ID \\(mappedBundleID)", retriesOnTimeout',
                        'withSessionRecovery("分配 App Group \\(mappedBundleID)", retriesOnTimeout'):
        check(write_label not in portal_source,
              "R33: **写操作绝不允许重试超时**（会多占证书名额 / 重复写）：" + write_label)

    # R33b: 每个续签目标都必须真发 profile 请求；免费账号不能绕过本轮新鲜度校验。
    renewal_profiles = squash(section_or_empty(
        portal_source,
        "private func renewalProvisioningProfiles(",
        "private func fetchAppIDs("
    ))
    check("for prepared in preparedAppIDs" in renewal_profiles
          and "fetchProvisioningProfile(" in renewal_profiles
          and "profiles.append(profile)" in renewal_profiles,
          "R33b: 每个续签目标都必须单独向 Apple 请求描述文件，不能复用 profile 缓存")
    profile_request = squash(section_or_empty(
        portal_source,
        "private func requestProvisioningProfile(",
        "private func updateFeatures("
    ))
    check("deleteProvisioningProfile(" not in profile_request
          and "validateFreshProfile( candidate, requestedAfter: requestedAfter" in profile_request
          and "validateFreshProfile( retryBox.value, requestedAfter: requestedAfter" in profile_request
          and "return profile" not in profile_request,
          "R33b: 免费与付费 profile 都必须通过本轮新鲜度校验；旧响应拒绝后只能重新申请一次")
    profile_only_result = squash(section_or_empty(
        portal_source,
        "var materials: [ProfileOnlyProfileMaterial] = []",
        "let bindings = Dictionary(uniqueKeysWithValues: materials.map"
    ))
    check("validateProfileIsNewerThanPrevious(binding, previous: previousTarget" in profile_only_result,
          "R33b: profile-only 续签必须拒绝生成时间未晚于设备现有版本的描述文件")
    full_profile_validation = squash(section_or_empty(
        portal_source,
        "private func validateEmbeddedProfiles(",
        "private func signApp("
    ))
    profile_freshness_comparison = squash(section_or_empty(
        portal_source,
        "private func validateProfileIsNewerThanPrevious(",
        "private func signApp("
    ))
    profile_binding_source = load("Seal/Core/Signing/ProvisioningProfileBinding.swift")
    profile_binding_freshness = squash(section_or_empty(
        profile_binding_source,
        "func validateFreshness(",
        "static func validateEntitlements("
    ))
    check("previousTargets: app.signingTargets" in portal_source
          and "validateProfileIsNewerThanPrevious(binding, previous: previousTarget" in full_profile_validation
          and "creationDate > previousCreationDate" in profile_freshness_comparison
          and "binding.expirationDate <= previousExpiration" in profile_freshness_comparison
          and "minimumFreshProfileValidityDuration: TimeInterval = 7 * 24 * 3600" in portal_source
          and "expirationDate.timeIntervalSince(creationDate) < minimumValidityDuration" in profile_binding_freshness
          and "guard expirationDate > now" in profile_binding_freshness
          and 'code: "SEAL-PROFILE-315a"' in profile_freshness_comparison,
          "R33b: 续签须拒绝旧文件，并按秒核验有效期覆盖完整 7 天")

    # R34: 取证点 —— `fetchAppIDs` 是否回填 `features`（2026-09-18）。
    #
    # 这条诊断是「跳过冗余 `updateFeatures`」这个优化的**前置条件**。那个优化能砍掉
    # 一次抖音签名里**一半**的 Apple 请求（Phase 1 每个 bundle ID 一次 `updateFeatures`），
    # 而减少请求量正是「扩展多的 App 签不上」（Apple 限流）最直接的解法。
    #
    # 但不能盲改：`ALTAppID.features` 在本仓代码里**只被写入、从未被读取**，
    # 无法证明 `fetchAppIDs` 会填充它。若它恒为空，靠它跳过会**静默丢掉 entitlements**
    # （比现状更糟）⇒ 先取证。守卫钉住「诊断存在」且「排在 updateFeatures 之前」。
    check("App ID features 诊断：" in portal_source,
          "R34: 必须保留 `fetchAppIDs` 是否回填 `features` 的取证诊断 —— "
          "它是「跳过冗余 updateFeatures」这个减请求优化的前置条件，删了就只能盲改")
    check(0 <= portal_source.find("App ID features 诊断：")
          < portal_source.find('withSessionRecovery("更新应用能力'),
          "R34: 取证诊断必须排在 Phase 1 的 `updateFeatures` 之前（否则拿不到「复用前」的观测）")
    # ⚠️ 诊断必须**直接算出「能省多少次请求」**，而不只是「features 是不是空的」——
    # 后者不足以判断能否跳过 `updateFeatures`（前置条件是「远端 features 与本次要设置的
    # **完全一致**」，不一致时跳过会静默丢能力）。这是砍掉一半 Apple 请求的关键取证。
    # ⚠️ 2026-09-18：`desiredFeatureKeys` 的参数从 original 改为 mapped（applications 键错位
    # 修复，见 R24b）—— 修复前它恒返回空集，「能省 N 次」恒为 0，这条取证一直空转。
    check("能省 \\(skipCandidates) 次请求" in portal_source
          and "func desiredFeatureKeys(mapped: String) -> Set<String>" in portal_source,
          "R34: 取证诊断必须把「远端 features 与本次要设置一致」的**个数**算出来 —— "
          "只说「features 非空」判断不了能不能跳过 updateFeatures")
    desired_feature_keys = section_or_empty(
        portal_source,
        "func desiredFeatureKeys(mapped: String) -> Set<String> {",
        "var desiredKeysByMapped:",
    )
    check("guard let application = applications[mapped]," in desired_feature_keys
          and "let cachedEntitlements = cachedEntitlementsByBundleID[mapped] else { return [] }" in desired_feature_keys,
          "R34: desiredFeatureKeys 必须用 mapped ID 查 applications（original 恒 nil，取证空转）")
    # ⚠️ 还**必须报出值类型**：判据「键集相等 ⇒ 值也相等」只在**所有值都是布尔开关**时成立。
    # 若某个能力的值是列表（App Group / Associated Domains 之类），键集相等**不代表**值相等，
    # 跳过会**静默丢掉那个能力** ⇒ 那时这条优化就**不能做**。这是能否落地的最后一块判据。
    check("desiredFeatureTypeSummary" in portal_source
          and "本次要设置的能力与值类型" in portal_source,
          "R34: 取证诊断必须报出**值类型** —— 有列表值时「键集相等」不等于「值相等」，"
          "跳过会静默丢能力，那时这条优化不能做")

    # R35: 解压**之前**按「解压后」体积判空间（2026-09-18）。
    #
    # 原先只有签名服务里那道 `IPA × 4 + 200MB`，用的是**压缩**体积。它对抖音这种
    # 「压缩比 ≈1.9×」的包偏保守（780MB ⇒ 门槛 3.32GB，实测峰值 ≈3.0GB）；
    # 但**对高压缩比的包会严重低估** —— 例：100MB 压缩 → 1.5GB 解压，
    # 实际峰值 ≈ 100 + 1500 + 100 = 1700MB，而那道门槛只有 600MB
    # ⇒ 可能在**签名中途写满磁盘**，比「直接拒绝」更糟（工作区停在半成品状态）。
    #
    # 断言三件事：① 解压总量被**返回出来**并真的用于空间判断（原先只用于 8GB 上限）；
    # ② 检查排在 `unzipItem` **之前**；③ 有独立日志码便于事后归因。
    workspace_source = strip_comments(load("Seal/Infrastructure/Signing/SigningWorkspace.swift"))
    check("try validateFreeSpace(" in workspace_source
          and 'code: "SEAL-SIGN-406"' in workspace_source,
          "R35: 解压前必须按解压后体积判空间，并给出可归因的日志码")
    check("private func validate(_ entries: [Entry]) throws -> UInt64 {" in workspace_source,
          "R35: `validate` 必须把解压后总量**返回出去** —— 原先它只用于 8GB 安全上限，"
          "没参与空间判断，所以高压缩比的包会被低估")
    check(0 <= workspace_source.find("try validateFreeSpace(")
          < workspace_source.find("try fileManager.unzipItem("),
          "R35: 空间检查必须排在 `unzipItem` **之前** —— 排在后面就变成「解压到一半没空间」")
    # ⚠️ **前置**那道检查（签名服务里、排在所有检查最前面）也必须用准确值。
    # 退回「压缩体积 × 4」会两头出错，而它排在最前面 ⇒ **错的那一头会先拦住用户**：
    # 抖音 780MB × 4 = 3.32GB（实际 ≈3.0GB）⇒ 假警报；高压缩比的包则被低估。
    check("signingWorkspace.requiredTemporarySpace(" in portal_source
          and "ipaSize * 4" not in portal_source,
          "R35: 前置的磁盘检查必须用「解压后」体积的**准确值** —— `压缩体积 × 4` 会先拦住"
          "能签的机器（假警报），或低估高压缩比的包")
    # 公式**只许一份**（本仓「同一条规则两份实现」已踩过 6 次）。
    # ⚠️ 标记必须换成公式里**仍然唯一**的常量。2026-10-16 公式从
    #    `expanded + 2 × ipa + 200MB` 改成 `expanded + ipa + 300MB`
    #    —— 输出的那一份是**压缩**体积，按原包大小算两遍是高估，
    #    真机日志里「约需 3.2GB」对「实际 2.3GB」就是证据。
    #    旧的标记 `multipliedReportingOverflow(by: 2)` 随之消失 ⇒ 计数变 0 ⇒ 本守卫误报。
    #    **改公式时必须同步这里的标记。**
    check(workspace_source.count("static func requiredTemporarySpace(") == 1
          and workspace_source.count("expandedBytes.addingReportingOverflow(ipaBytes)") == 1
          and workspace_source.count("300 * 1024 * 1024") == 1
          and "multipliedReportingOverflow(by: 2)" not in workspace_source,
          "R35: 「需要多少临时空间」的公式只许有一份 —— 两处各写一遍迟早漂移")

    # R37: 判 Mach-O magic **之前不许整体读入文件**（2026-09-18，由一份第三方审计发现）。
    #
    # `rewriteExecutablePathReferences` 被 `normalizeRootFrameworksIntoFrameworksDirectory`
    # 对**全树每个文件**调用（app 根目录存在 `.framework` / `.dylib` 时才走进去；
    # **抖音正好满足** —— 3 个注入的 tweak dylib 放在 app 根）。
    # 原实现第一件事是 `Data(contentsOf:)` —— **整个文件读进内存之后**才判 magic
    # ⇒ 5053 个文件、合计 **1.46 GB** 的无谓磁盘读 + 同等量级的内存分配，
    # 其中非 Mach-O 的那绝大部分（图片 / 视频 / 字体 / `Assets.car`）**纯属浪费**。
    # 更麻烦的是**内存峰值**：单个几百 MB 的资源文件在 iOS 上有被 **jetsam 杀掉**的余地
    # —— 那会表现为「签名中途莫名失败」。
    check("guard let magicData = try? handle.read(upToCount: 4)" in workspace_source
          and 0 <= workspace_source.find("guard magic == 0xfeedfacf")
          < workspace_source.find("guard var data = try? Data(contentsOf: machOURL)"),
          "R37: 判 Mach-O magic 必须**先只读前 4 字节** —— 整体读入之后再判，会让全树遍历"
          "（5053 个文件 / 1.46 GB）把每个文件都读进内存，非 Mach-O 的那些纯属浪费，"
          "且有 jetsam 风险")

    # ⚠️ **R38 已移除**（2026-09-19）：签名器从 `Vendor/rork-sign` 换成了上游
    # `SideSign` + `CodeSignKit` ✓（用户死命令「一个代码不漏地抄」✓），
    # 而 `Seal/Infrastructure/Signing/RorkAppSigner.swift` **整个文件已删除** ✗
    # ⇒ 这条断言失去了对象 ✓。
    #
    # 🔴 **但它守的知识必须留档** ✗ —— `rork-sign` 的 `SigningCacheOptions` 是它**独有**的优化 ✓：
    # 按**内容寻址**缓存「已签名的 Mach-O」（key = 证书哈希 + entitlements 哈希 +
    # Mach-O 内容 + CD 哈希模式，**不含描述文件字节**）⇒ 续签同一个 App 时那 30 多个
    # Mach-O **全部命中** ⇒ 这正是主场景（7 天续签）省掉全部重签的杠杆 ✓。
    #
    # ⚠️ **上游 `SideSign` / `CodeSignKit` 没有签名缓存** ✗（已逐行核实 ✓）
    # ⇒ **Seal 现在每次续签都是全量重签** ✗，这直接加重了**大包**的 CPU 预算压力 ✗
    #（真机构建 147：签抖音时 90 秒 CPU / 166 秒，撞「180 秒内 50%」上限被系统杀掉 ✗）。
    # ⇒ 保留 `SigningCacheStats` 类型（恒为 `(0, 0)` ✓）**只是为了让调用方结构不变** ✓ ——
    # **它不是缓存，别再把它当缓存读** ✗。
    # ⇒ **真机回归时必须专门看**：抖音（780 MB + 8 扩展）重签耗时与 CPU 秒数 ✓。

    # R39: **每个阶段真正进入时必须落一行日志**（2026-09-18）—— 这是「分段耗时」的唯一来源。
    #
    # `SigningProgressBudget` 的 τ（每阶段时长）现在是**估的**，要靠真机日志里各阶段的
    # 时间戳差来校准；而此前 `updateSigningStage` **只改状态、一行都不落**
    # ⇒ 阶段切换在日志里没有任何时间戳 ⇒ 三条线（进度 τ 校准 / 大包耗时归因 / 请求量判据）
    # 都在等的**那份数据根本拿不到**。
    #
    # ⚠️ 且必须**只在真正的阶段切换时**记（`tick == .restart`）—— 同一阶段会被重复推送
    #（安装通道的 >1.0 哨兵 + 签名侧补发），不加闸门会刷屏（与「轮询型日志不许写」同一条理由）。
    apps_view_source = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))
    check("阶段进入：" in apps_view_source and 'code: "SEAL-STAGE-001"' in apps_view_source,
          "R39: 阶段进入必须落日志 —— 否则「每阶段耗时」拿不到，τ 只能永远靠估，"
          "三条线都在等的数据也就永远拿不到")

    # R40: **只有明确的凭据拒绝才能把账号标成需要验证**。
    # `102c` 是二义认证错误，`102e` 是设备环境握手失败；两者都不能被宽泛的 `102*`
    # 前缀规则误判为密码错误。`102d` 来自 Apple 明确的 incorrectCredentials。
    policy_source = strip_comments(load("Seal/Core/Accounts/AppleServiceFailurePolicy.swift"))
    credential_policy = policy_source.split("let explicitCredentialRejectionCodes: Set<String> = [", 1)
    if len(credential_policy) == 2:
        credential_policy = credential_policy[1].split("]", 1)[0]
    else:
        credential_policy = ""
    check(all(f'"{code}"' in credential_policy for code in (
              "SEAL-AUTH-102", "SEAL-AUTH-102a", "SEAL-AUTH-102b", "SEAL-AUTH-102d"))
          and '"SEAL-AUTH-102c"' not in credential_policy
          and '"SEAL-AUTH-102e"' not in credential_policy,
          "R40: 只有明确拒绝凭据的 102/102a/102b/102d 可以标记；102c/102e 必须保持账号可用")
    check('if explicitCredentialRejectionCodes.contains(code) { return .credentialsRejected }'
          in policy_source,
          "R40: 账号失效判定必须使用明确凭据拒绝码集合，不能按 102 前缀猜测")
    portal_signing_source = strip_comments(load(
        "Seal/Infrastructure/Signing/ApplePortalSigningService.swift"))
    handshake_start = portal_signing_source.find(
        "catch ALTAppleAPIError.authenticationHandshakeFailed")
    handshake_end = portal_signing_source.find(
        "catch let failure as ImportFailure", handshake_start)
    handshake_failure = (portal_signing_source[handshake_start:handshake_end]
                         if handshake_start >= 0 and handshake_end >= 0 else "")
    check('code: "SEAL-AUTH-102e"' in handshake_failure
          and "condition: .authenticationHandshakeRejected" in handshake_failure,
          "R40: 102e 必须保留设备环境握手语义，不能归类为凭据拒绝")
    # ⚠️ 闸门**必须是 `stage != currentStage`，不能是 `tick == .restart`**
    #（2026-09-19 真机踩到 ✗）：`InstallStageTimeline.tick` 只对 **`.installing`** 返回
    # `.restart`，其余阶段一律 `.clear` —— 它是「安装计时起点」的簿记，
    # **不是**「阶段是否切换」。拿它当闸门 ⇒ **只有 `installing` 会落日志** ✗✗
    #（真机实测：整份日志只有 1 条 `SEAL-STAGE-001`，正是 `installing` ✓ 印证）。
    check(0 <= apps_view_source.find("if stage != currentStage {")
          < apps_view_source.find("阶段进入："),
          "R39: 阶段日志的闸门必须是 `stage != currentStage`（真正的阶段切换）—— "
          "同一阶段会被重复推送需要闸门，但**不能用 `tick`**：它只对 `.installing` 返回 `.restart`，"
          "用它当闸门会导致只有 installing 落日志（真机实测只有 1 条）")
    # ⚠️ 日志还必须排在 `guard signingSession != nil` **之前**（2026-09-18 真机，构建 133）。
    # 批量续签走的是 `BatchRefreshSession`，`signingSession` 可能为空 ⇒ 原来那个 guard
    # 会让整段 return、**日志一条都不落** ⇒ 实测整份日志只有 **2 条** `SEAL-STAGE-001`
    #（而且都是 `installing`）✗。而「每阶段耗时」的样本**恰恰主要来自批量续签**
    #（用户最常用的入口）⇒ 日志必须与 session 状态**解耦**。
    check(0 <= apps_view_source.find("阶段进入：")
          < apps_view_source.find("guard signingSession != nil else { return }"),
          "R39: 阶段日志必须排在 `guard signingSession != nil` **之前** —— "
          "批量续签时 `signingSession` 可能为空，排在后面会导致整段 return、"
          "日志不落（真机实测只有 2 条）")

    # R66: **子流程的阶段必须透传，主体必须跟着信号走**（2026-09-24 构建 31 真机）。
    #
    # 现象：签名安装成功后桌面已经有图标，抽屉却一直停在「正在验证安装」。
    # 根因三段（每一段都有代码 + 日志实证）：
    # ① `SigningCoordinator` 在用户那个 App 装完之后，**仍在同一条会话里**跑证书轮换事务
    #    （本轮轮换了证书时），而该事务会重新签名安装**含 Seal 自己**在内的受影响应用
    #    ⇒ 同一条父会话里先后推进**两个不同 App** 的阶段；
    # ② 该事务调 `signAndInstall(..., progress: { _ in })` —— **空回调** ⇒
    #    子流程每一次阶段变化都被丢掉 ⇒ 抽屉停在**父会话的最后一个阶段**（`.verifying`，
    #    真机实测 56 秒，用户报告的那一刻正好落在区间里）；
    # ③ 回主屏的判据用的是**会话主体**（`signingSession?.app.isSeal`），而父会话主体是
    #    用户那个 App ⇒ 判据**恒假** ⇒ Seal 的自替换拿不到「该回主屏了」，installd
    #    一直等旧进程让位，直到 `waitForSelfReplacement` 的 **894 秒**上限才抛错。
    #
    # 这三段有个共同特征：改回旧写法**不编译失败、也不跑挂单测**，只在真机上卡住 ⇒
    # 只能由静态守卫钉住。阳性对照（同一次日志里的批量续签）是**正常的**：
    # `开始自替换安装` → `上传完成，1.2 秒后判断前台状态并回主屏` → `触发回主屏转场`。
    stage_update_source = strip_comments(load("Seal/Core/Signing/SigningStageUpdate.swift"))
    check("struct SigningStageUpdate: Sendable, Equatable" in stage_update_source
          and "let subject: SigningStageSubject" in stage_update_source,
          "R66: 阶段信号必须携带主体 —— 子流程推进的是**另一个** App 的阶段，"
          "调用方不能拿会话主体去猜（构建 31：Seal 自替换的回主屏永不触发）")
    check("self.isSeal = app.isSeal" in stage_update_source,
          "R66: 主体里的 `isSeal` 必须**取自被推进的那个 App** —— 写死成 false 等于把"
          "「谁需要回主屏」这个判据彻底废掉，而编译与单测都不会有任何反应")
    check("let appName: String" in stage_update_source,
          "R66: 主体必须带显示名 —— 阶段日志要说得出「这是谁的阶段」，"
          "否则真机上只能靠上下文猜（构建 31 的根因就是猜错了）")
    coordinator_source = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))
    rotation_body = section_or_empty(
        coordinator_source,
        "private func resignAppsAffectedByCertificateRotation(",
        # ⚠️ 结束锚点必须停在**紧跟其后的那个函数**上（2026-09-24 调整）：
        # 本轮在恢复函数与 `applySigningResult` 之间插入了 `pendingRotationRecovery`
        # 与 `failureWithRotationConsequence`。若仍以 `applySigningResult` 结尾，
        # `rotation_body` 会把这两个新函数一起吞进来 ⇒ 后面几条 `in rotation_body`
        # 的断言会在**错误的范围**里通过，约束力悄悄变弱（而检查全绿）。
        "private func pendingRotationRecovery("
    )
    check("progress: progress," in rotation_body,
          "R66: 证书轮换子流程必须把父会话的 `progress` **原样透传** —— 空回调会让抽屉"
          "停在父会话最后一个阶段（构建 31 实测：停在「正在验证安装」56 秒）")
    check("progress: { _ in }" not in rotation_body,
          "R66: 子流程里不允许出现空回调 —— 它不是「不需要」，是把状态层与 UI 层一起切断")
    check("broadcastsInstallStage: true" in rotation_body,
          "R66: 子流程必须补发 `.installing` —— 它只透传阶段、接不到安装通道的 Double 哨兵；"
          "少了它，受影响列表里的 Seal 永远等不到「该回主屏了」")
    # ⚠️ **空白不敏感**（2026-09-24 调整）：两个调用点被
    # `recoveredAffectedAppIDs.formUnion(...)` 包了一层 ⇒ 缩进整体 +4。
    # 钉死列数会把「加了跟踪、逻辑没变」判成违规，逼着下一个人去改守卫而不是改代码。
    check(re.search(r"includeSeal: false,\s*\n\s*progress: progress,", coordinator_source)
          and re.search(r"includeSeal: true,\s*\n\s*progress: progress,", coordinator_source),
          "R66: `resignAppsAffectedByCertificateRotation` 的**两个**调用点都要把 `progress` "
          "传进去（Seal 自己那条 `includeSeal: false`、用户 App 那条 `includeSeal: true`）"
          "—— 只接一处等于另一条链路照旧静默")
    install_artifact_body = section_or_empty(
        coordinator_source,
        "func installSignedArtifact(",
        "private func persistNewSigningMaterial("
    )
    check("broadcastsInstallStage: true" in install_artifact_body,
          "R66: 「重新安装已签名包」这条入口也必须补发 `.installing` —— Seal 从"
          "「已签名」档重装时同样需要回主屏，否则自替换会在 installd 阶段死等")
    check("(subject?.isSeal ?? signingSession?.app.isSeal) == true" in apps_view_source,
          "R66: 回主屏的判据必须用**信号自带的主体** —— 用会话主体判断时，"
          "证书轮换子流程里的 Seal 自替换会被当成用户那个 App（判据恒假）")
    check("signingSession?.app.isSeal == true {" not in apps_view_source,
          "R66: 不得留回「只用会话主体判断」的旧写法 —— 它在子流程里恒假")
    # 2026-10-24：两处回调新增 `detail` 子状态透传（续签进度子状态），主体仍必须跟着信号走；
    # 计数改为新形态，语义不变。
    check(apps_view_source.count("updateSigningStage(update.stage, subject: update.subject, detail: update.detail)") == 2,
          "R66: 两处进度回调（签名 / 重新安装已签名包）都必须把信号主体一起交给状态层；"
          "新增调用点时请同步这里")
    check("let enteredBy = subject?.appName ?? signingSession?.app.displayName ?? \"未知应用\""
          in apps_view_source,
          "R66: 阶段日志必须写出**信号主体**的名字 —— 构建 31 的根因就是"
          "「阶段属于谁」被搞错了，而当时的日志里看不出来")

    # R67: **撤销之后必须有人负责**（2026-09-24，构建 33 连续两轮真机）。
    #
    # 现象：真机日志里「自动续签 N 个受旧证书影响的已安装应用」连续两轮 **0 命中**。
    # 根因两条，都已代码 + 日志双证：
    #
    # ① `affected` 过滤器里有一条 `candidate.accountID == accountID`，它让
    #    「本机无私钥」（要**删过**账号，当时 `deleteAccount` 会 `keychain.delete`；
    #    0.1.52 起改为 detach 不真删 secret、重加同号可按登录 ID 接回，见 R144）与
    #    「accountID 相等」（要**没删过**）**互斥** ⇒ 恢复**永远不触发** ✗。
    #    而 `deleteAccount` 刻意保留应用的旧绑定、重新添加时又建**新 UUID** ⇒
    #    「删账号重加」这个看起来最自然的复现配方**必然无效**（本轮为此白跑一轮真机）。
    #    判据其实只需要证书序列号 —— 它全局唯一。
    #
    # ② 两处恢复调用点都在**成功路径**上，而 `certificateRotationState` 是**局部量**
    #    ⇒ 一旦后面失败，撤销的后果**没人负责**：用户只看到「安装失败」，
    #    不知道别的 App 已经被撤销的证书废掉、已经打不开了
    #    （构建 33 第一轮：`17:04:28` 撤销 → `17:04:32` 外层失败，日志里对此一字未提）。
    #
    # 另有两条是同一轮日志暴露的**观测性缺口** —— 不写日志 ⇒ 排障时手上只有日志，
    # 日志里却没有结论：
    # ③ 批量续签**逐项失败**只推 UI 事件、不落日志（逐项成功早就有 `SEAL-RENEW-020`）；
    # ④ `dump` 失败不报尝试次数（`dumpAttempts` 只在成功路径赋值）⇒
    #    「一次都没重试」与「重试 3 次仍失败」在日志上长得一模一样。
    #
    # 这些改动**都不编译失败、也不跑挂别的单测**，只在真机上静默失效 ⇒ 只能静态钉住。
    affected_body = section_or_empty(
        coordinator_source,
        "static func appsAffectedByCertificateRotation(",
        "private func resignAppsAffectedByCertificateRotation("
    )
    check("candidate.accountID == accountID" not in affected_body
          and "let revoked = Set(revokedSerials.map {" in affected_body,
          "R67: 受影响应用的判据**不得**再按 `accountID` 过滤 —— 证书序列号本身就唯一，"
          "而「删过账号」与「accountID 相等」互斥，会让恢复永远不触发（构建 33 两轮实证）")
    # ⚠️ 必须用 `count == 2` 而不是 `in`：`formUnion(` 在两个调用点各出现一次，
    # 写 `in` 会让「其中一个调用点不再接收结果」这个退化**照样通过**
    #（本轮实测漏网一次 —— 变异只替换第一处，第二处还在）。
    check(coordinator_source.count("recoveredAffectedAppIDs.formUnion(") == 2
          and "private func pendingRotationRecovery(" in coordinator_source,
          "R67: 恢复子流程必须回传**真正恢复成功的** appID，并由一个共用函数算出「谁还没恢复」"
          "—— 三条出口各写一遍必然漂移成「修了一条、漏了另外两条」")
    cancellation_body = section_or_empty(
        coordinator_source,
        "} catch is CancellationError {",
        "} catch let failure as ImportFailure {",
    )
    check('code: "SEAL-CERT-240"' in cancellation_body,
          "R67: 撤销后取消签名必须留痕（SEAL-CERT-240）")
    # ⚠️ 必须限定在**这一个函数**里查：`code: failure.code` 在全文件有 3 处
    #（另两处是诊断附加逻辑），用全文件的 `in` 会让「这里把 code 换掉」这个退化漏网
    #（本轮实测漏网一次）。
    consequence_body = section_or_empty(
        coordinator_source,
        "private func failureWithRotationConsequence(",
        "private func applySigningResult("
    )
    check('code: "SEAL-CERT-240"' in consequence_body
          and "recovery: failure.recovery," in consequence_body
          and "code: failure.code" in consequence_body,
          "R67: 追加后果时必须**保留原 code / recovery** —— `InstallFailureActionPolicy` "
          "按 code 决定按钮动作，换码会把「重试」换成别的动作")
    # ③ 批量续签逐项失败留痕（与逐项成功的 `SEAL-RENEW-020` 对称）。
    check("SEAL-RENEW-030" in renewal_source
          and 'code: "SEAL-RENEW-020"' in renewal_source,
          "R67: 批量续签的**逐项失败**必须写日志（原来只推 UI 事件 ⇒ 真机上"
          "「共 3，成功 1，失败 2」之后什么都没有，查不出失败的是谁、为什么）；"
          "逐项成功的 `SEAL-RENEW-020` 必须同时留着 —— 失败侧是对称补的，不是拿它换的")
    # ④ dump 失败必须报出真实尝试次数。
    check("struct DumpProfilesFailure" in cleaner_source
          and "throw DumpProfilesFailure(attempts: attempt, underlying: error)" in cleaner_source
          and "summary.dumpAttempts = dumpFailure.attempts" in cleaner_source,
          "R67: `dumpProfiles` 重试耗尽时必须把**真实尝试次数**带回调用方、并写进摘要 —— "
          "原来只有成功路径赋 `dumpAttempts`，失败时恒为 1，"
          "「重试 3 次仍失败」和「一次都没试」在日志上分不开")
    # ⑤ 安装后验证的「无法验证」必须是独立结论。
    verify_body = section_or_empty(
        install_source,
        "func verifyInstalled(bundleID: String) async throws {",
        "private func probeInstalled("
    )
    check("Minimuxer.lookupApp" not in verify_body
          and "Install.resetProvider()" not in verify_body,
          "R67: 安装后验证里不得再出现折叠 `nil` 的 `lookupApp`（会把「查询失败」读成「没装」），"
          "也不得再调 `Install.resetProvider()` —— 它清不掉 Rust 的 RSD 会话缓存，"
          "真正的杠杆是 `Minimuxer.reset()`，而那会拆掉可能仍在服务的连接")
    check("Bundle.main.bundleIdentifier" in verify_body
          and "verificationFailure(bundleID: bundleID, positiveControl: positiveControl)" in verify_body,
          "R67: 8 轮都没查到时必须做**阳性对照**（拿 Seal 自己问）—— 没有对照，"
          "「通道不可信」会被写成「没装上」，用户去重装一个其实已经装好的 App")
    check("SEAL-INSTALL-707b" in install_source
          and "SEAL-INSTALL-707b"
              in strip_comments(load("Seal/Core/Installation/InstallChannelDiagnostic.swift")),
          "R67: 「无法验证」必须是独立错误码（`707b`）并落进 `acknowledgeCodes` —— "
          "与「确实没装上」（`707a`）折叠成一个码，下一步动作就没法区分（修通道 vs 重装）")

    # R08: 日志导出的表头必须自带**构建标识**（2026-09-17 的取证教训）。
    #
    # `CURRENT_PROJECT_VERSION` 由共享构建号读取器使用 CI 的 `GITHUB_RUN_NUMBER`
    #（工作流也会映射到 `SEAL_BUILD_NUMBER`），可定位本次 CI 构建。没有这一行时，
    # 「这份日志来自哪个构建」只能靠**比对日志文案的措辞**去反推 ——
    # 2026-09-17 实际踩到：一份日志的文案与当前源码不一致，顺着它去比对历史提交，
    # 才发现那份日志来自比修复更早的构建，整轮分析的前提都不成立。
    formatter_source = strip_comments(load("Seal/Core/Diagnostics/SealLogEntry.swift"))
    check("static var currentBuildLabel: String" in formatter_source
          and 'CFBundleShortVersionString' in formatter_source
          and 'CFBundleVersion' in formatter_source,
          "R08: the log header must identify the build it came from")
    check('"构建 \\(buildLabel)' in formatter_source,
          "R08: the build label must actually be rendered into the export header")
    # 真实导出路径必须**显式**透传：靠默认参数虽然也能工作，但这条依赖
    # 「日志能不能定版」，要能被源码断言看见 —— 删掉它守卫就该红。
    store_source = squash(strip_comments(load("Seal/Infrastructure/Diagnostics/SealLogStore.swift")))
    check("buildLabel: SealLogTextFormatter.currentBuildLabel" in store_source,
          "R08: the store must pass the build label through — otherwise exports silently lose it")
    # 源码断言只能证明「渲染逻辑在」，证明不了导出文本里真有这一行。
    formatter_tests = load("SealTests/Diagnostics/SealLogTextFormatterTests.swift")
    check("func storeExportIncludesBuildLabel()" in formatter_tests
          and "func buildLabelComesBeforeEntries()" in formatter_tests,
          "R08: the build label in the export needs a real unit test")

    # R09: 构造器实参顺序必须与声明顺序一致（2026-09-16 被 CI 拦下一次）。
    # 本机（Windows）没有 Swift 工具链，而 `build-package` **不编译测试 target** ——
    # 所以测试里 `AppRecord(...)` 的参数顺序写错会顺利通过 build-package，
    # 只在 `swift-regression` 红（exit 65），一轮 CI 白等 13 分钟。
    # 实际报错：error: argument 'ipaRelativePath' must precede argument 'signedArtifactStatus'
    def declared_argument_labels(path, marker):
        """从 `marker` 之后的第一个 `(` 解析出参数标签序列（marker 必须包含到 `(`）。"""
        source = strip_comments(load(path))
        at = source.find(marker)
        if at == -1:
            return []
        open_at = source.index("(", at + len(marker) - 1)
        close_at = match_paren(source, open_at)
        if close_at == -1:
            return []
        return argument_labels(source[open_at + 1:close_at])

    def call_order_errors(declared_labels, call_pattern, skip_paths=()):
        """校验 Seal/ 与 SealTests/ 下每个调用点的实参标签顺序与声明一致。

        返回 (错误列表, 实际扫到的调用点数)。**调用点数必须一并返回并断言下限**：
        本轮第一版把正则写成 `(?<![A-Za-z0-9_.])signAndInstall\\(`，而真实调用点全是
        `coordinator.signAndInstall(` —— 前一个字符是 `.`，被反向断言全部排除，
        于是「零调用点 ⇒ 零错误 ⇒ 检查通过」。守卫全绿但完全没在守卫任何东西，
        正是这个脚本注释里反复警告的「绿着坏掉」。
        """
        errors = []
        scanned = 0
        if not declared_labels:
            return errors, scanned
        for source_path in swift_sources():
            relative = source_path.relative_to(ROOT).as_posix()
            if relative in skip_paths:
                continue
            source = strip_cached(relative)
            for match in re.finditer(call_pattern, source):
                # 声明本身（`func name(`）不是调用点；否则会把参数默认值当成实参。
                if source[max(0, match.start() - 5):match.start()] == "func ":
                    continue
                call_open = match.end() - 1
                call_close = match_paren(source, call_open)
                if call_close == -1:
                    continue
                labels = argument_labels(source[call_open + 1:call_close])
                if not labels:
                    continue
                scanned += 1
                indices = [
                    declared_labels.index(label)
                    for label in labels
                    if label in declared_labels
                ]
                if len(indices) != len(labels) or indices != sorted(indices):
                    errors.append(relative + " -> " + ", ".join(labels))
        return errors, scanned

    # 同一类坑在 2026-09-16 一天内咬了两次：AppRecord（测试里）与 signAndInstall（本轮自己
    # 给批量续签加 onInstallProgress 时，把它写到了 broadcastsInstallStage 之后）。
    # 这类函数的特点：参数多、绝大多数带默认值、调用点几乎全是「省略中间几个」，
    # 于是把靠后的标签写到前面去看起来毫无违和感 —— 但 Swift 要求实参标签顺序与声明
    # 一致，直接 exit 65。校验的代价是几行 Python，收益是省掉一轮 13 分钟的 CI。
    # 每项：(名字, 声明文件, 声明锚点, 声明标签数下限, 调用点正则, 跳过文件, 调用点数下限)
    order_targets = (
        ("AppRecord", "Seal/Core/Apps/AppRecord.swift", "    init(", 30,
         r"(?<![A-Za-z0-9_.])AppRecord\(", ("Seal/Core/Apps/AppRecord.swift",), 10),
        ("signAndInstall", "Seal/Core/Signing/SigningCoordinator.swift",
         "func signAndInstall(", 10, r"(?<![A-Za-z0-9_])signAndInstall\(", (), 2),
        ("installSignedIPA", "Seal/Core/Signing/SigningCoordinator.swift",
         "private func installSignedIPA(", 7, r"(?<![A-Za-z0-9_])installSignedIPA\(", (), 2),
        ("installCachedSignedIPAIfPossible", "Seal/Core/Signing/SigningCoordinator.swift",
         "private func installCachedSignedIPAIfPossible(", 8,
         r"(?<![A-Za-z0-9_])installCachedSignedIPAIfPossible\(", (), 1),
    )
    for name, path, marker, min_declared, pattern, skips, min_sites in order_targets:
        declared_labels = declared_argument_labels(path, marker)
        check(len(declared_labels) >= min_declared,
              "R09: " + name + " must stay parseable by the guard")
        errors, sites = call_order_errors(declared_labels, pattern, skip_paths=skips)
        # 调用点数下限是防「绿着坏掉」的：正则写歪会扫到 0 个调用点，
        # 而 0 个调用点必然 0 个错误 —— 检查通过但什么都没守住（本轮实际踩到）。
        check(sites >= min_sites,
              "R09: " + name + " call sites must stay discoverable by the guard (found "
              + str(sites) + ")")
        check(not errors,
              "R09: " + name + " call-site labels must follow the declaration order ("
              + " | ".join(errors) + ")")

    # R10: 安装阶段必须「看得见、退得出」（2026-09-16 真机反馈）。
    # 现象一：单签停在 93%（= `.installing`，见 SigningProgressView.overallProgress）。
    # 现象二：批量续签抽屉停在「传输中」。
    # 两者是同一件事：上传完成（安装通道的 >1.0 哨兵）之后 installd 才真正开始安装，
    # 而安装期间**没有任何进度回报**；同时 UI 既没有说明也没有退出通道 ——
    # 抽屉在运行中隐藏了整个 footer 并禁用了下滑关闭，用户被关在一个静止弹窗里，
    # 感受就是「怎么都没反应」。
    #
    # 这些约束有个共同特征：改回旧写法**不会编译失败、也不会跑挂单测**，
    # 只会让真机重新「卡住」。所以必须由静态守卫钉住。
    bridge_source = load("Seal/Core/Signing/InstallStageBridge.swift")
    # 1.0 是「上传到 100%」，不是「开始安装」：用 >= 会让 UI 在设备还没动手时谎报安装中。
    check("uploadProgress > uploadCompletionSentinel" in bridge_source,
          "R10: 1.0 means 'upload finished', not 'installing' — the sentinel must be exclusive")
    install_signed_body = section(
        load("Seal/Core/Signing/SigningCoordinator.swift"),
        "private func installSignedIPA(",
        "private func bridgedInstallProgress("
    )
    # 两个安装分支必须对称地走同一个包装：Seal 自替换漏了会丢掉「回主页」信号，
    # 普通安装漏了则从上传完成到装完整段停在「传输中」。
    check(install_signed_body.count("bridgedInstallProgress(") >= 2,
          "R10: both install branches must bridge the upload sentinel (batch callbacks see stages only)")
    check("isSelfReplacement: false" in install_signed_body
          and "bridgedInstallProgress(" in install_signed_body.split("isSelfReplacement: false", 1)[1],
          "R10: the ordinary-app install path is the one that used to stall on '传输中'")
    bridge_helper = section(
        load("Seal/Core/Signing/SigningCoordinator.swift"),
        "private func bridgedInstallProgress(",
        "private func installDiagnosticsAppended("
    )
    check("InstallStageBridge.shouldEmitInstalling(" in bridge_helper
          and "await progress(SigningStageUpdate(stage: .installing, subject: subject))" in bridge_helper,
          "R10: the bridge must actually emit .installing, not just forward the percentage")
    renewal_process = section(
        load("Seal/Core/Renewal/RenewalCoordinator.swift"),
        "private func process(",
        "static let requiresActionCode"
    )
    check("broadcastsInstallStage: true" in renewal_process,
          "R10: batch renewal must ask for the install-stage broadcast")
    check("onInstallProgress: { installProgress in" in renewal_process,
          "R10: batch renewal must subscribe to the upload percentage")
    check(".appInstallProgress(" in renewal_process,
          "R10: batch renewal must forward the real upload percentage to the drawer")
    batch_view = strip_comments(load("Seal/Features/Apps/BatchRefreshView.swift"))
    check("InstallWaitNote(startedAt:" in batch_view,
          "R10: the batch drawer must explain the install wait instead of standing still")
    check("currentInstallProgress" in batch_view,
          "R10: the batch drawer must show the real upload percentage")
    check("cancelBatchRefresh()" in batch_view,
          "R10: a running batch must expose a cancel path")
    progress_view = strip_comments(load("Seal/Features/Apps/SigningProgressView.swift"))
    check("InstallWaitNote(startedAt: session?.installStartedAt)" in progress_view,
          "R10: the single-signing sheet must explain the 93% install wait")
    check("cancelSigning()" in progress_view,
          "R10: a running signing session must expose a cancel path")
    # 运行中隐藏 footer + 禁用下滑关闭 = 弹窗内没有任何操作，用户被锁死。
    check("showsFooter: !isRunning" not in batch_view
          and "showsFooter: !isRunning" not in progress_view,
          "R10: hiding the footer while running removes the only way out of a stuck run")
    # Seal 自续签的「回主页」是 93% 的唯一出口：iOS 只有在旧进程让出前台后才完成替换。
    progress_raw = load("Seal/Features/Apps/SigningProgressView.swift")
    # 前台状态 → 动作的映射必须留在**纯函数**里：这段判断原先直接读
    # `UIApplication.shared.applicationState` 并就地 return，没有任何测试覆盖，
    # 而它的 `.inactive` 分支正是「Seal 自续签永久停在 93%」的根因（2026-09-16 真机反馈）。
    check("enum ReturnHomeStep" in progress_raw
          and "static func step(for state: UIApplication.State) -> ReturnHomeStep" in progress_raw,
          "R10: the foreground-state decision must stay a testable pure function")
    step_body = squash(strip_comments(section(
        progress_raw,
        "static func step(for state: UIApplication.State) -> ReturnHomeStep",
        "@MainActor"
    )))
    # `.inactive` 是瞬时失焦（控制中心/通知横幅/来电/App 切换器预览/系统弹窗），进程仍在前台。
    # 旧实现把它当成「用户已离开」直接 return，连 exit(0) 兜底一起跳过 ——
    # iOS 永远等不到旧进程让出前台，界面永久停在 93%（2026-09-16 真机反馈）。
    check("case .inactive: return .waitForForeground" in step_body,
          "R10: .inactive is a transient blur — returning early strands the install at 93%")
    check("case .background: return .standDown" in step_body,
          "R10: only a real background transition means the user left")
    check("@unknown default: return .waitForForeground" in step_body,
          "R10: an unknown foreground state must wait, not give up")
    return_home = squash(strip_comments(section(
        progress_raw,
        "static func returnToHomeAfterSealUpload(logStore: SealLogStore? = nil)",
        "private static func triggerHomeTransition"
    )))
    # 结构还在不等于还在用：等待循环必须真的走 step()/poll()，否则守卫守的是没人调的函数。
    #
    # 局部变量刻意叫 `currentStep`：写成 `let step = step(for:)` 会让右侧解析到尚未
    # 初始化的局部变量，直接编译失败（`use of local variable 'step' before its declaration`）。
    check("let currentStep = step(for: app.applicationState)" in return_home
          and "poll(" in return_home,
          "R10: the wait loop must route through the tested step/poll functions")
    check('await log(logStore, "Seal 自替换：当前为瞬时失焦，等待回到前台")' in return_home
          and "try? await Task.sleep(nanoseconds: inactiveRetryNanoseconds)" in return_home,
          "R10: .inactive must actually be waited out, not merely skipped")
    # `.standDown`（用户切走了）**绝不能再「立即放弃」** —— 这是 2026-09-16 真机
    # 「续签卡在 93%」的直接原因。
    #
    # 旧实现的语义是「用户已切走了，进程已让出前台，iOS 会自己完成替换 ⇒ 返回 false、
    # 不强杀进程」。这个前提对**覆盖安装运行中的自己**不成立：iOS 需要旧进程**终止**，
    # 而后台进程不会自己终止（自续签还主动开了后台保活）。两份真机日志
    #（`Seal-log(7).txt` / `Seal-log(8).txt`）里，两次自续签都停在 93%，而进程
    # **既不转场也不退出**、照常写后台日志 —— 若 suspend 生效进程会被冻结、若 exit(0)
    # 执行进程会终止，两者都没发生，只剩「这条分支把动作丢掉了」一种解释。
    #
    # 现在断言的是**语义**：这个分支既要「等」（guard outcome == .wait + 真的 sleep），
    # 又必须在超时后 `return` 出去走 `exit(0)` 兜底。用 `section()` 切分支，不拼整句文案 ——
    # 分支里插一条日志就会让拼接式断言失效，而那种失败看着像「语义坏了」。
    #
    # ⚠️ 刻意**不**断言 `"exit(0)" in stand_down`：这段的日志文案里正好含「强制 exit(0)」
    # 字样，那是文本巧合，不是控制流。删掉真正的 `return` 时它照样通过（绿着坏掉）。
    stand_down = section(return_home, "case .standDown:", "case .waitForForeground:")
    check("guard outcome == .wait else" in stand_down
          and "return }" in stand_down
          and "try? await Task.sleep(nanoseconds: backgroundPollNanoseconds)" in stand_down,
          "R10: .standDown must wait for the user to come back, then force exit — "
          "giving up here strands the install at 93%")
    check("exit(0)" in return_home,
          "R10: the exit fallback must stay reachable on every path")
    # 轮询预算本身必须是**有界**的：无限等只是另一种形式的永久卡住。
    # `poll` 是纯函数（有单测），这里守它的形状，防止有人把某个分支改成永远 `.wait`。
    poll_body = squash(strip_comments(section(
        progress_raw,
        "static func poll(",
        "static func returnToHomeAfterSealUpload"
    )))
    check("case .triggerTransition: return .act" in poll_body,
          "R10: an active foreground must trigger the transition immediately")
    check("case .waitForForeground: return rounds < inactiveRetryLimit ? .wait : .act" in poll_body,
          "R10: the transient-blur wait must be bounded by rounds")
    check("case .standDown: return waited < backgroundWaitSeconds ? .wait : .act" in poll_body,
          "R10: the background wait must be bounded — waiting forever is another kind of freeze")
    # 预算值也要钉住：改成 0 会让转场来不及触发，改成极大等于「永远等」。
    check("private static let backgroundWaitSeconds: TimeInterval = 8" in progress_raw,
          "R10: the background wait budget must stay a concrete, small value")
    # 单测必须真的覆盖这些边界 —— 否则「测试被删空」后守卫仍然全绿。
    background_tests = load("SealTests/Apps/SelfInstallAutoBackgroundTests.swift")
    check("SelfInstallAutoBackground.poll(for: .standDown, waited: 0, rounds: 0) == .wait"
          in background_tests
          and "func everyStateEventuallyActs()" in background_tests,
          "R10: the poll boundaries must stay covered by unit tests")
    # 「回主屏」这条链路必须留下日志，而且**挂起前那条必须先落盘**。
    #
    # 2026-09-16 真机：自替换卡在 93% 时这条链路一行日志都没有，于是「转场到底有没有
    # 触发、是在 installation_proxy 返回之前还是之后触发」只能靠猜。加日志是为了让它
    # **可观测**：`安装 开始自替换安装：…` → 心跳 → `Seal 自替换：触发回主屏转场（suspend）`
    # → `安装 自替换安装调用已返回：…`。
    #
    # `suspend` 一旦生效进程即被冻结，所以「触发转场」这条**必须写在 `triggerHomeTransition`
    # 之前**，且每条都 `flush()`：顺序反了、或只 append 不 flush，下次真机排查又会退回
    # 「一片空白」—— 那正是这条缺陷最难查的地方。
    check("await store.append(category: .installation" in progress_raw
          and "await store.flush()" in progress_raw,
          "R10: the return-home path must log — silence is why the freeze was undiagnosable")
    # 断言「顺序」而不是「文案」：日志措辞可以改，但必须先落盘再挂起。
    transition_branch = section(return_home, "case .triggerTransition:", "case .standDown:")
    check("await log(logStore," in transition_branch
          and transition_branch.index("await log(logStore,")
          < transition_branch.index("triggerHomeTransition(app)"),
          "R10: the suspend log must be flushed before the process is frozen")
    # 「回主页」的触发点必须在**状态层**，不能挂在界面上。
    # 抽屉现在有「取消」按钮（软取消：立即关界面，已下发的安装由 installd 跑完），
    # 用户一旦在 Seal 安装期间点取消，SigningProgressView 就没了 ——
    # 挂在它 `.onChange` 上的触发点收不到后续阶段推进，「回主页」永远不会发生，
    # Seal 的替换**静默失败**（旧版本继续跑，用户以为更新没生效）。
    # 批量续签那条链路本来就在状态层触发（见 consumeBatchEvent），单签与它对齐。
    #
    # 🔴 判据必须看**信号携带的主体**（根因见上面 R66）：证书轮换子流程会在**同一条父会话**里
    # 推进**另一个** App（Seal 自己）的阶段，此时 `signingSession?.app` 仍是触发本次签名的
    # 那个用户 App（构建 31 实测是 LiveContainer）⇒ 老写法 `signingSession?.app.isSeal == true`
    # 恒假 ⇒ 单签链路的「回主屏」永不触发 ⇒ Seal 自替换的 installd 等不到旧进程让位，
    # 抽屉停在 `.verifying`（「正在验证安装」）直到 894 秒上限。
    apps_view = squash(strip_comments(load("Seal/Features/Apps/AppsViewModel.swift")))
    check("if stage == .installing, tick == .restart, "
          "(subject?.isSeal ?? signingSession?.app.isSeal) == true {"
          in apps_view,
          "R10: single signing must trigger the return-home from the state layer, once")
    # 三条链路都必须把**真实的**日志出口交下去：
    # 只声明依赖、调用点传 nil，等于这条链路重新变回静默（下次真机又查不出卡在哪）。
    #
    # ⚠️ 2026-09-26 由 2 处变 3 处（见 R86）：`updateSigningStage` 里按阶段主体分叉之后，
    # 「会话主体」与「证书轮换子流程里的 Seal」各有一条调用 ——
    # 子流程那条**必须留着**：它的判据是「Seal 被覆盖安装」，与父会话是谁无关
    #（构建 31 真机就是因为拿会话主体去判，子流程里恒假 ⇒ installd 一直等旧进程让位）。
    check(apps_view.count(
              "SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: logStore)") == 3,
          "R10: both signing paths must trigger the return-home with a real log outlet")
    # 批量链路的「回主页」也必须带 `.restart` 闸门。`.installing` 会被重复推送
    #（安装通道的 >1.0 哨兵 + 签名侧补发），不设闸门就会排出多个任务 ——
    # 这种重复本身是良性的（第一个任务转场后进程被挂起，后续任务不执行），但**每个任务
    # 都会写一遍「上传完成 / 触发转场」日志**，把真机排查最关键的那段时序信息淹没。
    # 单签那条链路本来就有这个闸门，这里与它对齐。
    check("if stage == .installing, tick == .restart {" in apps_view,
          "R10: a repeated .installing push must not spawn a second return-home")
    # 界面自己再触发一次 = 双重「回主页」（两个系统转场 + 两个 exit(0) 兜底）。
    check("SelfInstallAutoBackground.returnToHomeAfterSealUpload" not in progress_view,
          "R10: the view must not trigger the return-home — it can be dismissed mid-install")
    # 源码断言守的是「形状」，单测守的是「行为」。`.inactive` 这条分支必须真的有单测 ——
    # 否则重构可以改掉它的返回值而守卫只看见「函数还在」（本轮把这段抽成纯函数就是为了它）。
    auto_bg_tests = load("SealTests/Apps/SelfInstallAutoBackgroundTests.swift")
    check("SelfInstallAutoBackground.step(for: .inactive) == .waitForForeground" in auto_bg_tests,
          "R10: the .inactive branch needs a real unit test, not only a source assertion")

    # R10: 安装阶段的计时起点规则（单签 / 批量）只能有一份。
    # 两处各抄一遍的漂移不会编译失败、不会跑挂单测，只会让其中一条链路的
    # 「已等待 m:ss」变成假象（永远 0:00，或带上上一项的等待时间）。
    timeline_source = strip_comments(load("Seal/Core/Signing/InstallStageTimeline.swift"))
    check("currentStage == .installing ? .keep : .restart" in timeline_source,
          "R10: repeated .installing pushes must not reset the install clock")
    for timeline_user in ("Seal/Features/Apps/AppsViewModel.swift",
                          "Seal/Core/Renewal/BatchRefreshSession.swift"):
        check("InstallStageTimeline.tick(" in strip_comments(load(timeline_user)),
              "R10: " + timeline_user + " must use the shared install-start rule")
    timeline_tests = load("SealTests/Signing/InstallStageTimelineTests.swift")
    check("InstallStageTimeline.tick(entering: .installing, currentStage: .installing) == .keep"
          in timeline_tests,
          "R10: the shared install-start rule needs a real unit test")

    # R10: 自替换安装（Seal 覆盖运行中的自己）不能「永久停在 93%」。
    #
    # 2026-09-16 真机日志给出的对照（Seal-log(7)）：
    #   16:59:06 开始安装 LiveContainer → 16:59:13「签名并安装成功」   = 7 秒
    #   16:53:57 签名产物核验通过（Seal 自替换）→ 93 秒后仍无任何安装结论，
    #            进程还活着、还在打其它后台日志，Seal 也从未被替换
    # 而旧实现的这段是裸的 `try await installation.value`：没有超时、没有日志，
    # 所以卡住时既不会结束、也查不出卡在哪。
    #
    # 这些约束改回旧写法**不会编译失败、也不会跑挂单测**，只会让真机重新永久卡住。
    #
    # 1) 自替换的等待必须带超时，且超时**只停止等待、绝不取消**底层同步 FFI：
    #    `offThread` 的默认 `cancelsWorkOnTimeout: true` 会把取消传给 Rust 侧，
    #    可能撤销已下发的 installation_proxy 命令 —— 把「可能还在装」变成「确定装不上」。
    self_replace = strip_comments(load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift"))
    self_replace_wait = section_or_empty(
        self_replace,
        "private func waitForSelfReplacement(",
        "    func pushIpa(ipaData:",
    )
    check("cancelsWorkOnTimeout: false" in self_replace_wait,
          "R10: the self-replacement wait must stop waiting without cancelling the FFI")
    # 2) 等待只允许有一处：在别处再裸等一遍 `installation.value` 等于重新引入无超时等待。
    check(self_replace.count("try await installation.value") == 1,
          "R10: installation.value may only be awaited inside the watchdog")
    check(self_replace.count("Task.detached(priority: .userInitiated)") == 1,
          "R10: the install task must be created in exactly one place (the watchdog)")
    check("try await BlockingCall.run(start).get()" in self_replace,
          "R10: self-replacement FFI must use the dedicated device stack")
    check(self_replace.count("runSelfReplacementInstall(") == 3,
          "R10: both self-replacement branches must go through the guarded install")
    # 3) 自替换必须单飞：真机日志里 91 秒内提交了两笔，而第一笔从未返回。
    check("guard selfReplacementGate.acquire() else {" in self_replace,
          "R10: a second concurrent self-replacement install must be refused")
    check("selfReplacementGate.release(timedOut: Self.mustKeepSelfReplacementGateLocked(error))"
          in self_replace,
          "R10: a timeout must keep the self-replacement gate closed (the FFI is still running)")
    # 3b) **取消与超时同义**（2026-09-28）。父任务被取消时
    #     `HardTimeout.RaceState.cancelByParent` 抛 `CancellationError`，它只代表
    #     「上层不再等待」：承载安装的是 `Task.detached`（**不继承**父任务的取消），
    #     `Minimuxer.stageAndInstall` 又是同步 FFI ⇒ 底下那笔安装很可能仍在跑。
    #     旧写法只判超时 ⇒ 用户一取消就解锁闸门，下一笔安装立刻在同一个 Bundle ID 上
    #     并发提交（R05 / R10 要防的「第二次安装」）。
    check("static func mustKeepSelfReplacementGateLocked(_ error: Error) -> Bool" in self_replace
          and "isTimeoutInstallError(error) || error is CancellationError" in self_replace,
          "R10: a cancellation must keep the self-replacement gate closed too ✗ —— "
          "取消不是「安装已经结束」：`Task.detached` 不继承取消、同步 FFI 取消不掉，"
          "解锁就等于放行第二笔并发安装（`ApplicationVerificationFailed` / 白图标 / "
          "装到一半的应用）")
    check("func cancellationKeepsTheSelfReplacementGateClosed()"
          in load("SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift"),
          "R10: 'a cancellation must keep the gate closed' needs a real unit test")
    # 4) 安装链路必须留下日志：卡住时「一片空白」本身就是最大的障碍。
    check("logStore: SealLogStore?" in self_replace
          and "await logStore.append(" in self_replace,
          "R10: the install path must log — silence is why the freeze was undiagnosable")
    check('await log("开始自替换安装：' in self_replace
          and 'await log("自替换安装调用已返回：' in self_replace,
          "R10: a self-replacement install must log both start and return")
    # 心跳必须是**共用实现**，两条路径都走它。
    # 2026-09-17 真机（构建 97）：普通安装卡了 9 分多钟，日志里从「开始安装」到
    # 用户导出日志**一行都没有** —— 因为当时心跳只加在自替换这条路径上，
    # 而这条断言也只钉住了那条路径，所以它一直是绿的（R14 补上了双路径）。
    check("private func beginInstallHeartbeat(" in self_replace
          and 'beginInstallHeartbeat("自替换安装", budget: budget)' in self_replace
          and "仍在等待：已等待" in self_replace,
          "R10: the install wait needs a heartbeat — installd reports no progress")
    # 5) 只声明可选依赖、容器不传 = 永远静默。
    #    必须限定在 installChannel 的构造段里：`logStore: logStore` 在同一个文件里
    #    也出现在 SigningCoordinator 的构造处，全局匹配会让「只改安装通道这一处」
    #    的变异检不出来（本轮实际踩到）。
    container_source = strip_comments(load("Seal/Application/AppContainer.swift"))
    channel_init = section(
        container_source,
        "let installChannel = MinimuxerInstallChannel(",
        "let deviceInstalledAppScanner = DeviceInstalledAppScanner("
    )
    check("logStore: logStore" in channel_init,
          "R10: AppContainer must hand the install channel a real log store")
    # 6) 源码断言守「形状」，单测守「行为」：这两条新规则都容易写反，必须有单测。
    gate_tests = load("SealTests/Installation/SelfReplacementInstallGateTests.swift")
    check("func timeoutKeepsTheGateClosed()" in gate_tests,
          "R10: 'a timeout must not reopen the gate' needs a real unit test")
    hard_timeout_tests = load("SealTests/Concurrency/HardTimeoutTests.swift")
    check("func nonCancellingTimeoutLeavesTheWorkRunning()" in hard_timeout_tests,
          "R10: 'stop waiting without cancelling' needs a real unit test")

    # 模拟器切片缺符号（2026-09-16，同一类错误一天内咬了两次）。
    #
    # 症状最坑的地方是**两片 CI 一绿一红**：`build-package` 只编设备切片，永远绿；
    # 只有 `swift-regression`（模拟器切片）会红，而一轮 CI 要 13–16 分钟。第一次是
    # `diagnostic`、第二次是 `isTimeoutInstallError` —— 都是同一个形状：
    # 「定义在 `#if !targetEnvironment(simulator)` 里，却被 `#if` 之外的代码引用」。
    #
    # 检查方式：把「模拟器切片不编译」的行整段抹成空白，再看有没有**只**出现在被抹掉
    # 那部分里的顶层类型成员，出现在抹后文本中 —— 出现了，就是模拟器代码引用了它。
    simulator_leaks = []
    for source_path in swift_sources():
        relative = source_path.relative_to(ROOT).as_posix()
        # 先在**未去注释**的原文上做一次廉价子串判断再决定是否去注释：这个循环要
        # 跑遍 200+ 个文件、而守卫总共要把 `violations()` 跑 90 多遍，全仓只有个别
        # 文件与目标平台条件编译有关，没必要为其余文件付出去注释的代价。
        if "targetEnvironment" not in load_cached(relative):
            continue
        source = strip_cached(relative)
        kept, blanked = mask_inactive_on_simulator(source)
        if not blanked:
            continue
        kept_definitions = set(_SIMULATOR_MEMBER.findall(kept))
        lines = source.splitlines(keepends=True)
        # 重建「只保留设备专属行」的文本：非设备专属行换成等量换行，行号不变，
        # 这样 `^    ` 的锚定与真实文件一致。
        device_only = "".join(
            lines[index - 1] if index in blanked else "\n" * lines[index - 1].count("\n")
            for index in range(1, len(lines) + 1)
        )
        for match in _SIMULATOR_MEMBER.finditer(device_only):
            name = match.group(1)
            # 两片各留一份定义（模拟器桩）是合法写法，不算缺符号。
            if name in kept_definitions:
                continue
            if re.search(r"\b" + re.escape(name) + r"\b", kept):
                simulator_leaks.append(relative + " -> " + name)
    check(not simulator_leaks,
          "Simulator: device-only members must not be referenced by simulator code ("
          + " | ".join(simulator_leaks) + ")")

    # `#expect(...)` 里不能出现 mutating 方法调用（2026-09-16，紧随上一条之后踩到）。
    #
    # swift-testing 的 `#expect` 是**宏**：它把表达式重写成闭包、把子表达式绑成
    # `$0`/`$1`…，于是 mutating 成员作用在捕获值上编译不过 ——
    # `error: cannot use mutating member on immutable value: '$0' is immutable`。
    # 修法是把调用提到 `#expect` 外面（`let ok = gate.acquire(); #expect(ok)`）。
    #
    # 与上一条同样的坑：**这个错误只在 `swift-regression` 出现**（`build-package`
    # 不编译测试 target），一轮 CI 白等 13 分钟。所以必须由守卫拦。
    #
    # mutating 方法名从 `Seal/` 里现取，不写死：全仓只有个位数（`acquire` / `release` /
    # `advanceStage` / `recordInstallProgress` / 证书材料那几个），名字都很独特，
    # 按「`.名字(`」匹配不会误伤。
    mutating_names = set()
    for source_path in swift_sources():
        relative = source_path.relative_to(ROOT).as_posix()
        if not relative.startswith("Seal/"):
            continue
        if "mutating" not in load_cached(relative):
            continue
        mutating_names.update(
            re.findall(r"mutating\s+func\s+([A-Za-z_][A-Za-z0-9_]*)", strip_cached(relative))
        )
    check(len(mutating_names) >= 5,
          "Testing: mutating-member scan found too few names — the pattern drifted")
    mutating_call = re.compile(
        r"\.(?:" + "|".join(re.escape(name) for name in sorted(mutating_names)) + r")\s*\("
    ) if mutating_names else None
    expect_mutations = []
    for source_path in swift_sources():
        relative = source_path.relative_to(ROOT).as_posix()
        if not relative.startswith("SealTests/"):
            continue
        # 先看原文里有没有「#expect(」+ 某个 mutating 调用，再决定是否去注释。
        raw = load_cached(relative)
        if "#expect(" not in raw or mutating_call is None or mutating_call.search(raw) is None:
            continue
        source = strip_cached(relative)
        for match in re.finditer(r"#expect\(", source):
            close = match_paren(source, match.end() - 1)
            if close == -1:
                continue
            inner = source[match.end():close]
            for name in sorted(mutating_names):
                if re.search(r"\." + re.escape(name) + r"\s*\(", inner):
                    expect_mutations.append(relative + " -> " + name)
    check(not expect_mutations,
          "#expect must not call a mutating method — it is rewritten into a closure ("
          + " | ".join(expect_mutations) + ")")

    # `#expect(_:_:)` 的第二参数是 `Comment?`：**字符串字面量（含 `"\(x)"` 插值）可以，
    # `String` 变量不行**（2026-09-21 因此挂了一轮 CI，同样只在 `swift-regression` 暴露 ——
    # `build-package` 不编译测试 target，照绿）。
    #
    # `Comment` 只遵循 `ExpressibleByStringLiteral` / `ExpressibleByStringInterpolation`，
    # **没有从 `String` 的隐式转换** ⇒ 循环里想标出「是哪个键 / 哪一项失败」、
    # 顺手写成 `#expect(cond, key)` 就会报
    # `error: cannot convert value of type 'String' to expected argument type 'Comment?'`。
    # 修法是插值：`#expect(cond, "缺少 \(key) 时…")` ✓。
    #
    # 判据：`#expect(...)` 的实参**以「, 裸标识符」结尾**即为违规。只认「结尾」形态 ⇒
    # 既不误伤嵌套调用里的逗号（`#expect(State(id: "", p: "") == nil)`），
    # 也不误伤带标签参数（`#expect(x, sourceLocation: loc)` 结尾是 `: loc`，不是裸标识符）✓。
    # 加这条之前先在**全仓 1185 处 `#expect`** 上跑过一遍：**零误报** ✓。
    comment_offenders = []
    bare_comment = re.compile(r",\s*([A-Za-z_][A-Za-z0-9_]*)\s*$")
    # ⚠️ 前置过滤：**先看原文里有没有「, 标识符」**，再决定要不要去注释。
    # 这一步是**性能必需**，不是可选优化 —— 变异检查每一遍都会跑这个循环，
    # 而 `SealTests/` 里 **80 个文件**含 `#expect(`，`strip_comments` 是纯 Python
    # 字符循环（约 1–2 MB），会把守卫总时长推高 1–2 分钟，逼近命令超时（SIGTERM、
    # 且没有任何输出，极易误判成脚本崩了 —— 见下面对守卫耗时的那段注释）。
    # 实测：86 个文件 → 过滤后只剩 **6 个（66 KB）** ✓。
    # 该过滤是**可靠上界**：违规意味着实参以 `, 标识符` 结尾，后面紧跟 `)`（或行尾注释
    # 再跟 `)`）⇒ 原文里必然出现这两个形态之一（`\s` 含换行，多行写法同样命中）✓。
    raw_hint = re.compile(r",\s*[A-Za-z_][A-Za-z0-9_]*\s*(?:\)|//)")
    for source_path in swift_sources():
        relative = source_path.relative_to(ROOT).as_posix()
        if not relative.startswith("SealTests/"):
            continue
        raw = load_cached(relative)
        if "#expect(" not in raw or raw_hint.search(raw) is None:
            continue
        source = strip_cached(relative)
        for match in re.finditer(r"#expect\(", source):
            close = match_paren(source, match.end() - 1)
            if close == -1:
                continue
            hit = bare_comment.search(source[match.end():close])
            if hit:
                comment_offenders.append(relative + " -> " + hit.group(1))
    check(not comment_offenders,
          "#expect must not pass a bare identifier as its comment — the second parameter "
          "is `Comment?` (use an interpolated string literal instead) ("
          + " | ".join(comment_offenders) + ")")

    # `?? []` 的类型推断陷阱（2026-09-17 因此挂了一轮 CI，同样只在 `swift-regression` 暴露）。
    #
    # `Dictionary.Keys` / `Dictionary.Values` **不是** `ExpressibleByArrayLiteral`，
    # 所以 `dict.first?.keys ?? []` 里的 `[]` 无法被推断成那个类型，Swift 退化成 `[Any]`：
    #   error: cannot convert value of type '[Any]' to expected argument type
    #          'Dictionary<String, String>.Keys'
    # 正确写法：先 `guard let` 取出字典再 `Set(dict.keys)`，或用 `.map { $0 }` 显式转成数组。
    #
    # 判据（值得记住的通用形式）：**`??` 的右侧用字面量兜底时，左侧必须是可以从该字面量
    # 构造出来的类型**（`Array` / `Set` / `Dictionary` 可以，`Keys` / `Values` / 其它
    # `Collection` 不行）。
    keys_fallback_pattern = re.compile(r"\.(?:keys|values)\s*\?\?\s*\[\]")
    keys_fallback = []
    for source_path in swift_sources():
        relative = source_path.relative_to(ROOT).as_posix()
        if not (relative.startswith("Seal/") or relative.startswith("SealTests/")):
            continue
        # 廉价预筛用「坏形状」本身，不要用 `"??" in raw` —— 几乎每个 Swift 文件都含 `??`，
        # 那样每个变异遍都会去注释 200+ 文件，整轮守卫耗时翻倍（本轮实测过一次）。
        if keys_fallback_pattern.search(load_cached(relative)) is None:
            continue
        # 命中的还要确认**不在注释里**：注释里写反面示例是允许的，本轮就写了。
        for line_number, line in enumerate(strip_cached(relative).splitlines(), start=1):
            if keys_fallback_pattern.search(line):
                keys_fallback.append(f"{relative}:{line_number}")
    check(not keys_fallback,
          "`?? []` after .keys/.values cannot type-check — Dictionary.Keys is not "
          "ExpressibleByArrayLiteral, so `[]` degrades to [Any] ("
          + " | ".join(keys_fallback) + ")")

    # R04: Portal 三个服务的回调一律经 ContinuationBox 转发。裸 continuation 第二次 resume
    # 不是可捕获错误，而是 SWIFT TASK CONTINUATION MISUSE 致命崩溃（进程直接终止）。
    # AltSign 存在两条重复回调路径：「先报错、随后迟到地报成功」与「超时先到、回调才到」。
    # 2026-09-14 统一加固，22 个回调创建点全部套盒。
    box_source = load("Seal/Core/Concurrency/ContinuationBox.swift")
    check("final class ContinuationBox" in box_source and "continuation = nil" in box_source,
          "R04: ContinuationBox must clear the stored continuation on first resume")
    portal_services = ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
                       "Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
                       "Seal/Infrastructure/Signing/ApplePortalInventoryService.swift")
    raw_resume = []
    for path in portal_services:
        for line in load(path).splitlines():
            stripped = line.strip()
            if stripped.startswith("//"):
                continue
            if "Self.resume(continuation," in stripped or "continuation.resume(" in stripped:
                raw_resume.append(path + " -> " + stripped)
    check(not raw_resume,
          "R04: Portal callbacks must go through ContinuationBox (" + " | ".join(raw_resume) + ")")
    for path in portal_services:
        created = load(path).count("withCheckedThrowingContinuation")
        boxed = load(path).count("let callback = ContinuationBox(continuation)")
        check(created == boxed and created > 0,
              "R04: every continuation in " + path + " needs a ContinuationBox")

    # R04: 写 API（创建证书）超时 ≠ 失败。服务端可能已创建但响应丢失，而私钥由 AltSign 本地
    # 生成、只随响应返回 —— 响应一丢就不可恢复。必须对账后如实报告：绝不盲目重试（多占名额）、
    # 绝不自动撤销（可能撤掉正要用的证书），且「无法确认」不能当成「没有创建」。
    add_cert = section(portal, "private func addCertificate(", "enum OrphanReconciliation")
    check("isTimeoutError" in add_cert and "reconcileCertificateCreation" in add_cert,
          "R04: certificate creation timeout must reconcile instead of blindly retrying")
    check("case inconclusive" in portal and "case found(serialNumber:" in portal,
          "R04: reconciliation must distinguish unknown from not-created")

    # 日志脱敏：导出/上报的日志会离开设备。以下四类形态旧实现全都盖不住，属于真实明文外泄，
    # 2026-09-14 补齐。改脱敏器时别把这四条规则删掉或写窄。
    redactor = load("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift")
    check("redacted = redactPEMBlocks(in: redacted)" in redactor
          and "BEGIN [A-Z0-9 ]*PRIVATE KEY" in redactor,
          "Log: PEM private key blocks must be redacted as a whole")
    check("redacted = redactAuthorizationSchemes(in: redacted)" in redactor
          and "Bearer|Basic|Token|Digest" in redactor,
          "Log: credentials following an auth scheme word must be redacted")
    check('\\b"?\\s*[：:=]' in redactor,
          "Log: JSON keys are quoted, so an optional closing quote before the separator is required")

    # G（R10/R11）：缺账号不能静默省略。旧实现 `guard let accountID else { return nil }`
    # 会让「批量续签完成」掩盖「有应用根本没被处理」——用户既看不到它也不知道为什么。
    planner = load("Seal/Core/Renewal/RefreshPlanner.swift")
    planner_code = "\n".join(
        line for line in planner.splitlines() if line.strip().startswith("//") is False
    )
    check("return nil" not in planner_code,
          "G: planner must not silently drop apps without an account")
    missing_account_branch = section_or_empty(
        planner_code,
        "guard case .resolved(let accountID) = resolution else {",
        "return RefreshQueueItem(appID: app.id, accountID: accountID)",
    )
    check("state: .requiresAction" in missing_account_branch
          and "requiresActionReason: Self.reason(for: resolution, app: app)" in missing_account_branch,
          "G: apps without an account must enter the queue as requiresAction with a reason")
    store = load("Seal/Infrastructure/Renewal/RefreshQueueStore.swift")
    # 2026-09-17 起签名带 `settled:`：有已定论结果的项按结果结算，不再一律降级。
    check("func recoverInterrupted(settled:" in store
          and "state == .running" in store
          and "state = .unknown" in store,
          "G: launch recovery must downgrade interrupted running items that have no "
          "result to unknown")
    check("func outstanding()" in store,
          "G: outstanding() is required so recovery never redoes completed work")
    coordinator = load("Seal/Core/Renewal/RenewalCoordinator.swift")
    check("needsAction: needsAction" in coordinator and "isBalanced" in coordinator,
          "G: batch result must count needsAction separately and expose the balance invariant")
    check("item.isExecutable" in coordinator,
          "G: requiresAction items must be counted and shown, not silently skipped")

    # F（R09）：三条安装入口必须共用同一份校验，且必须覆盖**每一个** target。
    # 只查主 target 会放过「主 profile 有效、扩展 profile 已过期」的包 ——
    # 它一路走到设备端，只换来一个 ApplicationVerificationFailed 之类的模糊错误。
    pre_install = load("Seal/Core/Signing/PreInstallValidation.swift")
    check("guard target.profileExpirationDate > now else" in pre_install
          and "for target in targets" in pre_install,
          "F: pre-install validation must check every target, not just the main one")
    check("Set(target.certificateSerialNumbers.map(" in pre_install
          and "SigningCertificateSelectionPolicy.normalizedSerialNumber" in pre_install,
          "F: certificate serial comparison must be normalized across sources")
    signing_coord = load("Seal/Core/Signing/SigningCoordinator.swift")
    check(signing_coord.count("PreInstallValidation.validate(") == 2,
          "F: both install entries must route through PreInstallValidation")

    # ── C 包（R06 检查 / 维护互斥）──────────────────────────────────────────
    # 读取路径必须是只读的：记录恢复、Seal 自注册、孤儿文件清理曾挂在 load() 里，
    # 于是「看列表」这种纯读取动作会顺手改 DB 和删文件，并与用户操作交错。
    apps_view = load("Seal/Features/Apps/AppsViewModel.swift")
    load_body = section(apps_view, "func load(force: Bool = false", "func isCurrentLoad(")
    check("restoreMissingRecords" not in load_body
          and "clearOrphanedAppFiles" not in load_body
          and "ensureRegistered" not in load_body,
          "C: the app-list read path must not write records or delete files")
    check(load_body.count("guard self.loadGeneration == generation else { return false }") >= 2
          and load_body.count("await self.isCurrentLoad(generation)") >= 1,
          "C: background state writes must check the load generation atomically and async stages must recheck it")

    job = load("Seal/Core/Maintenance/AppMaintenanceJob.swift")
    # 现在有**两处**删除步骤（孤儿文件清理、设备端旧描述文件清理），各自都要有租约复查。
    # 只写 `in job` 的话，删掉其中一处仍会被另一处掩盖 —— 守卫会变成「永远全绿」。
    check(job.count("guard gate.shouldAbort(token) == false else") >= 2,
          "C: the sweep must re-check the lease before deleting anything")
    check(job.count("gate.shouldAbort(token)") >= 4,
          "C: every maintenance stage must have an abort checkpoint")
    check("fetchAll()" in section(job, "3. 孤儿文件清理", "private static func unexpectedFailure"),
          "C: valid app ids must be re-read from the DB right before deleting")

    file_store = load("Seal/Infrastructure/Storage/AppFileStore.swift")
    sweep = section(file_store, "func clearOrphanedAppFiles(", "private static func transactionID(")
    check("liveTransactionIDs.contains(transactionID)" in sweep,
          "C: in-flight import transaction directories must never be swept")
    check("now.timeIntervalSince(modifiedAt) < minimumAge" in sweep,
          "C: freshly created directories need a grace period")

    gate = load("Seal/Core/Maintenance/MaintenanceGate.swift")
    check("beginWaiting" not in gate,
          "C: maintenance must never wait on a foreground lease")

    root_view = load("Seal/Features/Apps/AppsRootView.swift")
    maintenance_at = root_view.find("runEssentialMaintenanceIfIdle()")
    initial_list_task = section_or_empty(
        root_view,
        "let initialListLoadTask = Task {",
        "// 读取提示只作为固定的一秒过渡",
    )
    initial_load_at = root_view.find("let initialListLoadTask = Task {")
    recovery_at = root_view.find("await viewModel.recoverInterruptedQueueIfNeeded()")
    final_load_at = root_view.find("await viewModel.load(force: true)", recovery_at)
    check("await viewModel.load(force: true)" in initial_list_task
          and initial_load_at != -1 and maintenance_at != -1 and recovery_at != -1
          and final_load_at != -1
          and initial_load_at < maintenance_at < recovery_at < final_load_at,
          "C: show local records first, then recover, then refresh reconciled records")

    # ── D 包（R07 自续签确认）──────────────────────────────────────────────
    # 同版本续签会换掉 profile（新 UUID、新有效期）但版本号不变 ⇒ 结算必须按 profile 身份，
    # 只比版本号会把「那次自更新其实失败了」当成成功，UI 显示一个设备上不存在的有效期。
    self_metadata = load("Seal/Core/Renewal/SelfAppMetadata.swift")
    self_metadata_async = section(
        self_metadata,
        "static func loadCurrentAsync() async -> SelfAppMetadata? {",
        "static func installedIdentitySnapshot() async -> InstalledIdentity? {"
    )
    check("provisioningProfileUUID" in self_metadata
          and "ProvisioningProfileReader().details(from:" in self_metadata_async,
          "D: the running bundle must expose its provisioning profile identity")
    self_registrar = load("Seal/Core/Renewal/SelfAppRegistrar.swift")
    check("reconcileSealRecordFromRunningBundleIfNeeded" in self_registrar
          and "reconcileSealRecordBindingIfNeeded" not in self_registrar,
          "D: the same-version branch must settle from the running bundle")
    same_version = section(self_registrar, "// 版本一致且文件存在", "// 版本变更或文件缺失")
    check("reconcileSealRecordFromRunningBundleIfNeeded" in same_version,
          "D: the same-version branch must reconcile from the running bundle")
    reconcile = section(
        self_registrar,
        "private func reconcileSealRecordFromRunningBundleIfNeeded(",
        "private static func reconcileExtensionRecords("
    )
    check("if let uuid = metadata.provisioningProfileUUID," in reconcile
          and "metadata.expirationDate" in reconcile,
          "D: settlement must compare profile identity and expiry")

    # 恢复结果由纯函数集中从条目状态派生；不能让 ViewModel 再持有一份容易漂移的计数公式。
    restored_call = section_or_empty(apps_view, "let result = PendingBatchResultPayload.restoredResult(from: payload)", "restored.currentIndex")
    check("restored.status = .completed(result)" in restored_call,
          "G: the restored BatchRefreshResult must come from the shared payload summary")
    check("pendingFingerprint != restoredPendingBatchResultFingerprint" in apps_view,
          "G: a restored result must refresh when the new process writes the Seal settlement")
    installed_refresh_failure = load("Seal/Core/Apps/InstalledAppRefreshFailure.swift")
    installed_refresh_tests = load("SealTests/InstalledApps/InstalledAppRefreshFailureTests.swift")
    check("static func diagnostic(for error: Error) -> String" in installed_refresh_failure
          and "LogPrivacyRedactor.redact(nsError.localizedDescription)" in installed_refresh_failure
          and "func diagnosticKeepsTheTimeoutReason()" in installed_refresh_tests,
          "G: installed-page probe failures must expose a redacted underlying reason, not only an opaque code")
    installed_refresh_policy = load("Seal/Core/Apps/InstalledAppRefreshProbePolicy.swift")
    installed_refresh_policy_tests = load("SealTests/InstalledApps/InstalledAppRefreshProbePolicyTests.swift")
    check("static let timeoutSeconds: Double = 2" in installed_refresh_policy
          and "func refreshProbeFailsFastWithoutBorrowingInstallationBudget()" in installed_refresh_policy_tests,
          "G: installed-page probes must have their own short timeout")
    installed_refresh_gate_tests = load("SealTests/InstalledApps/InstalledAppRefreshProbeGateTests.swift")
    installed_refresh_gate = load("Seal/Core/Apps/InstalledAppRefreshProbePolicy.swift")
    native_device_call = load("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift")
    operation_coordinator = load("Seal/Application/OperationCoordinator.swift")
    operation_coordinator_tests = load("SealTests/ApplicationOperationCoordinatorTests.swift")
    rust_rsd_timeout = section(
        load("Vendor/Minimuxer/RustBridge/src/idevice_support/rsd.rs"),
        "pub async fn with_rsd_service_timeout<",
        "/// 保证缓存中存在一条与当前配对代次匹配的 RSD 连接。"
    )
    apps_view = load("Seal/Features/Apps/AppsViewModel.swift")
    device_reconcile = section(
        apps_view,
        "private func reconcileInstalledAppsWithDevice(userInitiated:",
        "private func markMissingOnDevice("
    )
    profile_summary_scan = section(
        load("Seal/Infrastructure/Installation/DeviceInstalledAppScanner.swift"),
        "private func profileSummaries()",
        "private func userApplications()"
    )
    check("func inventoryReadsDoNotBlockMisagentProfileWrites()" in installed_refresh_gate_tests
          and "func foregroundDeviceOperationWaitsForAnActiveNativeCall()" in installed_refresh_gate_tests
          and "static let inventory = InstalledAppRefreshProbeGate()" in installed_refresh_gate
          and "static let profiles = InstalledAppRefreshProbeGate()" in installed_refresh_gate
          and "kind: .managingDeviceProfiles" in profile_summary_scan
          and "if inventoryWork.contains(activeKind), inventoryWork.contains(requestedKind) {\n            return true\n        }" in operation_coordinator
          and "if profileWork.contains(activeKind), profileWork.contains(requestedKind) {\n            return true\n        }" in operation_coordinator
          and "timeout: TimeInterval? = nil" in operation_coordinator
          and "func foregroundTransactionWaitsUntilConflictingOperationEnds()" in operation_coordinator_tests
          and "tokio::time::timeout" in rust_rsd_timeout
          and "invalidate_rsd_connection()" not in rust_rsd_timeout
          and "func profileMaintenanceDoesNotBlockForegroundDeviceOrAccountWork()" in operation_coordinator_tests
          and "func beginForeground() async -> Availability" in installed_refresh_gate
          and "availability = await gate.beginForeground()" in native_device_call
          and "availability = await gate.begin()" in native_device_call
          and "guard operationCoordinator?.hasDeviceSessionConflict" not in device_reconcile
          and device_reconcile.count("hasDeviceSessionConflict") == 1
          and device_reconcile.index("hasDeviceSessionConflict") > device_reconcile.index("var missingOnDevice")
          and device_reconcile.index("hasDeviceSessionConflict") < device_reconcile.index("removeDuplicateInstalledRecords"),
          "G: device calls queue only where they share a service; foreground requests do not expire after an arbitrary wait")
    certificate_root_source = strip_comments(load("Seal/Features/Settings/CertificatesRootView.swift"))
    apple_inventory_refresh_tests = load("SealTests/Settings/ApplePortalInventoryRefreshTests.swift")
    check("await viewModel.refreshApplePortalInventories()" in certificate_root_source
          and "await viewModel.refreshAppIDInventories()" not in certificate_root_source
          and "await viewModel.refreshCertificateInventories()" not in certificate_root_source
          and "scope = ApplePortalInventoryService.FetchScope.all" in apple_inventory_refresh_tests,
          "G: Apple ID overview must synchronize App IDs and certificates in one inventory request per account")

    # ── E 包（R08：签名产物 vs 已安装快照）──────────────────────────────────
    # UI 到期日取 `provisioningProfileExpirationDate ?? expiryDate`。签名阶段就推进顶层
    # profile 字段，安装失败/进程被杀时界面会显示设备上并不存在的日期 —— 用户以为续签成功，
    # 直到应用被吊销才发现。顶层字段必须只描述设备上正在运行的那份构建。
    # 两阶段提交后：签名阶段只写 `pendingSignedSnapshot` 草稿，顶层一律不动，
    # 安装校验通过后才转正。
    apply_result = section(
        signing_coord,
        "private func applySigningResult(",
        "    private func installCachedSignedIPAIfPossible("
    )
    check("app.pendingSignedSnapshot = PendingSignedSnapshot(" in apply_result
          and "app.provisioningProfileUUID =" not in apply_result,
          "E: top-level profile fields must not advance before install verification")
    snapshot = load("Seal/Core/Signing/SignedArtifactSnapshot.swift")
    # ⚠️ 不能只查裸 token `awaitingVerification`：本文件第 14 行的**注释**里也有这个词，
    #    于是把 `return isSeal ? .installed : .awaitingVerification` 退成 `return .installed`
    #    之后 token 仍在 ⇒ 断言照旧通过 ⇒ 变异抓不住。
    #    （2026-10-08 CI run 37764867836 真实报红：`Guard failed mutation check:
    #     E: signed artifact and installed snapshot must be separated`。同一类坑见
    #     文件上方 R118 的 `strip_comments` 注释：**查 token 前先想注释里有没有**。）
    #    必须查**那一行返回表达式**本身。
    check("static func statusAfterSigning(" in snapshot
          and "static func advanceInstalled(" in snapshot
          and "return isSeal ? .installed : .awaitingVerification" in snapshot,
          "E: signed artifact and installed snapshot must be separated")
    # 必须排除被注释掉的调用：单纯 `in` 匹配会把 `// SignedArtifactSnapshot.advanceInstalled(`
    # 也算进去（守卫自己的变异检查抓到了这一点）。
    verified_install = section_or_empty(
        signing_coord,
        "private func installSignedIPA(",
        "private func settleLateInstall(",
    )
    advance_lines = [
        line for line in verified_install.splitlines()
        if "SignedArtifactSnapshot.advanceInstalled(" in line
        and line.strip().startswith("//") == False
    ]
    check(len(advance_lines) >= 1,
          "E: the install-verified path must advance the snapshot")

    # ── B 包（R05 安装单飞：超时不得重试）──────────────────────────────────
    # 安装 FFI 是同步阻塞、无法取消：超时只代表上层不再等待，底下那次安装很可能还在跑。
    # 重试就会在同一个 Bundle ID 上出现两个并发 installd —— 即「第二次安装」。
    install_channel = load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    install_channel_code = strip_comments(install_channel)
    # 重试循环现在**只有一份**：无进度重载已改为转发到带进度的实现。
    # 曾经是两份，规则各写一遍 —— 那正是「修了一个、漏了另一个」的来源。
    check(install_channel_code.count("if Self.isTimeoutInstallError(error) {") == 1,
          "B: the single install retry loop must treat timeout as terminal")
    # 被自替换闸门拒绝同样必须按终态处理：重试只会被同一个闸门再拒一次，
    # 而两条重试路径里的 Minimuxer.reset() / Install.resetProvider() 会把
    # **可能仍在跑的安装连接**拆掉 —— 那比不重试更糟。
    check(install_channel_code.count("if Self.isSelfReplacementBusyError(error) {") == 2,
          "B: both retry paths must treat a refused self-replacement as terminal")
    check("onProgress: { _ in }" in install_channel_code,
          "B: the no-progress install overload must delegate, not keep a second copy")
    check("error is HardTimeout.TimeoutError" in install_channel,
          "B: timeout detection must not depend on error text")

    # ── B 包（R05 · Rust 侧：RSD 创建 single-flight）───────────────────────
    # create_rppairing_rsd_connection() 是 async 的，创建期间标准库 Mutex 的锁已释放；
    # 没有门禁时两个并发调用会各自建一条隧道，后者覆盖前者 → 泄漏连接 + 设备端 RSD 状态混乱。
    rsd = load("Vendor/Minimuxer/RustBridge/src/idevice_support/rsd.rs")
    check("static RSD_CREATION_GATE: OnceLock<tokio::sync::Mutex<()>>" in rsd
          and "async fn ensure_cached_rsd_connection(" in rsd,
          "B: RSD creation must be single-flight behind a creation gate")
    # 光有门禁不够：拿到门禁后必须再看一次缓存，否则只是把「两个并发创建」
    # 变成「两个顺序创建」，照样泄漏一条。用「创建调用只应有一处」来锁住这点。
    check(rsd.count("create_rppairing_rsd_connection().await?") == 1,
          "B: RSD creation must happen in exactly one place (inside the gate)")

    # ── 外围专项：更新真实性 ───────────────────────────────────────────────
    # 应用内更新是一条远程代码投递通道。browser_download_url 是不可信输入：
    # 不校验 host 就等于允许从任意域名拉 IPA；取「第一个 .ipa」则让多附件 Release
    # 的装载结果取决于 API 返回顺序 —— 「往 Release 多加一个附件」就成了投毒手法。
    update_checker = load("Seal/Infrastructure/UpdateChecker.swift")
    check("static func isTrustedDownloadURL(" in update_checker
          and "hasSuffix(\".githubusercontent.com\")" in update_checker,
          "Update: asset URLs must be pinned to GitHub over HTTPS")
    # IPA 与 `.sha256` 两个直链挑选函数必须**各自**都做「恰好一个才给直链」。
    # 只判「存在一处」会被另一处（新增的 sha256 对称函数）满足，使 IPA 侧的退化漏检
    #（变异自查已抓到：replace 只换第一处、第二处仍在，`in` 判据照样通过）。
    check(update_checker.count("guard candidates.count == 1 else { return nil }") == 2,
          "Update: an ambiguous set of IPA assets must not yield a direct link")
    # 只校验下载域名不够：同一仓库、同一合法域名下的资产仍可被替换。
    # 必须把「API 元数据声称的版本」与「IPA 内真实版本」交叉校验。
    # 必须查比较逻辑本身：只查「函数存在/被调用」会被 return true 骗过去（变异检查当场抓到）。
    check("Version.compareIfValid(advertised, ipaVersion) == .orderedSame" in update_checker
          and "verifier.isValidSignature(envelope.signature, for: envelope.payload)" in update_checker,
          "Update: remote policies must have a valid signature before the release version is used")

    # ── 外围专项：通知偏好 ─────────────────────────────────────────────────
    # leadHours 曾是个静默 no-op：getter 恒返回固定值、setter 忽略 newValue，
    # 而 init 还会无条件覆盖已存值 —— 一旦开放配置就会悄悄吞掉写入，且极难排查。
    notif_prefs = load("Seal/Core/Notifications/NotificationPreferences.swift")
    check("defaults.register(defaults:" in notif_prefs
          and "return stored > 0 ? stored : Self.fixedLeadHours" in notif_prefs,
          "Notify: lead time must read what was written and not clobber on init")

    # ── 外围专项：存储路径（符号链接逃逸）─────────────────────────────────
    # standardizedFileURL 只规范化 . / .. ，不解析 symlink：Apps/<uuid> 一旦被换成
    # 指向别处的链接，字符串前缀比较照样通过，写入就落到 Apps 之外。两侧都要解析
    # （iOS 上 Documents 本身就可能位于链接路径下，只解析一侧会得出错误结论）。
    # 明确检查两侧各自都解析：只数总数会被「另一侧还在」掩盖掉单侧退化。
    check("parent.resolvingSymlinksInPath()" in file_store
          and "candidate.resolvingSymlinksInPath()" in file_store,
          "Storage: descendant checks must resolve symlinks on both sides")

    # 证书页必须能回答「这张证书关联了哪些 App」：不能只展示截断 machineName，
    # 也不能只看顶层 serial（扩展 target 可能才有真实序列号）。
    # 「本机已安装 App」清单必须与行标签**同源**（installedAppsAssociated → associatedApps）：
    # 旧实现直接用口径更严的 affectedApps（只看顶层 serial 且要求 state == .installed），
    # 于是同一张证书会出现「行标签说本机已安装 App 在用、下面清单却说暂无」的自相矛盾，
    # Seal 自身（belongsInInstalledList 恒为真）也会被漏掉。撤销影响评估仍必须走 affectedApps。
    cert_impact = load("Seal/Core/Signing/CertificateRevocationImpact.swift")
    cert_view = load("Seal/Features/Settings/SigningCertificateSettingsView.swift")
    cert_association = section_or_empty(
        cert_impact,
        "static func associatedApps(",
        "static func accountAssociatedApps(",
    )
    cert_installed_association = section_or_empty(
        cert_impact,
        "static func installedAppsAssociated(",
        "static func isActualSealSigner(",
    )
    check("app.signingTargets.contains" in cert_association,
          "Certificates: association lookup must include extension targets")
    check("static func affectedApps(" in cert_impact
          and "associatedApps(serialNumber: serialNumber, apps: apps)" in cert_installed_association,
          "Certificates: the installed-app list must reuse the association rule, not the stricter revocation-impact rule")
    cert_installed_apps = section(
        cert_view,
        "private func installedAppsSection(account: AppleAccountRecord) -> some View {",
        "private func installedAppIcon(for app: AppRecord) -> some View {",
    )
    check("installedAppsSection(account: account)" in cert_view
          and "let localCertificateApps = CertificateRevocationImpact.installedAppsAssociated(" in cert_installed_apps
          and "certificateBundleIdentifiers.contains(bundleIdentifier)" in cert_installed_apps
          and "本机已安装 App" in cert_view
          and "fullSerialText(certificate.serialNumber)" in cert_view,
          "Certificates: UI must show full identity and associated apps")
    signing_service = load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    # ⚠️ **2026-09-19 改**：原来是「**预判性轮换**（免费团队 + 门户已有证书 ⇒ 先撤销 ✗）
    # **或** 撞 3022 后轮换」两条并存 —— 但它的文案本来就写的是 **or** ✓。
    # 对照上游 SideStore 的 `CertificateProvisioningFlow` 后改成**只走后者** ✓：
    #     复用活跃证书 → 不行 ⇒ **直接创建** → 只有创建失败才进 `replaceCertificate`（撤销 → 再创建）
    # 理由：Seal 的「不可用」是**本地判断**（无本机私钥 / 剩余不足 7 天），
    # 可能比 Apple 的判定**更悲观** ✗ ⇒ 预判性撤销会**白撤一张本来还能用的证书** ✗✗。
    # **自动撤销能力保留** ✓（撞 3022 后仍由 `rotateCertificatesAndCreateIdentity` 撤销 + 重建）。
    # ⚠️ 断言用**带 ` {` 的形式**：文件里 `SEAL-CERT-204b` 出现两次 ——
    # 1210 是**外层触发点**（有 ` {`），1278 是轮换循环内部（没有）。
    # 只写前半段会被 1278 匹配上，变异（改掉 1210）就抓不住了 ✗。
    check('} catch let failure as ImportFailure where failure.code == "SEAL-CERT-204b" {' in signing_service
          and "rotationCandidates(" in signing_service,
          "Certificates: unusable/stale bindings must rotate after exact 3022 (create first, revoke only on 3022)")
    settings = load("Seal/Features/Settings/SettingsViewModel.swift")
    check("let expirationDate = portalPresence == .invalid" in settings,
          "Certificates: revoked remote certificates must not show stale local expiry")
    check("func importSigningCertificate(from sourceURL: URL" not in settings,
          "Certificates: P12 backup import entry must be removed (one cert per Apple ID)")
    account_secret = load("Seal/Core/Accounts/AccountSecret.swift")
    check("certificateP12BySerial[oldKey] = oldP12" in account_secret,
          "Certificates: creating a new certificate must not discard older local P12 material")
    reuse_section = section(signing_service, "// 根治「创建新证书覆盖旧 P12」的问题", "// 运行包证书只用于安排轮换顺序")
    check("for remote in certificates" in reuse_section
          and "SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: remote.serialNumber)" in reuse_section
          and "Self.certificateReusable(local)" in reuse_section,
          "Certificates: signing must reuse any stored P12 whose remote certificate is still active")
    # ── R102：快速路径的两支都要过**完整 7 天**复用校验（2026-09-28 补守卫；2026-09-29 抽纯函数）──
    #
    # 旧记录（AGENTS.md §3）说这两支「既无守卫也无单测」。2026-09-28 补了源码守卫（两支都调
    # `Self.certificateReusable(local)`）。2026-09-29 更进一步：把两支的分支选择抽成**纯函数**
    # `SigningCertificateMaterialPolicy.fastPathReuseDecision(_:_:_:)` —— `signingIdentity` 是
    # actor private + 含网络、无法单测，抽出来后判据才可单测（`SigningCertificateMaterialPolicyTests`）。
    # 判据本体 `reuseStatus` 已是纯函数、另有单测钉住。
    fast_path = section(
        signing_service,
        "// 快速路径：本地证书可读时先做",
        "// 慢速路径：本地证书不可用，从 Apple 服务器获取证书列表。",
    )
    # 快速路径必须经纯函数判定，且 `reuseStatus` 必须传**真实本地证书**的判定（不能硬编 `.reusable`）。
    check("SigningCertificateMaterialPolicy.fastPathReuseDecision(" in fast_path
          and "remoteSerials: fetchedCertificates?.map" in fast_path
          and "reuseStatus: SigningCertificateMaterialPolicy.reuseStatus(local)" in fast_path,
          "R102①: 快速路径两支（列表命中 / 拉取失败回退本地）必须经纯函数"
          "`fastPathReuseDecision(remoteSerials:targetSerialNumber:reuseStatus:)` 判定、且"
          "`reuseStatus` 传真实本地证书的判定 ✗ —— 少一支或硬编 `.reusable` 就会把次日到期的"
          "证书签进新包，iOS 判「尚未验证」闪退（AGENTS.md §3 签名）")
    signing_material = load("Seal/Core/Signing/SigningCertificateMaterialPolicy.swift")
    check("static func fastPathReuseDecision(" in signing_material
          and "guard reuseStatus == .reusable else { return .fallThroughToSlowPath }" in signing_material
          and "SigningCertificateSelectionPolicy.normalizedSerialNumber(targetSerialNumber)" in signing_material,
          "R102②: 纯函数 `fastPathReuseDecision` 必须仍在、且先过 `reuseStatus == .reusable` 门"
          "再归一化比对 serial ✗ —— 少了守卫门，非 reusable 的证书会被当成可复用")
    check("isCertificateImporterPresented" not in cert_view
          and "从 P12 备份恢复本机私钥" not in cert_view,
          "Certificates: UI must not expose P12 recovery (removed, one cert per Apple ID)")
    check("revokeCertificate(serialNumber:" in cert_view
          and "nonLocalCertificates" in cert_view
          and "CertificateRevocationImpact.isLocalCertificate(" in cert_view,
          "Certificates: manual revoke must be gated to non-local certificates")

    # ── R103：证书导出**不得**把 Apple ID 密码当成证书密码（2026-09-28 补守卫）──
    #
    # `CertificateExportHandler` 会把证书 base64 与密码拼进 URL 交给外部应用
    #（LiveContainer 等）。旧实现用 `secret.password`（= **Apple ID 账号口令**，见
    # `AccountSecret.password` 注释）当证书密码 ⇒ 既把账号口令泄露给第三方，又解不开包
    #（Seal 的 P12 由 AltSign/OpenSSL 生成、**本身无密码**，全仓解析处一律
    # `ALTCertificate(p12Data:password:nil)`）。这是**安全**不变量，退化后编译照过、
    # 其余检查照绿 ⇒ 必须钉成源码断言。
    cert_export = load("Seal/Infrastructure/Accounts/CertificateExportHandler.swift")
    check("secret.password" not in cert_export
          and 'let password = ""' in cert_export,
          "R103①: 证书导出不得把 `secret.password`（Apple ID 账号口令）当证书密码 ✗ —— "
          "它会被拼进 URL 交给外部应用：既泄露账号口令给第三方，又解不开包"
          "（Seal 的 P12 无密码，解析处一律 `password:nil`）")
    # ② base64 必须按 query 规则转义：`+` 在 query 里会被解成**空格**、`/` `=` 也会被
    #    目标解析器误读 ⇒ 传过去的是**损坏的证书**（表现为「导入失败」而非报错）。
    check("Self.urlQueryEncoded(base64Cert)" in cert_export
          and "allowed.remove(charactersIn: \";/?:@&=+$, \")" in cert_export,
          "R103②: 导出的 base64 必须过 URL query 转义（剔掉 `+ / = ; ,` 等）✗ —— "
          "否则 `+` 被解成空格、证书传过去即损坏（表现为目标应用「导入失败」）")

    # ── R104：端口不对必须归成 710 并触发端口自愈（2026-09-28 真机「都连上了还报错」）──
    #
    # 现象：Wi-Fi 与 LocalDevVPN **都连了**，签名 / 续签 / 配对校验仍然失败，报
    #   `SEAL-INSTALL-708`「设备未响应」；重试也只撞同一个死端口。
    # 根因：iOS 不保证 `_remotepairing._tcp` 挂在固定端口。设备换端口后，
    #   `Minimuxer.readyVerdict()` 在 RemotePairing 模式下报 `.tunnelUnreachable`，
    #   但 `readyDeviceIdentifier()` 用的是**裸 `isReady()`** ⇒ 原因被丢光 ⇒
    #   `lastDiscoveryDetail` 恒为空 ⇒ 最终失败落到
    #   `discoveryFailure(tunnelReachable: true, detail: nil)` ⇒ 被误报成 708
    #（`deviceNotRespondingFailure`）⇒ 端口自愈只认 710（R95②）**永不触发**。
    #   而且配对校验路径（`SettingsViewModel.runInstallChannelCheck`）**直接调
    #   `diagnose()`、不走 `start()`**，连外层那次重试都没有 ⇒ 配对页上永远修不好。
    # 判据：① 设备标识探测必须走**带原因**的就绪判据并记录原因；
    #   ② 最终失败必须据原因归码（710 而不是 708）；
    #   ③ 诊断循环内必须接一次端口重查（让配对校验路径也能自愈）；
    #   ④ 判据必须有单测（含「非端口层原因不触发」的反向对照）。
    r104_channel = strip_comments(load(
        "Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift"))
    r104_tests = load("SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift")
    check("private var lastReadinessIssueRaw: String?" in r104_channel
          and "guard let verdict = await readinessVerdict() else { return nil }" in r104_channel
          and "lastReadinessIssueRaw = verdict.issue?.rawValue" in r104_channel
          and "guard await isReady() else { return nil }" not in r104_channel,
          "R104①: 设备标识探测必须走**带原因**的就绪判据（`readinessVerdict()`）并记录原因 ✗ —— "
          "退回裸 `isReady()` ⇒ 判定仍等价，但 `.tunnelUnreachable` 被丢光 ⇒ "
          "端口不对被误报成 708「设备未响应」，用户去重启 iPhone 而该做的是重查端口")
    check("if tunnelReachable, let issueRaw = lastReadinessIssueRaw {" in r104_channel
          and "Self.readinessFailure(for: issueRaw)" in r104_channel,
          "R104②: 拿不到设备标识的最终失败必须据**就绪原因**归码 ✗ —— "
          "只看 `lastDiscoveryDetail` 时它恒为空（裸 `isReady()` 不记录原因）⇒ "
          "一律落到 708 ⇒ 端口自愈（只认 710）永不触发")
    check("let portLevelFailure = Self.readinessFailure(for: lastReadinessIssueRaw)" in r104_channel
          and "RemotePairingPortPolicy.shouldReprobe(failureCode: portLevelFailure.code)"
              in r104_channel
          and "await reprobeRemotePairingPortIfNeeded(afterFailure: portLevelFailure)"
              in r104_channel,
          "R104③: 诊断循环内必须接一次 RemotePairing 端口重查 ✗ —— "
          "配对校验路径直接调 `diagnose()`、不走 `start()`，只靠 `startOnce` 的外层重试 ⇒ "
          "配对页上「都连上了还报错」永远修不好")
    check("func portLevelReadinessReasonMapsToReprobeCode()" in r104_tests
          and "func nonPortReadinessReasonsDoNotTriggerReprobe()" in r104_tests,
          "R104④: 就绪原因 → 端口自愈 的判据必须有单测（含「非端口层原因不触发」反向对照）✗ —— "
          "错法只在真机上表现为「都连上了还报错」或「每次失败白跑一轮 Bonjour 浏览」")

    # ── R105：进度环转弧的整圈角度必须是 360° 的整数倍（2026-09-28 用户反馈「圆环动效很怪异」）──
    #
    # 现象：签名 / 续签进度环的不确定态「很怪异」，像每秒抽一下。
    # 根因：两段转弧的相位由 `TimelineView` 逐帧算（`remainder / period`，周期末尾从 ~1 跳回 0），
    #   相位乘的角度**若不是整圈**，回绕时就会突兀反跳。1.3.29 的副弧写成 `* 360 * 0.55`
    #   —— 一圈只转 198° ⇒ 每次回绕反跳 162° ✗（主弧乘整 360° 因而无缝）。
    # 判据：① 副弧必须有独立相位的纯函数；② 两条弧的 rotationEffect 都必须乘**整 360°**；
    #   ③ 那个非整圈系数（`* 360 * 0.55`）不得再出现在视图里。
    r105_view = load("Seal/Features/Apps/SigningProgressView.swift")
    check("private func counterArcPhase(_ now: Date) -> Double {" in r105_view
          and ".rotationEffect(.degrees(-counterArcPhase(context.date) * 360))" in r105_view
          and "* 360 * 0.55" not in r105_view,
          "R105: 进度环两条转弧的整圈角度必须是 360° 的整数倍 ✗ —— "
          "副弧若乘非整圈系数（一圈只转 198°），相位回绕时会突兀反跳 162°、"
          "看起来像每秒抽一下（2026-09-28 用户反馈「动效很怪异」）")

    # ── R106：锁屏下的「快捷指令续签」必须能读到钥匙串；成功后发系统通知（2026-09-28）──
    #
    # 现象：锁屏时用快捷指令续签，日志报成功、抽屉里全是失败。真机日志只剩一句
    #   `Seal.KeychainError 1`（OSStatus 被 NSError 桥接丢掉 ⇒ 看不出是「设备锁定」）。
    # 根因：钥匙串条目用的是 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` —— 锁屏下
    #   **读不到**账号密钥与 anisette，而快捷指令走的正是「不打开 App 的冷启动续签」
    #   （`RefreshAllAppsIntent` 的 `openAppWhenRun = false`），每次都现读钥匙串 ⇒
    #   抛 `KeychainError` ⇒ `RenewalCoordinator.isRetryable` 不认它 ⇒ 直接判失败进抽屉。
    #   改写入常量只影响**新写入**的条目，而 profile-only 续签**根本不写钥匙串**（只读）⇒
    #   已加过账号的老设备必须靠**一次性迁移**把旧条目改成「首次解锁后可读」。
    # 判据：① 可访问性常量必须是 `AfterFirstUnlockThisDeviceOnly`，两个 store 都改用它，
    #   写入路径不得再出现 `WhenUnlocked`；
    #   ② 迁移必须**同步**跑，且 `SealApp.init()` 与 `RootTabView(scenePhase == .active)`
    #   两处都要接（锁屏冷启动那次会被系统拒绝，靠回前台补做）；
    #   ③ `KeychainError` 必须把真实 OSStatus 暴露成 `NSError.code`（否则又变回恒 1）；
    #   ④ 通知只服务快捷指令：请求级标记要**消费并清位**，有续签项就给出通知；
    #   ⑤ 新增的四个日志码必须登记进 `docs/qa/log-code-index.md`。
    r106_access = strip_comments(load("Seal/Infrastructure/Security/KeychainAccessibility.swift"))
    r106_vault = strip_comments(load("Seal/Infrastructure/Security/KeychainVault.swift"))
    r106_anisette = strip_comments(load("Seal/Infrastructure/Accounts/AnisetteProvisioningStore.swift"))
    r106_container = strip_comments(load("Seal/Application/AppContainer.swift"))
    r106_app = load("Seal/App/SealApp.swift")
    r106_root = load("Seal/App/RootTabView.swift")
    r106_view_model = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))
    r106_notifier = load("Seal/Infrastructure/Notifications/BackgroundRenewalNotifier.swift")
    r106_index = load("docs/qa/log-code-index.md")

    check("static let value: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly"
          in r106_access
          and "kSecAttrAccessibleWhenUnlockedThisDeviceOnly" not in r106_access
          and "SealKeychainAccessibility.value" in r106_vault
          and "SealKeychainAccessibility.value" in r106_anisette
          and "kSecAttrAccessibleWhenUnlockedThisDeviceOnly" not in r106_vault
          and "kSecAttrAccessibleWhenUnlockedThisDeviceOnly" not in r106_anisette,
          "R106①: 钥匙串可访问性必须是「首次解锁后可读」且两个 store 都用它 ✗ —— "
          "退回 `WhenUnlockedThisDeviceOnly` ⇒ 锁屏下快捷指令续签读不到账号密钥 / anisette ⇒ "
          "`Seal.KeychainError` ⇒ 不重试、直接失败（真机表现：日志说成功、抽屉全红）")

    r106_root_active = "guard phase == .active else { return }"
    check("KeychainAccessibilityMigrator.runSynchronously()" in r106_container
          and "Task { await KeychainAccessibilityMigrator.log(" in r106_container
          and r106_app.count("container.migrateKeychainAccessibilityIfNeeded()") == 2
          and r106_root_active in r106_root
          and "migrateKeychainAccessibility()" in r106_root
          and r106_root.index(r106_root_active) < r106_root.index("migrateKeychainAccessibility()"),
          "R106②: 钥匙串迁移必须**同步**跑且**两个调用点**都在 ✗ —— "
          "① 做成 `Task` 会和续签抢时序（迁移必须早于那次钥匙串读取）；"
          "② 只挂 `SealApp.init()` 有真实缺口：锁屏冷启动那次迁移会被系统拒绝"
          "（`errSecInteractionNotAllowed`），而保活让进程活很久、`init()` 不会再跑 ⇒ "
          "必须靠 `RootTabView` 的 `scenePhase == .active` 补做，否则锁屏续签一直修不好")

    check("extension KeychainError: CustomNSError" in r106_vault
          and "var errorCode: Int { Int(status) }" in r106_vault
          and "case errSecInteractionNotAllowed:" in r106_vault,
          "R106③: `KeychainError` 必须把真实 OSStatus 暴露成 `NSError.code` ✗ —— "
          "不实现 `CustomNSError` 时桥接后 code 恒为 1、文案是系统默认 ⇒ "
          "真机日志只剩一句 `Seal.KeychainError 1`，分不清「设备锁定」和「条目不存在」"
          "（2026-09-28 正是被这句话带偏了一整轮排查）")

    check("private var backgroundTriggerRequested = false" in r106_view_model
          and "let requested = backgroundTriggerRequested\n        backgroundTriggerRequested = false"
          in r106_view_model
          and "let wasBackgroundTriggered = consumeBackgroundTriggerFlag()\n"
              "        guard let renewalCoordinator else { return }" in r106_view_model
          and "guard wasBackgroundTriggered else { return }" in r106_view_model
          and "var shouldNotify: Bool { total > 0 }" in r106_notifier,
          "R106④: 快捷指令续签通知必须只认「后台点火 + 有项要续签」✗ —— "
          "① 标记必须在 `runBatchRefresh` **入口**消费并清位（紧跟第一条 `guard` 之前）："
          "协调器缺失、任务取消或 `refreshAll` 抛错都可能不产生 result；"
          "只在成功路径清位会让标记**跨轮存活** ⇒ "
          "「快捷指令失败一次、之后手动点续签全部」误发一条本不该有的通知；"
          "② `shouldNotify` 必须是 `total > 0`（有项要续签就发）："
          "退回 `succeeded > 0` 会让**全失败那一轮彻底沉默** —— 2026-09-28 真机日志实证"
          "（18:41:38「共 3，成功 0，失败 3」只留下「按规则不发」，用户什么都没收到），"
          "而快捷指令续签的全部价值就是「不打开 App 也能续」，静默失败会让用户"
          "在应用过期那天才发现")

    r106_batch_admission = section(
        r106_view_model,
        "private var hasActiveSigningWork: Bool {",
        "private var hasActiveRenewalWork: Bool {",
    )
    check("backgroundTriggerAdmissionPending" in r106_batch_admission
          and "batchRefreshTask != nil" in r106_batch_admission
          and "signingTask" not in r106_batch_admission,
          "R106⑥: 后台批量续签不得被单 App 签名全局挡住；重复批次仍合并到同一轮")

    check("private var hasActiveRenewalWork: Bool {" in r106_view_model
          and "if self.hasActiveRenewalWork == false {" in r106_view_model
          and ".blockedByOtherOperation(blocker)" in r106_view_model
          and "notifyBackgroundRenewalSkipped(.roundFailed(title: failure.title))" in r106_view_model
          and 'code: "SEAL-BACKGROUND-016"' in r106_view_model
          and "`SEAL-BACKGROUND-016`" in r106_index,
          "R106⑥: 后台让位只通知不会自动补续签的非续签操作；整轮失败通知快捷指令；"
          "并且单 App 签名不得成为批量续签的全局锁")

    check('code: "SEAL-BACKGROUND-015"' in r106_view_model
          and 'code: "SEAL-KEYCHAIN-001"' in r106_access
          and 'code: "SEAL-KEYCHAIN-002"' in r106_access
          and 'code: "SEAL-KEYCHAIN-003"' in r106_access
          and "`SEAL-BACKGROUND-015`" in r106_index
          and "`SEAL-KEYCHAIN-001`" in r106_index
          and "`SEAL-KEYCHAIN-002`" in r106_index
          and "`SEAL-KEYCHAIN-003`" in r106_index,
          "R106⑤: 迁移与后台续签通知的四个码必须留痕**并登记进 "
          "`docs/qa/log-code-index.md`** ✗ —— "
          "「用户说没收到通知」与「其实没给权限」、"
          "「锁屏续签失败」与「条目本来就不存在」全靠这几条码分辨")

    # ── R107：应用内更新必须对下载的 IPA 做 **SHA256 完整性校验**（2026-09-29）──
    #
    # 内建更新是一条**远程代码投递通道**：装进设备的 IPA 完全由 Release 响应决定。
    # 版本串校验只能挡住「换成旧包」，挡不住「同版本内容被替换」—— 同一合法域名下的
    # 资产仍可能被调包。必须与 HTTPS 更新清单里的 SHA256 逐字节比对，且缺校验和 / 对不上都
    # fail closed（中止安装）。这是**安全**不变量，退化后编译照过、其余检查照绿。
    update_checker = load("Seal/Infrastructure/UpdateChecker.swift")
    check("static func sha256DownloadURL(from assets: [[String: Any]]) -> URL?" in update_checker
          and 'name.lowercased().hasSuffix(".sha256")' in update_checker
          and "static func expectedSHA256(from content: String) -> String?" in update_checker
          and "hash.count == 64" in update_checker
          and "static func hashMatches(expected: String, actual: String) -> Bool" in update_checker
          and "let sha256: String?" in update_checker
          and "case sha256" in update_checker
          and "let expectedSHA256 = UpdateChecker.expectedSHA256(from: checksumText)" in update_checker
          and "let sha256DownloadURL: URL?" in update_checker,
          "R107①: 更新检查器必须提供校验值解析 + 64 位哈希检查 + 大小写无关比对 ✗ —— "
          "内建更新是一条远程代码投递通道，缺任何一环都无法逐字节校验下载包")
    update_view = load("Seal/Features/UpdateNoticeView.swift")
    # 校验在下载前从 HTTPS 清单读取，在下载器落盘后流式比对（见 R138④）；
    # 断网不能再让一个已完成的 IPA 因为二次请求校验文件失败而被判为不完整。
    update_downloader_r107 = load("Seal/Infrastructure/UpdateIPADownloader.swift")
    check("actual = try AppFileStore.streamingSHA256(url: fileURL)" in update_downloader_r107
          and "UpdateChecker.expectedSHA256(from: expectedSHA256)" in update_downloader_r107
          and "expectedChecksumText: expectedSHA256" in update_downloader_r107
          and "UpdateChecker.hashMatches(expected: expected, actual: actualSHA256)" in update_downloader_r107
          and "openURL(notice.externalDownloadURL)" in update_view
          and "UpdateIPADownloader" not in update_view,
          "R107②: 后台下载器保留流式校验，更新抽屉必须直接打开可信下载网页")
    file_store = load("Seal/Infrastructure/Storage/AppFileStore.swift")
    check("static func streamingSHA256(url: URL) throws -> String" in file_store,
          "R107③: `AppFileStore.streamingSHA256` 必须是可调用（非 private）的静态方法 ✗ —— "
          "更新模块要复用它对大文件流式算 SHA256")

    # ── R108：非 Seal 自替换的批量续签结果也必须持久化（2026-09-29）──
    #
    # 快捷指令在后台跑完续签后，进程会被系统回收。旧行为只在 `awaitingConfirmation > 0`
    # （Seal 覆盖安装自己）时写载荷；普通应用 / Seal 走 profile-only 只换描述文件时，
    # 结果只留在内存里的 `batchRefreshSession` —— 下次进 Seal 恢复不出「续签成功」抽屉，
    # 真机表现为「通知已说成功、进 App 抽屉却有延迟」。两个分支都必须落盘：
    # 自替换时 Seal 记成 awaiting、其余按实际终态（completed/failed/waiting）写。
    check("persistPendingBatchResult(forceSealAwaiting: true)" in view_model_code
          and "persistPendingBatchResult(forceSealAwaiting: false)" in view_model_code,
          "R108: 批量续签结果无论是否自替换都必须持久化 ✗ —— "
          "只保留 `awaitingConfirmation > 0` 分支会随手丢「快捷指令后台续签成功」的结果，"
          "下次启动恢复不出成功抽屉")

    # ── R109：RemotePairing 端口必须持久化（2026-09-29）──
    #
    # 冷启动如果死回 49152，设备端口一变，续签/安装进来的第一下就要「撞默认端口 →
    # 就绪失败 710 → Bonjour 重查（浏览 + 解析）→ 换端口」，平白卡一下。
    # 必须三件事同时成立：① 冷启动恢复上次发现的端口；② 采纳新端口时写回 UserDefaults；
    # ③ 换设备 / 重新导入配对（reset）时清掉持久化，避免残留上一台设备的死端口。
    # ④（2026-09-29 补）冷启动恢复出的端口**必须同步给 Rust 侧** —— 真建连走 Rust 的
    # `PairingState.port`，只把端口写回 Swift 内存会让 Rust 仍撞默认 49152 → 全程
    # ConnectionRefused，且自愈因 Swift 侧「值没变」不触发。两路（恢复 / 采纳）各一次同步。
    minimuxer_port_code = load("Vendor/Minimuxer/Sources/Minimuxer.swift")
    check("_remotePairingPort: UInt16 = restoredRemotePairingPort()" in minimuxer_port_code
          and "Minimuxer.lastDiscoveredRemotePairingPort" in minimuxer_port_code
          and "UserDefaults.standard.set(Int(port), forKey: remotePairingPortDefaultsKey)" in minimuxer_port_code
          and "UserDefaults.standard.removeObject(forKey: remotePairingPortDefaultsKey)" in minimuxer_port_code
          and minimuxer_port_code.count("RustIdevice.setRemotePairingPort(port)") == 2,
          "R109: RemotePairing 端口必须持久化（冷启动恢复 / 采纳写回 / 换设备清除 / 冷启动同步 Rust）✗ —— "
          "只在内存记端口会让每次冷启动从 49152 撞一遍再 Bonjour 重查；只恢复 Swift 内存不写 Rust 会全程 ConnectionRefused")

    # ── R110：定位保活与权限已彻底移除 ──
    # 后台续签只使用静音音频；权限说明、定位后台模式和死代码都不得重新进入正式 App。
    r110_yml = strip_yaml_comments(load("project.yml"))
    r110_plist = load("Seal/Resources/Info.plist")
    r110_privacy = load("Seal/Features/Settings/PrivacyNoticeView.swift")
    r110_app = load("Seal/App/SealApp.swift")
    r110_intent = load("Seal/Features/Intents/SealRenewalIntent.swift")
    r110_container = load("Seal/Application/AppContainer.swift")
    check("\n        UIBackgroundModes:\n          - audio\n" in r110_yml
          and "- location" not in r110_yml
          and "NSLocationAlways" not in r110_yml
          and "NSLocationAlways" not in r110_plist
          and "NSLocationWhenInUseUsageDescription" in r110_yml
          and "NSLocationWhenInUseUsageDescription" in r110_plist
          and "<string>location</string>" not in r110_plist,
          "R110①: Seal 只允许虚拟定位读回使用前台定位权限，不能声明定位后台模式")
    check("使用虚拟定位时，Seal 在前台读取设备的精确位置" in r110_privacy
          and "后台自动续签并授予权限时使用" not in r110_privacy,
          "R110②: 隐私政策必须说明前台定位读回，禁止为后台续签使用定位")
    check("locationKeepAlive" not in r110_container
          and "LocationKeepAliveService" not in r110_container
          and not (ROOT / "Seal/Infrastructure/Background/LocationKeepAliveService.swift").exists()
          and not (ROOT / "SealTests/Background/LocationKeepAliveTests.swift").exists(),
          "R110③: AppContainer、服务源码和对应测试不得保留已删除的定位保活")
    check("locationKeepAlive" not in r110_app
          and "LocationKeepAliveService" not in r110_app
          and "locationKeepAlive" not in r110_intent
          and "LocationKeepAliveService" not in r110_intent,
          "R110④: App 启动与快捷指令续签不得重新接入定位保活")

    # 所有分发 IPA 和 CI Release 编译门必须共用同一套 Release xcodebuild 参数；
    # 分发包再经统一 IPA 脚本落在唯一更新包目录并带哈希名。
    ios_fast = load(".github/workflows/ios-fast.yml")
    release_build_helper = load("Scripts/lib/xcode-build.sh")
    ipa_build_script = load("Scripts/build-unsigned-ipa.sh")
    check("seal_xcodebuild_release()" in release_build_helper
          and '-configuration Release' in release_build_helper
          and 'SWIFT_OPTIMIZATION_LEVEL = -O' in load("Config/Release.xcconfig")
          and 'source Scripts/lib/xcode-build.sh' in ipa_build_script
          and 'seal_xcodebuild_release "$repo_root"' in ipa_build_script,
          "Build: package and compile gates must share the optimized Release xcodebuild helper")
    ios_workflow = load(".github/workflows/ios.yml")
    check('source Scripts/lib/xcode-build.sh' in ios_workflow
          and 'seal_xcodebuild_release "$PWD"' in ios_workflow,
          "CI: Release compile gate must call the shared Xcode build helper")
    check('main_seed_entitlements="$work_dir/SealSeed.entitlements"' in ipa_build_script
          and 'seed_entitlements "Seal" "$main_seed_entitlements"' in ipa_build_script
          and 'seed_entitlements "PlugIns/SealLiveActivity.appex/SealLiveActivity" "$widget_entitlements"' in ipa_build_script
          and 'seed_entitlements "PlugIns/BoxLiveProcess.appex/BoxLiveProcess" "$liveprocess_seed_entitlements"' in ipa_build_script
          and 'seed_entitlements "PlugIns/SealTunnel.appex/SealTunnel" "$tunnel_seed_entitlements"' in ipa_build_script
          and "SealKeychainAccessGroupPolicy.validatedMergedGroups(" in load(
              "Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
          and "SealKeychainAccessGroupPolicy.validatedMergedGroups(" in load(
              "Seal/Core/Signing/SigningCoordinator.swift"),
          "Box keychain: main app and BoxLiveProcess must seed Box groups and both Seal signing paths must merge them after running groups, failing closed when the credential group is unauthorized")
    check("SEAL_BUILD_NUMBER=" in ios_fast
          and "bash Scripts/verify-ipa.sh\n" in ios_fast
          and "build/Seal 更新包/Seal-*.ipa" in ios_fast
          and "SEAL_IPA_CONFIGURATION=Debug" not in ios_fast,
          "CI: Fast IPA must use the optimized Release build and canonical package folder")

    # ensure-rustbridge 以 xcframework 内的 .source-fingerprint 判定能否复用。
    # 只缓存 target/ 会让每个新 runner 都因指纹缺失而重建并扫描整个静态库。
    rust_cache_inputs = (
        load(".github/workflows/ios.yml"),
        load(".github/workflows/ios-release.yml"),
        ios_fast,
    )
    check(all("Vendor/Minimuxer/RustBridge/lib/RustBridge.xcframework" in workflow
              and "'Vendor/Minimuxer/RustBridge/src/**'" in workflow
              for workflow in rust_cache_inputs),
          "CI: every iOS Rust cache must preserve the matched xcframework and key it by Rust sources")

    # ── 外围专项：供应链（GitHub Action 必须钉到 commit SHA）──────────────
    # actions/cache@v5 这类浮动 major tag 可以被上游移动指向任意代码 ——
    # 只要上游账号或仓库被入侵，CI 就会执行攻击者的代码，并拿到发布用的凭据。
    # 必须钉到 40 位 commit SHA（保留 `# v5` 注释便于人读与 Dependabot 识别）。
    # 注意：@v6.0.2 这种精确到 patch 的标签不在禁止之列（风险远低于 @vN）。
    floating_actions = []
    for name in ("ios.yml", "ios-release.yml", "ios-fast.yml", "pairing-assistant.yml"):
        for line in load(".github/workflows/" + name).splitlines():
            stripped = line.strip()
            if not stripped.startswith("uses:") or "@" not in stripped:
                continue
            ref = stripped.split("@", 1)[1].strip().split()[0]
            if ref.startswith("v") and ref.count(".") == 0:
                floating_actions.append(name + " -> " + stripped)
    check(not floating_actions,
          "Supply chain: GitHub Actions must be pinned to a commit SHA ("
          + " | ".join(floating_actions) + ")")

    parser = load("Seal/Core/Import/IPAParserService.swift")
    check("nestedData" not in parser and 'code: "SEAL-IPA-101b"' in parser,
          "Import: nested wrappers must not be buffered or committed as inner IPAs")
    ipa_import_tests = load("SealTests/Import/IPAParserServiceTests.swift")
    ipa_parser = strip_comments(parser)
    ipa_path_policy = strip_comments(load("Seal/Core/Import/IPAArchivePathPolicy.swift"))
    signing_workspace = strip_comments(load("Seal/Infrastructure/Signing/SigningWorkspace.swift"))
    check("IPAArchivePathPolicy.selectEncoding(" in ipa_parser
          and "pathEncoding.path(for: entry)" in ipa_parser
          and "IPAArchivePathPolicy.selectEncoding(" in signing_workspace
          and "return entry.path(using: .utf8)" in ipa_path_policy
          and "func importsUTF8ExecutablePathWhenZIPFlagIsMissing()" in ipa_import_tests
          and "clearUTF8FilenameFlag(in: url)" in ipa_import_tests,
          "R121: IPA 的 ZIP 路径必须统一按 UTF-8 解码，并覆盖标志位缺失的中文主程序导入")
    validator = load("Seal/Infrastructure/Installation/SignedArtifactValidator.swift")
    check('guard let executableName = plist["CFBundleExecutable"]' in validator
          and "$0.uncompressedSize > 0" in validator,
          "R12: executable declaration and nonempty file must be required")
    operation = load("Seal/Application/OperationCoordinator.swift")
    check("guard Task.isCancelled == false else { return nil }" in operation,
          "Operation: cancelled waiters must not acquire a lease")
    apps = load("Seal/Features/Apps/AppsViewModel.swift")
    retry = section(apps, "func refreshFailedItems()", "func cancelBatchRefresh()")
    check("startBatchRefresh()" not in retry,
          "R10: failed-only retry must never silently rerun every app")

    # 证书页允许手动撤销「非本机在用」证书（真实永久删除），但不提供批量清理入口。
    # 撤销必须被 `nonLocalCertificates` 用 `CertificateRevocationImpact.isLocalCertificate`
    # 挡在本机在用证书之外（误删本机在用证书会让签名身份失效，2026-09-14 真机踩到）。
    ui = load("Seal/Features/Settings/SigningCertificateSettingsView.swift")
    check("prepareCertificateCleanup" not in ui,
          "Copy: certificate page must not expose batch cleanup entry")
    check("nonLocalCertificates(account: account)" in ui
          and "CertificateRevocationImpact.isLocalCertificate(" in ui,
          "Copy: manual revoke must exclude the local in-use certificate")

    # 证书清理（一个 Apple ID 本机只留一张可用证书）：
    # 撤销不可逆，候选判定与执行各有硬约束。
    cleanup_policy = load("Seal/Core/Signing/CertificateCleanupPolicy.swift")
    check("if normalizedLocalUsable.contains(serial)" in cleanup_policy,
          "Cleanup: keyful check must use normalized serial set")
    inspector = load("Seal/Infrastructure/Installation/DeviceProfileInspector.swift")
    check("removeProvisioningProfile" not in inspector,
          "Cleanup: device profile inspection must be read-only")
    check("return parsed > 0 ? serials : nil" in inspector,
          "Cleanup: unparseable dump must mean unverified, not empty")
    reference_scan = section(inspector, "static func referencedCertificateSerials(",
                             "private static func readReferencedCertificateSerials")
    check("DeviceProfileNativeCall.perform(" in reference_scan
          and "seconds: BlockingCall.queryTimeoutSeconds" in reference_scan,
          "Cleanup: device profile reference scan must use the shared bounded native-call gate")
    profile_native_call = section(
        load("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift"),
        "static func perform<T: Sendable>(",
        "private struct DeviceProfileNativeCallUnavailable"
    )
    check("BlockingCall.bounded(" in profile_native_call
          and "cancelsWorkOnTimeout: false" in profile_native_call
          and "await gate.finish(probeID: probeID)" in profile_native_call
          and "releaseDeviceSessionLeaseAfterNativeCall" in profile_native_call,
          "Cleanup: shared device native-call gate must retain its lease until non-cancellable FFI returns")
    settings_vm = load("Seal/Features/Settings/SettingsViewModel.swift")
    cleanup_exec = section(settings_vm, "func executeCertificateCleanup(",
                           "private func persistCreatedCertificate(")
    check("fetchInventory" in cleanup_exec and "freshPlan.revocable.filter" in cleanup_exec,
          "Cleanup: revoke must re-verify against a fresh remote listing")
    check(cleanup_exec.index("createLocalCertificate") > cleanup_exec.index("for certificate in targets"),
          "Cleanup: revoke all before creating the replacement")
    inv = load("Seal/Infrastructure/Signing/ApplePortalInventoryService.swift")
    check("hasLocalPrivateKey: localP12SerialNumbers.contains(" in inv,
          "Cleanup: hasLocalPrivateKey must consider every stored P12, not only the current one")
    local_p12_inventory = section(inv, "let localP12Data =", "let certificateSnapshots =")
    check("Task.detached(priority: .utility)" in local_p12_inventory
          and "ALTCertificate(p12Data: p12, password: nil)" in local_p12_inventory,
          "Cleanup: P12 inventory parsing must not block the shared Apple Portal actor")

    # 正常签名不做预清理；清理只能留在首次签名失败后的回退中。
    sign_coordinator = load("Seal/Core/Signing/SigningCoordinator.swift")
    normal_sign_entry = section(sign_coordinator, "let preferredIconData: Data?", "let portalResult: PortalSigningResult")
    check("autoCleanOrphanCertificatesIfPossible(" not in normal_sign_entry,
          "Certificate cleanup must not block normal signing before portal.sign")

    # 签名/续签中的孤儿证书自动清理：撤销不可逆，约束必须硬守护。
    coord = load("Seal/Core/Signing/SigningCoordinator.swift")
    check("SEAL-CERT-204a" in coord and "SEAL-CERT-204c" in coord and "SEAL-CERT-204d" in coord,
          "Auto-cleanup: trigger must cover quota, missing-key and stale-binding errors only")
    # 名额满有两条平行归类路径（204a 文案归类 / 204b isCertificateLimitError 归类），
    # 漏挂 204b 会让真机撞上限时无感清理完全不触发（2026-09-14 真机踩到）。
    trigger_fn = section(coord, "static func isOrphanCertificateBlocking", "\n    }")
    check('failure.code == "SEAL-CERT-204b"' in trigger_fn,
          "Auto-cleanup: trigger must also cover SEAL-CERT-204b (isCertificateLimitError path)")
    check("let deviceReferenced = await DeviceProfileInspector.referencedCertificateSerials("
          in coord
          and "using: operationCoordinator" in coord,
          "Auto-cleanup: must consult device profile inspector")

    # profile-only 路径不能在新 profile 注入前额外 dump 旧清单：它只写诊断日志，
    # 超时后同步 FFI 仍在跑，会与同轮注入争用设备会话。真正安全边界是注入后读回本轮身份。
    profile_only_installer = load(
        "Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift"
    )
    profile_only_readback = section(
        profile_only_installer,
        "func installAndVerify(",
        "private func inject("
    )
    check("ProfileOnlyIdentityVerifier.verify(" not in coord
          and "DeviceProfileInspector.containsProfile(" not in coord
          and "await DeviceProfileInspector.containsProfiles(" in profile_only_readback
          and "onNativeCompletion:" in profile_only_readback
          and "nativeProfileOperationDidComplete()" in profile_only_readback,
          "R129: profile-only must skip the redundant preflight dump and retain exact post-injection readback")
    profile_only_injection = section(
        profile_only_installer,
        "private func inject(",
        "private func nativeProfileOperationDidComplete()"
    )
    check("onNativeCompletion:" in profile_only_readback
          and "onNativeCompletion:" in profile_only_injection
          and "onWorkNeverStarted: {\n"
              "                await gate.finish(probeID: probeID)\n"
              "                await releaseOperationLease()\n"
              "                await onNativeCompletion()\n"
              "            }" in profile_native_call,
          "R130: cancelled profile FFI that never starts must release its native-operation lease")
    check("enforceFreeAccountInstallLimit" not in coord
          and "bypassFreeAccountDeviceLimit" not in coord,
          "Install: only an explicit iOS rejection may report the device application limit")
    # R79: 「导入新版 → 覆盖更新已安装应用」必须真的复用那条记录（2026-09-25 用户反馈）。
    #
    # 用户报「新导入的话就在待签页，覆盖更新安装就到已签名」。根因是 `ImportWorkflow.commit`
    # 里 `existing` 被**硬编码成 nil** ⇒ 每次导入都新建一条待签名记录；而新记录又会从
    # `preferenceSource` 继承同一条已安装记录的 `mappedBundleIdentifier`，签名时与那条
    # 记录争同一个身份被 `SEAL-BUNDLE-004` 拦下（用户同时报「同 Bundle ID 冲突」）。
    #
    # 覆盖更新是**破坏性操作**（替换记录 + 换掉 IPA 文件），所以下面每一条都必须钉住：
    # 候选只认已安装的第三方记录、核对导入包身份、提交前按 id 复核、
    # 保留签名身份、清空旧签名产物、文件目录键与记录 id 一致。
    policy = load("Seal/Core/Import/ImportReplacementPolicy.swift")
    check("record.isSeal == false" in policy and "record.belongsInInstalledList" in policy,
          "Import: 覆盖更新候选必须是已安装的第三方记录")
    check("normalizedBundleIdentifier(record.originalBundleIdentifier) == target" in policy,
          "Import: 覆盖更新必须按原始 Bundle ID 匹配未重签的包")
    check("candidate.id == appID" in policy,
          "Import: 替换目标必须按 id 复核后才执行")
    check("guard target.isEmpty == false else { return nil }" in policy,
          "Import: 空 Bundle ID 不得匹配任何记录")

    workflow = load("Seal/Core/Import/ImportWorkflow.swift")
    overwrite = section(workflow, "private static func makeInstalledUpdateRecord(", "\n    }")
    check("state: .imported," in overwrite,
          "Overwrite: 覆盖更新必须建新的待签名记录")
    check("mappedBundleIdentifier: existing.mappedBundleIdentifier," in overwrite
          and "accountID: existing.accountID," in overwrite,
          "Overwrite: 覆盖更新必须保留签名身份")
    # 2026-10-09 重设计：新记录是全新的待签名记录，没有旧签名产物需要清空
    check("replacesInstalledAppID: existing.id" in overwrite,
          "Overwrite: 覆盖更新必须标记被替换的已安装记录")
    check("signedIPARelativePath: nil," in overwrite
          and "signedIPASHA256: nil," in overwrite
          and "signedArtifactStatus: nil," in overwrite,
          "Overwrite: 覆盖更新必须清空旧版签名产物")
    check("if let existing, existing.belongsInInstalledList {" in workflow
          and "return makeInstalledUpdateRecord(" in workflow,
          "Overwrite: 已安装记录必须走覆盖更新分支")
    # 文件目录键必须与记录 id 一致：`AppFileStore` 用 appID 同时决定 `Apps/<appID>/`
    # 目录名与写进记录里的相对路径（`Original.ipa` / `Signed.ipa`）。不一致时签名阶段
    # 会去一个不存在的目录取包 —— 覆盖更新**必然**失败。
    # 2026-10-09 重设计：覆盖更新用新 ID（newRecordID），不再复用旧 ID。
    check("let commitAppID = isPendingUpdate ? newRecordID" in workflow,
          "Overwrite: 文件目录键必须与记录 id 一致")
    # 默认仍必须是「新建」：同一个 IPA 导入多个副本、用不同 Bundle ID 分别签名后同时
    # 安装，是仓库刻意保留的路径（那条路径上的记录全是待签名状态）。
    check("case .newRecord: existing = nil" in squash(workflow),
          "Import: 默认提交目标必须仍是新建记录")
    check("await commit(draft, target: retryTarget)" in workflow
          and "retryTarget = target" in workflow,
          "Import: 重试必须沿用用户已确认的提交目标")
    check("guard let runningSealBundleIdentifier," in workflow
          and "ImportReplacementPolicy.normalizedBundleIdentifier(parsed.bundleIdentifier)" in workflow,
          "Import: Seal 自更新兜底必须比对运行中 Bundle ID")
    check("runningSealBundleIdentifier: Bundle.main.bundleIdentifier"
              in load("Seal/Application/AppContainer.swift"),
          "Import: Seal 自更新必须有「导入的就是运行中的 Seal」兜底")

    view_model = load("Seal/Features/Apps/AppsViewModel.swift")
    check("ImportReplacementPolicy.installedReplacementCandidate(" in view_model,
          "Import: 导入流程必须检测覆盖更新候选")
    check("importReplacementCandidate.map { .replaceInstalled(appID: $0.id) } ?? .newRecord"
              in view_model,
          "Import: 提交目标必须由确认页的选择决定")
    # 复核不过会**安全回落**成新建（结果又回到待签名页）⇒ 成功与回落都必须留痕，
    # 否则「点了覆盖更新却回到待签页」在日志里完全看不见。
    check('code: "SEAL-IPA-212"' in view_model and 'code: "SEAL-IPA-213"' in view_model,
          "Import: 覆盖更新的成功与回落都必须留痕")

    confirmation = load("Seal/Features/Import/ImportConfirmationView.swift")
    check("if isOverwriteUpdate {" in confirmation and '"新建副本（不覆盖）"' in confirmation,
          "Import: 覆盖更新必须给用户「新建副本」出口")
    check('accessibilityIdentifier("import-summary-overwrite")' in confirmation,
          "Import: 确认页必须显示覆盖更新的对象与版本变化")
    check("onCreateCopy: { Task { await viewModel.confirmImportAsNewRecord() } }"
              in load("Seal/Features/Apps/AppsRootView.swift"),
          "Import: 确认页的「新建副本」必须接到新建路径")
    check("func findsInstalledRecordForSameOriginalBundleIdentifier()"
              in load("SealTests/Import/ImportReplacementPolicyTests.swift"),
          "Import: 覆盖更新判据的关键单测必须仍在")

    auto_cleanup = section(coord, "private func autoCleanOrphanCertificatesIfPossible(",
                           "func installSignedArtifact(")
    check("guard let inventory = try? await inventoryService.fetchInventory(" in auto_cleanup,
          "Auto-cleanup: decisions must use a fresh remote listing, never cache")
    check("guard plan.revocable.isEmpty == false else {" in auto_cleanup
          and "guard revokedSerials.isEmpty == false else {" in auto_cleanup,
          "Auto-cleanup: bail out when nothing was or could be revoked")
    cleanup_retry = section(coord,
                            "catch let failure as ImportFailure where Self.isOrphanCertificateBlocking",
                            "account.certificateSerialNumber = portalResult.certificateSerialNumber")
    check("selectedCertificateSerialNumber: nil" in cleanup_retry,
          "Auto-cleanup: retry must drop the revoked binding")

    # Seal 自保护（前置清理绝不碰 Seal 真实签名证书）：
    # 签其他 App 时前置清理如果撤了 Seal 的真实签名证书（比如覆盖安装 keychain 丢私钥后，
    # Seal 正用一张无私钥证书跑着），Seal 下次启动就「不再可用」直接变砖。
    # makePlan 必须只认真实 CMS 签名者（sealActualSignerSerialNumber + identityConfidence），
    # 真实签名者读不出来时整份计划必须 blocked（一张都不撤）。
    check("sealActualSignerSerialNumber" in cleanup_policy
          and "identityConfidence" in cleanup_policy
          and "static func blocked(reason: String)" in cleanup_policy
          and "serial == normalizedSealSigner" in cleanup_policy,
          "Seal self-protection: makePlan must protect the actual CMS signer and block when unknown")
    check("installedIdentity" in auto_cleanup
          and "sealActualSignerSerialNumber: sealActualSigner" in auto_cleanup,
          "Seal self-protection: auto cleanup must pass Seal's actual signer from installedIdentity")

    # Seal 自保护（注册/结算时只能以运行包主程序的真实 CMS 签名者为准）：
    # 描述文件授权证书列表不等于实际签名者；身份读取失败时保留既有记录，
    # 绝不回退到 profile 授权列表（2026-09-15 真机确认误撤会变砖）。
    registrar = load("Seal/Core/Renewal/SelfAppRegistrar.swift")
    check("metadata.installedIdentity?.mainTarget?.signerSerialNumber" in registrar
          and "metadata.certificateSerialNumbers.first" not in registrar,
          "Seal self-protection: registrar must use the actual CMS signer, never the profile-authorized list")
    metadata = load("Seal/Core/Renewal/SelfAppMetadata.swift")
    check("certificateSerialNumbers: profileDetails?.certificateSerialNumbers" in metadata,
          "Seal self-protection: SelfAppMetadata must read certificateSerialNumbers from profile")

    # Seal 自保护（所有证书清理路径都必须只相信真实 CMS 签名者）：
    # 描述文件授权列表可能包含并未实际签名的证书，DB 记录可能是旧值；
    # 两处协调器路径（前置清理 / 用户选择撤销）与设置页两处路径（分析 / 执行）
    # 都必须从 installedIdentity 读真实签名者；签名者无法安全确认时整体停止。
    check("SelfAppMetadata.installedIdentitySnapshot()" in coord
          and ("runningIdentity?.isComplete == true" in coord
               or "runningIdentity.canSafelyIdentifySigners" in coord
               or "runningIdentity?.canSafelyIdentifySigners == true" in coord),
          "Seal self-protection: coordinator paths must read the actual CMS signer identity")
    check("SelfAppMetadata.installedIdentitySnapshot()" in settings_vm
          and ("runningIdentity?.isComplete == true" in settings_vm
               or "runningIdentity.canSafelyIdentifySigners" in settings_vm
               or "runningIdentity?.canSafelyIdentifySigners == true" in settings_vm),
          "Seal self-protection: settings paths must read the actual CMS signer identity")
    # 证书候选读取必须核验运行中 Seal 的真实 CMS 身份。
    revoke_keyless = section(coord, "func certificateSacrificeCandidates(",
                             "func revokeKeylessCertificateAfterConfirmation(")
    check("SelfAppMetadata.installedIdentitySnapshot()" in revoke_keyless
          and "SEAL-CERT-230" in revoke_keyless,
          "Seal self-protection: certificate picker must stop when the actual signer is unreadable")
    app_container = strip_comments(load("Seal/Application/AppContainer.swift"))
    check("await SelfAppMetadata.loadCurrentAsync()" in app_container
          and "SelfAppMetadata.current()" not in app_container,
          "R128: app startup must not synchronously parse Seal CMS/profile metadata on MainActor")
    # 危险推断已被根除：描述文件授权列表首项 / 运行包授权集合不得再用于保护决策。
    for path in ("Seal/Core/Signing/SigningCoordinator.swift",
                 "Seal/Features/Settings/SettingsViewModel.swift",
                 "Seal/Infrastructure/Signing/ApplePortalSigningService.swift"):
        text = load(path)
        check("SelfAppMetadata.current()?.certificateSerialNumbers.first" not in text
              and "runningSealSerials" not in text,
              f"Seal self-protection: profile-based signer inference must be gone in {path}")
    # 接管/轮换决策（运行时实现 `SigningCertificateMaterialPolicy.rotationCandidates`）：
    # 可复用的证书永不轮换；运行中 Seal 的证书排**最后**但仍是候选——把它排除
    # 会让免费账号永久死锁（2026-09-26，构建 47，见 R84⑥）。
    # （原验收规格副本 CertificateTakeoverPolicy 已于 2026-10-23 删除：
    # MJ 裁定死代码去除，断言直接钉运行时实现，不再维护双份规格。）
    takeover = load("Seal/Core/Signing/SigningCertificateMaterialPolicy.swift")
    check("static func rotationCandidates(" in takeover
          and "case .reusable: return nil" in takeover
          and "isRunningSealCertificate: normalizedRunningSeal.contains(normalized)" in takeover
          and "if candidate.isRunningSealCertificate { return 3 }" in takeover,
          "Takeover: decision policy must cover reuse/create/requestRevocation/blocked and keep "
          "the running Seal signer **last but still a candidate** "
          "(excluding it deadlocks free teams)")
    # 手动撤销（证书页逐张撤销）必须先挡住真实签名者 A；身份不可读时拒绝一切撤销。
    check("CertificateRevocationImpact.isActualSealSigner(" in settings_vm
          and "SEAL-CERT-230a" in settings_vm,
          "Seal self-protection: manual revoke must refuse the actual Seal signer")

    # 自续签事务化结构断言：旧 handoff 模式必须绝迹，单次提交与真实身份读取必须在场。
    forbidden_patterns = {
        "Seal/Core/Signing/SigningCoordinator.swift": [
            "for attempt in 1...2",
            "recoverPendingSelfReplacement",
        ],
        "Seal/Core/Renewal/SelfAppRegistrar.swift": [
            "pendingSelfReplacementRecovery",
            "claimAutomaticRecovery",
        ],
    }
    for path, patterns in forbidden_patterns.items():
        text = load(path)
        for pattern in patterns:
            check(pattern not in text,
                  f"Transaction: forbidden legacy pattern '{pattern}' must be gone in {path}")
    required_patterns = {
        "Seal/Core/Renewal/SelfReplacementTransactionStore.swift": [
            "claimSubmission",
            "alreadySubmitted",
        ],
        "Seal/Infrastructure/Renewal/AppBundleSigningIdentityReader.swift": [
            "checkMachOCodeSignatures",
            "signerNotAuthorizedByProfile",
        ],
    }
    for path, patterns in required_patterns.items():
        text = load(path)
        for pattern in patterns:
            check(pattern in text,
                  f"Transaction: required pattern '{pattern}' missing in {path}")

    # 用户确认盘活（SEAL-CERT-204e）：在用的无钥匙证书绝不静默撤，必须逐张选择并确认。
    check("if case .blockedByInUseKeylessCerts" in cleanup_retry,
          "204e must surface when keyless certificates are still in use")
    # Seal 自签的显式恢复流程允许撤销 Seal 当前证书，但只限用户触发并二次确认；
    # 自动清理仍保护 Seal 当前证书，避免后台静默撤销。
    check("if case .blockedByInUseKeylessCerts" in cleanup_retry
          and ("if app.isSeal {" in cleanup_retry
               or "allowsRevocationPrompt == false" in cleanup_retry),
          "Auto-cleanup fallback for Seal must not show the generic 204e picker")
    check("allowSealSigner" in coord and "isCurrentSealSigner" in coord
          and "mainTarget.signerSerialNumber" in coord,
          "Sacrifice: explicit Seal self-sign recovery must identify and allow its actual signer")
    check("func certificateSacrificeCandidates(" in coord
          and "func revokeKeylessCertificateAfterConfirmation(" in coord,
          "Sacrifice: coordinator must expose fresh candidate listing and single-certificate revoke")
    check("SEAL-CERT-204e" in coord and "SEAL-CERT-204f" in coord,
          "Sacrifice: error codes 204e/204f must stay unique and present")
    check("CertificateCleanupPolicy.sacrificeCandidates(" in coord,
          "Sacrifice: candidates must come from the shared policy")
    check("CertificateCleanupPolicy.isIOSDevelopmentCertificate(name: certificate.certificateName)" in coord
          and 'normalized.contains("apple development")' in cleanup_policy
          and 'normalized.contains("ios development")' in cleanup_policy
          and 'normalized.contains("iphone developer")' in cleanup_policy,
          "Sacrifice: Apple Development and legacy iOS Development certificates may be offered")
    apps_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    check("let currentSeal = await SelfAppMetadata.installedIdentitySnapshot()" in apps_vm
          and "SelfAppMetadata.current(includeIcon: false)" not in apps_vm,
          "R116①: Seal update identity must be read off the UI actor")
    check("allowSealSigner: session.app.isSeal" in apps_vm,
          "Sacrifice: only explicit self-sign recovery may include Seal's signer")
    check("func confirmCertificateSacrificeAndRetry(serialNumber: String)" in apps_vm
          and "CertificateRequestFailurePolicy.recoveryEligibleCodes.contains(failure.code)" in apps_vm,
          "Sacrifice: ViewModel selected-certificate action must be gated on certificate-limit failures")
    recovery_read = section_or_empty(
        coord,
        "let previouslyRevokedSerials: [String]",
        "try await validateAccountSession("
    )
    recovery_store = section_or_empty(
        coord,
        "private func recordCertificateRevocations(",
        "/// 受旧证书影响的已安装应用"
    )
    recovery_merge = section_or_empty(
        coord,
        "let locallyRevokedSerials = await certificateRotationState.snapshot()",
        "guard installAfterSigning else { return app }"
    )
    recovery_after_install = section_or_empty(
        coord,
        "let installed = try await installSignedIPA(",
        "// 自更新的接管确认"
    )
    check("revokedSerialNumbers(for: accountID)" in recovery_read
          and "certificateRecoveryJournal.record(" in recovery_store
          and "locallyRevokedSerials + previouslyRevokedSerials" in recovery_merge
          and "resignAppsAffectedByCertificateRotation(" in recovery_after_install
          and "finishCertificateRecoveryIfComplete(" in recovery_after_install,
          "Sacrifice: persisted revocations must resume affected-app recovery after retry installation")
    progress_view = load("Seal/Features/Apps/SigningProgressView.swift")
    picker_view = load("Seal/Features/Apps/CertificateSacrificePickerView.swift")
    certificate_policy = load("Seal/Core/Signing/CertificateRequestFailurePolicy.swift")
    check("session.app.isSeal ? candidates.filter { $0.isCurrentSealSigner } : candidates" in picker_view,
          "Sacrifice: Seal self-sign must target its current certificate, not unrelated team certificates")
    check('"SEAL-CERT-204b"' in certificate_policy
          and "sacrificeSelectionEligibleCodes" in certificate_policy
          and '"撤销并继续签名"' in progress_view
          and "CertificateSacrificePickerView" in progress_view
          and '"确认撤销并继续签名"' in picker_view
          and "viewModel.confirmCertificateSacrificeAndRetry(serialNumber: serial)" in picker_view,
          "Sacrifice: failure page must show picker and require confirmation before selected revoke")
    check('"SEAL-CERT-204g"' in coord and '"SEAL-CERT-204g"' in progress_view
          and '"重新读取证书"' in progress_view,
          "Sacrifice: stale selection must stop before revoke and return to candidate refresh")

    # recovery 文案不应引导用户离开当前恢复流程，去设置页手动撤销证书。
    manual_revoke_copy = []
    for path in ("Seal/Core/Signing/SigningCoordinator.swift",
                 "Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
                 "Seal/Infrastructure/Signing/ApplePortalSigningService.swift"):
        for line in load(path).splitlines():
            if "recovery:" in line and "撤销" in line and "撤销并继续签名" not in line:
                manual_revoke_copy.append(path + " -> " + line.strip())
    check(not manual_revoke_copy,
          "Copy: recovery must not instruct manual certificate revocation ("
          + " | ".join(manual_revoke_copy) + ")")

    # 版本号与构建号只有 Config/Version.xcconfig 一个来源；Debug 与 Release 继承同一版本。
    version_config = load("Config/Version.xcconfig")
    versions = re.findall(r"(?m)^\s*MARKETING_VERSION\s*=\s*([^\s/]+)", version_config)
    build_versions = re.findall(r"(?m)^\s*CURRENT_PROJECT_VERSION\s*=\s*([^\s/]+)", version_config)
    project_versions = re.findall(r"MARKETING_VERSION:\s*(\S+)", load("project.yml"))
    project_build_versions = re.findall(r"CURRENT_PROJECT_VERSION:\s*(\S+)", load("project.yml"))
    check(len(versions) == 1 and not project_versions,
          "Release: Config/Version.xcconfig must be the only MARKETING_VERSION source")
    check(len(build_versions) == 1 and not project_build_versions,
          "Release: Config/Version.xcconfig must be the only CURRENT_PROJECT_VERSION source")
    check('#include "Version.xcconfig"' in load("Config/Base.xcconfig")
          and 'SWIFT_OPTIMIZATION_LEVEL = -O' in load("Config/Release.xcconfig")
          and 'SWIFT_COMPILATION_MODE = wholemodule' in load("Config/Release.xcconfig")
          and 'SWIFT_OPTIMIZATION_LEVEL = -Onone' in load("Config/Debug.xcconfig"),
          "Build: all targets must share canonical versions; distribution uses optimized Release")
    for workflow in ("ios.yml", "ios-release.yml"):
        text = load(".github/workflows/" + workflow)
        check("inputs.publish_release == true" in text
              and re.search(r"publish_release:[\s\S]*?default: false", text) is not None,
              workflow + ": publishing must be explicit and default off")
        publish_body = strip_yaml_comments(text)
        if workflow == "ios.yml":
            check(re.search(
                r"\n  publish-release:[\s\S]{0,600}?\n    if: github\.event_name == 'workflow_dispatch' "
                r"&& inputs\.publish_release == true",
                publish_body) is not None,
                workflow + ": publish must remain manually gated; push runs CI only")
            check('gh release view "$TAG" --repo 3188447354/MJorb-0.1.0' in publish_body
                  and "Bump MARKETING_VERSION" in publish_body,
                  workflow + ": duplicate release tags must require a version bump")
        else:
            check(re.search(
                r"\n  publish-release:[\s\S]{0,600}?\n    if: github\.event_name == 'workflow_dispatch' "
                r"&& inputs\.publish_release == true",
                publish_body) is not None,
                workflow + ": fast release workflow must remain manually gated")
        check('${TAG#v}' in text and '!= "$VER"' in text,
              workflow + ": release tag must match built IPA version")

    # ── R111：发布成功后必须自动同步官网（2026-09-30）────────────────────────────
    # 官网 `ios.sealsign.eu.cc` 是**静态站**：前端只在清单加载失败时才调同步接口 ⇒
    # 清单一旦存在就**永不自动刷新** ✗ —— 实测 2026-09-20 到 09-30 官网一直停在旧版本，
    # 靠人工发现后手调接口才补上（用户 2026-09-30 问「为什么我这里面没有更新为最新的」）。
    # ⇒ 两个发布档都必须在 `gh release create` **之后**自动调一次同步接口。
    #
    # ⚠️ 断言**不能**直接对整份 YAML 做 `in`：一句注释就能满足它 ✗
    #（与 R85⑦ / R89⑤ 同族）⇒ 先 `strip_yaml_comments()` 再判，且判据写成「赋值语句」
    # 这种代码形态（`SITE_SYNC_URL="…"`），不要只判裸 URL ✓。
    # ⚠️ 判据还必须**逐个落在步骤体上**：`continue-on-error` / `sleep` 这类串在别处也可能
    # 出现，对整份文件 `in` 会失去判别力（`step` 为空串时全部断言失败 ✓）。
    site_sync_url = 'SITE_SYNC_URL="https://ios.sealsign.eu.cc/api/update.php?action=sync"'
    for name in ("ios.yml", "ios-release.yml"):
        body = strip_yaml_comments(load(".github/workflows/" + name))
        # 先切出 `publish-release` job（两个发布档里它都是最后一个 job ⇒ 切到文件末尾即可）。
        job = body.split("\n  publish-release:", 1)
        publish_job = job[1] if len(job) == 2 else ""
        parts = publish_job.split("- name: Sync official site changelog", 1)
        step = parts[1] if len(parts) == 2 else ""
        # 排序判据：同步调用必须在 `gh release create` **之后**、且在发布 job 里**只出现一次**
        #（写在前面的形态实测过：会把「上一版」同步上去）。
        before_create = publish_job.split('gh release create "$TAG"', 1)
        check(len(job) == 2
              and len(parts) == 2
              and len(before_create) == 2
              and site_sync_url not in before_create[0]
              and before_create[1].count(site_sync_url) == 1,
              "R111①: `" + name + "` 的官网同步步骤必须放在 `publish-release` 里、排在 "
              "`gh release create` **之后** ✗ —— 排在前面会同步到上一版；"
              "且步骤名必须叫 `Sync official site changelog`（守卫按步骤名定位）")
        check(site_sync_url in step
              and "curl --fail --silent --show-error --max-time 120 -X POST" in step,
              "R111②: 官网同步必须真的 POST 同步接口 ✗ —— 官网是静态站，前端只在清单加载失败时"
              "才同步 ⇒ 不显式调用就会一直停在旧版本（2026-09-20 → 09-30 实际发生过）")
        check("continue-on-error: true" in step and "::warning::" in step,
              "R111③: 官网同步失败必须**只告警、不阻断发布** ✗ —— 包已经发出去了，把 job 标红会让"
              "「发布成功」看起来像「发布失败」；但也不能静默 ⇒ 必须留 `::warning::` 注解")
        check("for attempt in 1 2 3; do" in step and "sleep 15" in step,
              "R111④: 官网同步必须有重试与退避 ✗ —— 服务端要拉 GitHub **未认证** API"
              "（60 次/小时/IP），限流属于**瞬时**失败，一次失败就放弃会让官网悄悄停在旧版本")
        check('if [ "${PRERELEASE:-false}" = "true" ]; then' in step,
              "R111⑤: 预发布必须跳过官网同步 ✗ —— 预发布不进 `releases/latest`，"
              "同步只会白跑一趟")

    # UI 回归已从 build-package 拆成独立的 swift-regression job。它一旦脱离发布依赖，
    # 发布就可能在回归尚未跑完时把包发出去。测试失败原因必须能直接看到（GitHub 原始日志要登录，
    # 注解不用），否则只会留下「exit 65」这种无法定位的失败。
    ios = load(".github/workflows/ios.yml")
    check(re.search(r"\n  publish-release:[\s\S]{0,600}?\n    needs: \[[^\]]*swift-regression", ios) is not None,
          "ios.yml: publish must wait for the swift-regression gate")
    check("tee build/TestLog.txt" in ios and "::error::" in ios,
          "ios.yml: test failures must be surfaced as annotations")

    # 任何构建 App 的 job 都必须先跑 ensure-rustbridge.sh：本仓允许预编译 RustBridge.xcframework
    # 落后于 Rust 源码（脚本按源码指纹当场重编）。漏跑就会链接到缺符号的旧库，
    # 报一堆 `_rust_bridge_*` undefined symbols —— 2026-09-14 拆分 job 时真实踩到。
    check("ensure-rustbridge.sh" in section(ios, "\n  build-package:", "\n  swift-regression:"),
          "ios.yml: build-package must run ensure-rustbridge.sh")
    check("ensure-rustbridge.sh" in section(ios, "\n  swift-regression:", "\n  signer-tests:"),
          "ios.yml: swift-regression must run ensure-rustbridge.sh")
    # ⚠️ **区段止标记是 `\n  signer-tests:`** ✗ —— 本 job 2026-09-19 由 `rork-sign-tests`
    # **改名而来** ✓（签名器换成上游 `SideSign` + `CodeSignKit` 后，
    # `Vendor/rork-sign` 整个目录已删除 ✗）。改 job 名时**必须同步改这里**，
    # 否则 `section()` 找不到标记 ⇒ 整轮守卫**带 Python 栈崩掉** ✗（R09c 同款）。
    check("\n  signer-tests:" in ios,
          "R56: `ios.yml` 必须保留**签名内核的独立回归门**（`signer-tests`）✗ —— "
          "它测的是上游 `CodeSignKit`（Mach-O 签名 / CodeDirectory / CodeResources / "
          "签名校验 ✓）；删掉它等于「换签名器之后没有任何回归网」✗")
    check("working-directory: Vendor/CodeSignKit" in ios
          and "working-directory: Vendor/SideSign" in ios
          and "working-directory: Vendor/rork-sign" not in ios,
          "R56: `signer-tests` 必须同时覆盖正在交付的 `CodeSignKit` 与 Seal 实际调用的 "
          "`SideSign` 签名准备边界 ✗ —— job 名还在却把目录指向已删的 `rork-sign`，或漏掉 "
          "SideSign 的 entitlement 规范化回归，都会留下看似有门禁、实际没测到的空洞 ✗")

    # R61: **就绪探测不许用 15 秒的设备轮询预算**（2026-09-20 真机，构建 184）✗
    #
    # 症状：iOS 17.0–17.3.1（lockdown 路径）配对后界面停在「验证中」**十几分钟**
    # 没有任何结论（真机日志：12 分钟后既无成功行、也无失败行）—— 用户会直接判成死机 ✗。
    #
    # 根因：`MinimuxerInstallChannel.diagnose()` 的设备探测是 `for attempt in 0..<36`
    # ＋ 500ms 睡眠（**设计意图 = 给 RSD 握手约 18 秒**），但每轮里的
    # `Minimuxer.ready()` / `fetchUDIDDetailed()` 都要走 `Device.getFirstDevice()`，
    # 而它默认轮询 `deviceFetchTimeoutMs`（**15 秒**）才抛 `NoDevice`
    # ⇒ 36 轮 × 15 秒 ≈ **9 分钟**（两个调用都轮询则 ≈18 分钟）；
    # 而且**设备不可达时每轮都走满** —— 最坏路径恰好是最常见的那条 ✗✗。
    #
    # ⇒ 四条判据，缺一不可：
    #   ① 存在**专用**的短预算常量且 ≤ 2000ms；
    #   ② `getFirstDevice` 可**显式传预算**（默认值仍必须是 15 秒 —— 一次性路径要用它）；
    #   ③ `ready()` 与 `fetchUDIDDetailed()` 两个探测点都**显式**传短预算；
    #   ④ `ready()` 里**便宜判据在前**：`getFirstDevice()` 必须出现在那个逻辑与 guard
    #      **之后**（原实现无条件先跑它 ⇒ 隧道没通时每轮白等 15 秒 ✗）。
    #
    # ⚠️ **只查「传了短预算」会被骗** ✗：把上游写法（无条件先 `getFirstDevice()`）
    # 和短预算**同时**留在文件里，③ 照样绿，而每轮仍然白等 15 秒 ✓
    # ⇒ ④ 必须按**下标顺序**判 ✓（变异锚点就改这个顺序 ✓）。
    probe_budget_match = re.search(
        r"public static let probeDeviceFetchTimeoutMs: UInt16 = (\d+)",
        load("Vendor/Minimuxer/Sources/Constants.swift"),
    )
    minimuxer_source = load("Vendor/Minimuxer/Sources/Minimuxer.swift")
    ready_body = squash(section_or_empty(
        minimuxer_source,
        "public static func ready() -> Bool {",
        "public static func setDebug(",
    ))
    detailed_body = squash(section_or_empty(
        minimuxer_source,
        "public static func fetchUDIDDetailed() throws -> String {",
        "public static func testDeviceConnection(",
    ))
    cheap_guard = ("guard deviceConnection, Heartbeat.lastBeatSuccessful, "
                   "Muxer.started, Muxer.usbmuxdReady else")
    probe_call = "try Device.getFirstDevice(timeoutMs: MuxerConstants.probeDeviceFetchTimeoutMs)"
    check(probe_budget_match is not None and int(probe_budget_match.group(1)) <= 2000,
          "R61①: 必须有**专用**的探测预算 `probeDeviceFetchTimeoutMs` 且 ≤ 2000ms ✗ —— "
          "就绪探测不负责等待，等待由外层那 36 轮重试负责 ✓")
    check("timeoutMs: UInt16 = MuxerConstants.deviceFetchTimeoutMs"
          in squash(load("Vendor/Minimuxer/Sources/Device.swift")),
          "R61②: `getFirstDevice` 必须可**显式传预算**，且默认仍是 15 秒 ✗ —— "
          "一次性路径（dump / 安装 / DDI / JIT）没有外层重试，多等是对的 ✓")
    check(probe_call in ready_body and probe_call in detailed_body,
          "R61③: `ready()` / `fetchUDIDDetailed()` 必须显式传**短预算** ✗ —— "
          "它们在 36 轮探测循环里，用默认的 15 秒会让最坏路径变成十几分钟 ✗")
    cheap_at = ready_body.find(cheap_guard)
    check(cheap_at >= 0 and ready_body.find(probe_call) > cheap_at,
          "R61④: `ready()` 里便宜判据必须在 `getFirstDevice()` **之前** ✗ —— "
          "无条件先跑它会让「设备不可达」这条最坏路径每轮白等 15 秒（36 轮 ≈ 9 分钟）✗")

    # R62: iOS 17.0–17.3.1 只支持 Lockdown。这个分支的三个必要条件必须同时存在：
    # ① 文件中是可 pair-verify 的完整 Lockdown 身份，而非只有 UDID 的占位 plist；
    # ② Device/RustAfc/RustInstProxy 指向 Seal 自己监听的 usbmuxd socket；
    # ③ 安装不能误走只接受 RPPairing/RSD 的 Rust 合并入口，而要 AFC + instproxy。
    pairing_store_source = strip_comments(load("Seal/Infrastructure/Pairing/PairingStore.swift"))
    pairing_tests = load("SealTests/Pairing/PairingStoreTests.swift")
    check("static func isCompleteLockdownPairing" in pairing_store_source
          and all(key in pairing_store_source for key in (
              "HostID", "SystemBUID", "HostCertificate", "HostPrivateKey",
              "RootCertificate", "RootPrivateKey"
          ))
          and "func rejectsIncompleteLockdownPairingBeforeRuntimeValidation()" in pairing_tests,
          "R62①: Lockdown 导入必须拒绝缺 pair-verify 身份材料的占位文件")
    muxer_source = strip_comments(load("Vendor/Minimuxer/Sources/Muxer.swift"))
    lockdown_start = section_or_empty(
        muxer_source,
        "if remotePairing {",
        "print(\"[minimuxer] minimuxer has started!\")"
    )
    retarget_at = lockdown_start.find("retargetUsbmuxdAddr()")
    listener_at = lockdown_start.find("Thread.detachNewThread { listenLoop")
    check(retarget_at >= 0 and listener_at > retarget_at,
          "R62②: Lockdown 启动必须先把 USBMUXD_SOCKET_ADDRESS 指向本地监听器")
    channel_source = strip_comments(load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift"))
    transport_body = section_or_empty(
        channel_source,
        "private func installIPAUsingActivePairingTransport(",
        "actor MinimuxerInstallChannel: InstallChannel"
    )
    check("switch pairingInstallTransport(isRemotePairing: Minimuxer.isRemotePairing)" in transport_body
          and "case .remotePairing:" in transport_body
          and "Minimuxer.stageAndInstall" in transport_body
          and "case .lockdown:" in transport_body
          and "Minimuxer.yeetAppAfc" in transport_body
          and "Minimuxer.installIpa" in transport_body
          and "func installationTransportFollowsPairingFileType()" in load("SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift"),
          "R62③: 安装必须按配对类型分流；Lockdown 不得调用 RSD 合并安装入口")
    pairing_view_source = strip_comments(load("Seal/Features/Settings/PairingSettingsView.swift"))
    pairing_view_model_source = strip_comments(load("Seal/Features/Settings/SettingsViewModel.swift"))
    check("func exportData() throws -> Data" in pairing_store_source
          and "_ = try Self.inspect(dictionary)" in pairing_store_source
          and "func pairingFileDataForExport() async -> Data?" in pairing_view_model_source
          and "isPairingExportWarningPresented" in pairing_view_source
          and "fileExporter(" in pairing_view_source
          and "func exportsOnlyTheCanonicalValidatedPairingFile() async throws" in pairing_tests
          and "func refusesToExportWhenNoPairingFileIsStored() async throws" in pairing_tests,
          "R62: pairing export must require a valid canonical record and explicit user confirmation")

    # R63: `Minimuxer.reset()` 里「清 RSD 缓存连接」的判据必须在 `Muxer.reset()` **之前**读
    #（2026-09-21 审计发现）✗。
    #
    # 旧实现写成 `Muxer.reset()` 之后 `if Muxer.isrppairing { RustIdevice.invalidateConnection() }`
    # ⇒ **恒为假**：`Muxer.reset()` 内部的 `teardownLocked()` 已经把 `_isrppairing` 清成
    # `false`，之后再问只能是 false ✗ ⇒ 这条恢复手段**从未执行过**。
    #
    # 后果正是本仓三处注释反复记着的那个失败模式：`Install.resetProvider()` 只清 Swift 侧
    # 对象、**清不掉 Rust 的会话缓存** ⇒ 重试一直复用同一条死连接 ⇒ 真机表现为
    # 「安装静默卡住」（2026-09-17 那 9 分多钟的形态之一）✗。
    #
    # ⚠️ 光断言「有 invalidateConnection」不够 ✗ —— 旧代码也有它，只是永远走不到。
    # ⇒ 必须按**下标顺序**判：读取点要在 `Muxer.reset()` 之前 ✓（R61④ 同款手法）。
    reset_body = squash(section_or_empty(
        strip_comments(minimuxer_source),
        "public static func reset() {",
        "public static func retargetUsbmuxdAddr()",
    ))
    reset_read_at = reset_body.find("let wasRemotePairing = Muxer.isrppairing")
    reset_call_at = reset_body.find("Muxer.reset()")
    check(reset_read_at >= 0
          and reset_call_at > reset_read_at
          and "if wasRemotePairing {" in reset_body
          and "if Muxer.isrppairing {" not in reset_body,
          "R63: 「清 RSD 缓存连接」的判据必须在 `Muxer.reset()` **之前**读 ✗ —— "
          "`Muxer.reset()` 会把 remotePairing 清成 false，之后再问恒为假 ⇒ "
          "`RustIdevice.invalidateConnection()` 永远不执行，重试一直复用死连接 ✗")

    # R64: 批量续签抽屉的轨道必须**复用**单签那条，且批量链路必须真的把
    # 「阶段内可数进度」接进会话（2026-09-21）。
    #
    # 两条各自都是本仓的老病：
    #  ① 「同一条规则两份实现」—— 两个抽屉各算一份格子填充，改一处另一处静默失效；
    #  ② 「只声明依赖不等于接上了」—— `signAndInstall` 有 `onWorkUnits` 形参，
    #     批量调用点不传，轨道那两格就永远退回慢爬，而**界面上没人会发现** ✗。
    batch_track_view = strip_comments(load("Seal/Features/Apps/BatchRefreshView.swift"))
    # 2026-10-04 并行 UI：headline 改为总进度（完成数/总数）+ 阶段分布文案，
    # 不再用单 App 的 5 格轨道（并行时它会撒谎）。因此允许两种形态：
    # - 单项运行时仍可用 SigningStageTrack（复用共用实现）；
    # - 多项并行时用总进度条（completed/total，不碰 bucketFill，不算重复实现）。
    check("SigningStageTrack(" in batch_track_view
          or "totalProgress" in batch_track_view,
          "R64: 批量续签抽屉必须复用共用的 `SigningStageTrack` 或用总进度 ✗ —— "
          "自己再画一条 5 格轨道就等于把 `bucketFill` 抄第二份，两处从此各说各话；"
          "总进度条（完成数/总数）不算重复实现")
    check("SigningProgressBudget" not in batch_track_view,
          "R64: 批量抽屉不许自己算进度数值 ✗ —— 数值只能由共用的轨道视图给出")
    single_track_view = strip_comments(load("Seal/Features/Apps/SigningProgressView.swift"))
    check("SigningStageTrack(" in single_track_view,
          "R64: 单签抽屉也必须经由共用的 `SigningStageTrack` ✗ —— 抽出来却没人用，"
          "等于原地留下第二份实现")

    renewal_source = strip_comments(load("Seal/Core/Renewal/RenewalCoordinator.swift"))
    check("onWorkUnits: { units in" in renewal_source
          and "case appWorkUnits(" in renewal_source,
          "R64: 批量链路必须把阶段内的可数进度转成 `.appWorkUnits` 事件 ✗ —— "
          "不接上，抽屉轨道在「注册 Bundle ID / 申请描述文件」两格仍是按 τ 慢爬")
    batch_session_source = strip_comments(load("Seal/Core/Renewal/BatchRefreshSession.swift"))
    check("SigningWorkUnits.shouldAccept(" in batch_session_source,
          "R64: 批量采信计数必须走共用的 `SigningWorkUnits.shouldAccept` ✗ —— "
          "与单签各写一份「丢弃倒退计数」，改一处另一处不会编译失败")
    check("stageStartedAt = now" in batch_session_source,
          "R64: `advanceStage` 必须记 `stageStartedAt` ✗ —— 没有每阶段起点，"
          "轨道格内的爬动恒等于 0 秒，整条轨道会钉在地板上")

    # R65: 扩展签名拓扑与用户选择必须一致。
    #
    # 普通 IPA 默认共享，只有能力不兼容的扩展单独申请描述文件。
    strategy_source = strip_comments(load("Seal/Core/Signing/AppExtensionProfileStrategy.swift"))
    r65_default = section_or_empty(strategy_source, "static func defaultFor(", "static func profileTopologyEntitlements(")
    r65_full_sign = section_or_empty(portal_source, "private func signOnce(", "private func fetchTeams(")
    check(".sharedMainProfile" in r65_default and ".independentProfiles" not in r65_default
          and "extensionProfileStrategy: .sharedMainProfile," in r65_full_sign,
          "R65①: 全部应用默认共享，完整重签按实际权限重新分配，不得按应用名称强制独立 ✗")
    check("return [originalMainBundleID: mappedMainBundleID]" in strategy_source
          and "return mappings" in strategy_source,
          "R65②: 共享策略只创建主 App ID，独立策略保留每个目标 ✗")
    check("return mappedMainBundleID" in strategy_source and "return signedBundleID" in strategy_source,
          "R65③: 共享描述文件必须按主 App 校验，独立描述文件按各自目标校验 ✗")

    app_record_source = strip_comments(load("Seal/Core/Apps/AppRecord.swift"))
    effective_body = section_or_empty(
        app_record_source,
        "var effectiveExtensionProfileStrategy: AppExtensionProfileStrategy {",
        "\n    var requiresLockedSigningIdentity",
    )
    check("if let extensionProfileStrategy" in effective_body
          and "isLiveContainer: isLiveContainer" in effective_body,
          "R65④: 已记录或用户明确选择的策略必须优先，默认策略必须识别 LiveContainer ✗")

    portal_source = strip_comments(load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift"))
    r65_ipa_topology = section_or_empty(
        portal_source,
        "        let detectedIndependentBundleIdentifiers: Set<String>",
        "        guard portalMappings[originalMainBundleID] == mappedMainBundleID"
    )
    check("AppExtensionProfileStrategy.independentBundleIdentifiers(" in r65_ipa_topology
          and "let independentExtensionBundleIdentifiers = detectedIndependentBundleIdentifiers" in r65_ipa_topology
          and "independentBundleIdentifiers: independentExtensionBundleIdentifiers" in r65_ipa_topology,
          "R65⑤: 只有不兼容扩展才单独申请 App ID ✗")
    check("expectedBundleID: extensionProfileStrategy.expectedProfileBundleID(" in portal_source
          and "profilePreparation.independentExtensionBundleIdentifiers.contains($0) == false" in portal_source,
          "R65⑥: 混合描述文件必须同时用于嵌入校验和重签目标 ✗")
    renewal_profile_source = section_or_empty(
        portal_source,
        "private func renewalProvisioningProfiles(",
        "\n    private func fetchAppIDs("
    )
    check("AppExtensionProfileStrategy.independentBundleIdentifiers(" in renewal_profile_source
          and "AppExtensionProfileStrategy.resolvedStrategy(" in renewal_profile_source
          and "let expectedProfileCount = 1 + preparation.independentExtensionBundleIdentifiers.count" in portal_source
          and "let resolvedRenewalStrategy = preparation.extensionProfileStrategy" in portal_source,
          "R65⑦: 续签应根据 IPA 实际能力共享可共享扩展，并核对实际描述文件数量 ✗")
    check("func binding(forBundle bundleIdentifier: String)" in portal_source
          and "return profileBindings[mappedMainBundleID]" in portal_source
          and "return profileBindings[bundleIdentifier]" in portal_source,
          "R65⑦: 共享续签必须将每个目标解析到主描述文件，独立续签保留逐目标解析 ✗")
    filtered_entitlements_body = section_or_empty(
        portal_source,
        "private func filteredAppIDEntitlements(",
        "\n    private func submitUpdatedAppID(",
    )
    check("guard ALTFeature(entitlement: entitlement) != nil else { continue }" in filtered_entitlements_body
          and "AppGroupOrderingPolicy.canonicalize(groups)" in filtered_entitlements_body
          and "bundleIDMapper.appGroupID(" not in filtered_entitlements_body
          and "AppGroupIdentifierPolicy.mappedIdentifiers(" in portal_source,
          "R65⑲: 能力请求过滤不可提交的 feature，并将 App Groups 映射到本团队可授权的标识 ✗")

    renewal_policy_source = strip_comments(load("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift"))
    renewal_decision_source = section_or_empty(
        renewal_policy_source,
        "static func evaluate(app: AppRecord) -> Decision {",
        "\n    static func liveIdentity("
    )
    check("app.extensions.compactMap" in renewal_decision_source
          and "targetBundleIdentifiers.count == app.extensions.count + 1" in renewal_decision_source
          and "guard let recorded = app.extensionProfileStrategy" not in renewal_policy_source
          and "func missingLegacyExtensionStrategyDoesNotBlockProfileOnlyRenewal()" in
              load("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift"),
          "R65⑧: 不强制依赖旧策略记录；续签从当前 IPA 权限重建扩展拓扑 ✗")

    record_updater_source = strip_comments(load("Seal/Core/Renewal/ProfileOnlyRenewalRecordUpdater.swift"))
    check("signedBundleIdentifier: bundleIdentifier" in record_updater_source,
          "R65⑨: 共享描述文件续签后仍必须为每个实际目标保留独立记录键 ✗")

    coordinator_source = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))
    sheet_source = strip_comments(load("Seal/Features/Apps/AppSigningSheet.swift"))
    check("app.extensionProfileStrategy = result.extensionProfileStrategy" in coordinator_source
          and "independentExtensionBundleIdentifiers" in portal_source,
          "R65⑩: 实际扩展分配策略必须落回签名记录 ✗")
    action_title_body = section_or_empty(
        sheet_source,
        "private func primaryActionTitle(for presentation: AppOperationPresentation) -> String {",
        "\n    private var drawerTitle"
    )
    check('return presentation.primaryAction' in action_title_body,
          "Swift compile: primaryActionTitle 必须显式 return String ✗")

    strategy_tests = load("SealTests/Signing/AppExtensionProfileStrategyTests.swift")
    check("func allAppsUseCapabilityBasedSharingByDefault()" in strategy_tests
          and "func ordinaryAppWithExtensionsUsesTheSharedDefault()" in strategy_tests
          and "func liveContainerUsesSharedDefault()" in strategy_tests
          and "func sharedProfileBlockerReportsTheFirstUncoveredExtensionDeterministically()" in strategy_tests
          and "func downgradeUnderSharedProfileClearsEveryBundleEmbeddingThatProfile()" in strategy_tests,
          "R65⑪: 必须覆盖默认策略、共享阻塞和共享描述文件的能力降级范围 ✗")

    renewal_policy_tests = load("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift")
    renewal_record_tests = load("SealTests/Renewal/ProfileOnlyRenewalRecordUpdaterTests.swift")
    check("func completeSharedProfileWithExtensionsIsEligibleForProfileOnlyRenewal()" in renewal_policy_tests
          and "func missingLegacyExtensionStrategyDoesNotBlockProfileOnlyRenewal()" in renewal_policy_tests
          and "func missingExtensionEntitlementRecordIsRebuiltWithoutFullResigning()" in renewal_policy_tests
          and "func sharedMainProfileIsRecordedForEveryTargetWithoutCollapsingThem()" in renewal_record_tests,
          "R65⑫: 共享续签支持从旧记录恢复目标能力，并为每个实际目标保留记录 ✗")

    # R68: **续签的账号判据只能有一份，且必须识别悬空引用**（2026-09-24 构建 34 真机）。
    #
    # 现象（用户报告）：「seal + guoguo + livecontainer 都用同一个 Apple ID，删掉账号再重新
    # 添加之后，除了 Seal 自己能续签，其他都显示异常，一点续签就让去添加 ID」。
    #
    # 根因：应用记录里的 `accountID` 是**悬空引用**。`SettingsViewModel.deleteAccount`
    # 刻意保留应用的账号绑定（原文：「关联应用保留原账号绑定，用于防止误用其他账号续签」），
    # 同时把账号记录**真的删掉**（`accountRepository.delete(id:)`）⇒ 应用记录的 `accountID`
    # 指向一个**已经不存在**的 UUID（**不是 `nil`**）。而重新添加同一 Apple ID 时
    # `persistAuthenticatedAccount` 的 `duplicateAccount` 查不到旧记录（已被删）
    # ⇒ **新建一条记录、新的 UUID**（构建 34 日志 `20:34:08 Apple ID 已添加` 实证）
    # ⇒ 应用记录的 `accountID` **永远悬空**。
    # ⚠️ 构建 34 日志 `20:35:22 Apple ID 已重新绑定到现有账号记录` 是用户**又添加了一次**、
    #    绑到 `20:34:08` 刚建的那条记录上 —— 仍是**另一个** UUID，改变不了悬空。
    #    （0.1.52 注记：凭据侧已加恢复路——secret 改以登录 ID 为键、删号只 detach，
    #    重加同号可接回旧 secret 与材料，见 R144；应用记录 accountID 悬空本身仍按
    #    本节判据处理，两回事不要混。）
    # 三处续签入口都直接信任它：
    #   ① `beginRenewalDirectly`：`else if let recordedAccountID = app.accountID { accountID = recordedAccountID }`；
    #   ② `beginSigning`：`(isRenewal ? app.accountID : nil) ?? accountID` —— 悬空 UUID **不是 nil**
    #      ⇒ 兜底**永远不会执行**（与 R67 那句 `candidate.accountID == accountID` 是同一个陷阱的两种表现）；
    #   ③ `RefreshPlanner.makeQueue`：`app.accountID ?? fallbackAccountID`，且同 Team 匹配
    #      **只给 `isSeal` 开了口子**。
    # 而 Seal 自己没事，是因为 `SelfAppRegistrar` 每次启动都从运行包的描述文件回补 Team / 账号
    # ⇒ 只有它的绑定被重新指回新账号。界面还显示「未记录·自动选择」，与行为**正好相反**。
    #
    # 这些改动都不编译失败、也不跑挂别的单测，只在真机上静默失效 ⇒ 只能静态钉住。
    r68_resolver = strip_comments(load("Seal/Core/Accounts/RenewalAccountResolver.swift"))
    r68_tests = load("SealTests/Accounts/RenewalAccountResolverTests.swift")
    r68_apps = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))
    r68_planner = strip_comments(load("Seal/Core/Renewal/RefreshPlanner.swift"))
    r68_sheet = strip_comments(load("Seal/Features/Apps/InstalledAppActionSheet.swift"))
    # ① 三处入口必须**共用**同一份判据（两处在 AppsViewModel、一处在 RefreshPlanner）。
    #    ⚠️ 用计数而不是 `in`：只写 `in` 的话，删掉其中一处仍会被另两处掩盖（R67 同款漏网）。
    check(r68_apps.count("RenewalAccountResolver.resolve(") == 2
          and r68_planner.count("RenewalAccountResolver.resolve(") == 1,
          "R68①: 续签账号解析必须**共用** `RenewalAccountResolver` —— 三处入口各写一遍必然漂移"
          "（构建 34 真机：删账号重加之后只有 Seal 能续签，其他一点就弹「去添加 ID」）")
    # ② 记录里的 `accountID` 不得被**无校验**地直接采用 —— 悬空引用正是本轮根因。
    check("app.accountID ?? " not in r68_apps
          and "app.accountID ?? " not in r68_planner
          and "let recordedAccountID = app.accountID" not in r68_apps,
          "R68②: 记录里的 `accountID` 不得被无校验地直接采用 —— 它可能是**悬空引用**"
          "（删过账号再重新添加），而 `app.accountID ?? …` 的兜底永远不会执行（悬空 UUID 不是 nil）")
    # ③ 解析器必须**真的回账号库核对**这个 UUID，并把「需重新验证」与「已不存在」分开。
    check("accounts.first(where: { $0.id == recordedAccountID })" in r68_resolver
          and ".recordedAccountNeedsVerification(recorded.id)" in r68_resolver
          and "return .recordedAccountMissing(recordedTeamID: team)" in r68_resolver,
          "R68③: 解析器必须真的回账号库核对记录的 `accountID`，并把「需重新验证」与"
          "「已不存在」分开 —— 折成一个 `nil` 就说不清下一步该做什么")
    # ③b **顺序**：判定「记录账号是否存在」必须排在「一个可用账号都没有」**之前**。
    #    构建 35 第一次 run 实测：反过来的话，「记录账号还在、只是需要重新验证」会被短路成
    #    `.noSelectableAccount`，丢掉「是哪个 Apple ID 要重新验证」这条更有用的信息
    #    （`swift-regression` 里 `reportsNeedsVerificationInsteadOfSilentlySwitching` 单点失败）。
    #    ⚠️ **静态断言查不出「两段代码谁在前」**，只有单测能查 ⇒ 两条都要有（这里钉顺序，
    #    单测钉行为）。用 `find()` 的下标比较，别用 `in`。
    _recorded_lookup = r68_resolver.find(
        "let recorded = accounts.first(where: { $0.id == recordedAccountID })"
    )
    _empty_guard = r68_resolver.find(
        "guard selectable.isEmpty == false else { return .noSelectableAccount }"
    )
    check(_recorded_lookup != -1 and _empty_guard != -1 and _recorded_lookup < _empty_guard,
          "R68③b: 「记录账号是否存在」的判定必须排在「一个可用账号都没有」的 guard **之前** —— "
          "否则「记录账号还在、只是需要重新验证」会被短路成 `.noSelectableAccount`，"
          "丢掉「是哪个 Apple ID 要重新验证」（构建 35 第一次 run 实测）")
    # ④ 同 Team 回退必须**对所有应用**生效，不得再给 `isSeal` 开小灶。
    #    ⚠️ 必须查**去掉注释后**的源码：解析器的文档注释里就写着旧写法 `if app.isSeal` ✗。
    check("isSeal" not in r68_resolver
          and "caseInsensitiveCompare(team)" in r68_resolver,
          "R68④: 同 Team 回退必须对所有应用生效 —— 旧实现只给 `isSeal` 开小灶，"
          "而风险与判据对所有应用完全相同（换 Team 会让 Bundle ID 前缀 / Keychain 访问组失配）")
    # ⑤ 一个可用账号都没有时必须显式报出，不能落到「随便挑一个」。
    check("guard selectable.isEmpty == false else { return .noSelectableAccount }" in r68_resolver,
          "R68⑤: 账号库为空 / 全部不可选时必须显式返回 `.noSelectableAccount`")
    # ⑥ 每条失败出口都要留痕（旧实现只设 `alertFailure`、一行日志都不写 ⇒ 真机上点续签被拒后零线索）。
    check(r68_apps.count("await logAccountResolutionFailure(") == 5,
          "R68⑥: 续签被拒的**每条**出口都要留痕 —— 构建 34 的 233 行日志里 `SEAL-AUTH-104b` "
          "零命中，而「点了续签却什么都没发生」正是最需要日志的场景")
    # ⚠️ 计数断言：两个码各出现 2 次（`logAccountResolutionFailure` 与 `ImportFailure` 各一处）。
    #    只写 `in` 的话，把其中一处改名仍会被另一处掩盖（R67/R65 都实测漏网过）。
    check(r68_apps.count('"SEAL-AUTH-104f"') == 2
          and r68_apps.count('"SEAL-AUTH-104g"') == 2,
          "R68⑥: 「记录账号需重新验证」(`104f`) 与「找不到原签名账号」(`104g`) 必须是独立错误码 —— "
          "下一步动作不同（重新验证 vs 添加同 Team 账号）")
    # ⑦ 界面必须与判据**同源**：旧实现按「记录 UUID 反查得到账号吗」决定文案，而续签走解析器
    #    ⇒ 显示「未记录·自动选择」、行为却是拒绝，**显示与行为正好相反**。
    check("RenewalAccountResolver.resolve(" in r68_sheet
          and "$0.id == app.accountID" not in r68_sheet,
          "R68⑦: 界面显示必须与续签判据同源 —— 各写一份必然出现「显示正常、一点就被拒」")
    # ⑧ 纯判据必须有单测（判据落在 actor / 网络里就测不到，见 AGENTS.md §5）。
    check("func resolvesToSameTeamAccountWhenRecordedAccountWasDeleted()" in r68_tests
          and "func explicitOverrideWinsOverDanglingRecordedAccount()" in r68_tests
          and "func refusesWhenNoAccountSharesTheRecordedTeam()" in r68_tests,
          "R68⑧: 解析器的关键单测必须仍在 —— 悬空引用、显式覆盖、拒绝换 Team 三条缺一不可")

    # R69: **最低支持 = iOS 17.4**（2026-09-24 用户指令：「16.0-17.3.1 禁止使用」）。
    #
    # 为什么分界线是 17.4：17.4 是 Apple 引入 `CoreDeviceProxy` 的那一版 ⇒ 这是**唯一**一条
    # 不依赖本机配对（Lockdown）、不需要 LocalDevVPN 的安装链路。低于 17.4 的机器要么根本
    # 装不上（16.x 及以下），要么只能走 Lockdown（必须开 VPN、实测最不稳的那条）⇒ 整段禁用。
    #
    # ⚠️ **Lockdown 通道代码刻意保留**（用户明确要求「代码保留」）：配对助手仍按
    #    `< 17.4 ⇒ Lockdown` 分流，老版本 Seal（≤ 1.3.7）的用户还能继续用。
    #    谁想删它，必须先改这条断言 —— 这是刻意的摩擦。
    #
    # 部署目标共 12 个声明位置，分散在三处 ⇒ 历史上漏改一处就是 CI 红：
    #   `project.yml` 9 处（`options.deploymentTarget.iOS` + 8 个 target）
    #   `Config/Base.xcconfig` 1 处（项目级默认，会被 target 级覆盖，但两处必须一致）
    #   三份 workflow 各 1 处硬编码断言（`ios.yml` / `ios-fast.yml` / `ios-release.yml`）
    # 这些改动都不编译失败、也不跑挂单测 ⇒ 只能静态钉住。
    r69_project = load("project.yml")
    r69_base = load("Config/Base.xcconfig")
    r69_ios = load(".github/workflows/ios.yml")
    r69_fast = load(".github/workflows/ios-fast.yml")
    r69_release = load(".github/workflows/ios-release.yml")
    r69_about = load("Seal/Features/Settings/AboutView.swift")
    r69_pairing_view = load("Seal/Features/Settings/PairingSettingsView.swift")
    r69_assistant = load("Tools/SealPairingAssistant/patch_upstream.py")
    r69_assistant_ui = load("Tools/SealPairingAssistant/seal_ui_tail.rs.txt")
    # ① `project.yml` 的部署目标必须全是 17.4。
    #    ⚠️ 用**计数**而不是 `in`：只写 `in` 的话，把其中一个 target 落回 17.0 会被
    #    其余几处掩盖（R67 / R68 都实测漏网过）。
    #    ⚠️ 计数必须与实际 target 数一致：`options.deploymentTarget.iOS` + 每个 target 一处。
    #    2026-11-10 新增 SealTunnel Packet Tunnel 扩展，target 部署目标同步增加一处。
    #    2026-12-16 新增 BoxLiveProcess 扩展 target（Box 二期多任务客进程），同步增加一处。
    #    2026-12-14 新增 TweakLoader 动态库 target（Box 一期客运行时注入库，产物嵌入
    #    `Seal.app/Frameworks/TweakLoader.dylib`），target 部署目标同步增加一处。
    #    **新增/移除 target 时这里必须同步**，否则正是这条守卫想拦的「漏改一处」。
    check(r69_project.count('deploymentTarget: "17.4"') == 8
          and 'iOS: "17.4"' in r69_project
          and 'deploymentTarget: "17.0"' not in r69_project
          and 'iOS: "17.0"' not in r69_project,
          "R69①: `project.yml` 的 9 处部署目标必须全是 17.4 —— 8 个 target 的 "
          "`deploymentTarget` 加 `options.deploymentTarget.iOS`；漏一处系统就仍允许装 17.0–17.3.1")
    # ② 项目级 xcconfig 也写着部署目标，必须同步。
    check(r69_base.count("IPHONEOS_DEPLOYMENT_TARGET = 17.4") == 1
          and "IPHONEOS_DEPLOYMENT_TARGET = 17.0" not in r69_base,
          "R69②: `Config/Base.xcconfig` 的 `IPHONEOS_DEPLOYMENT_TARGET` 必须同步为 17.4 —— "
          "它与 `project.yml` 是**两处**声明，不一致时谁生效取决于 Xcode 的覆盖顺序")
    # ③ 三份 workflow 各有一条硬编码断言 —— 这是**唯一**能挡住「只改了 project.yml、
    #    生成的工程其实没生效」的闸门。漏改任何一份都会让对应 workflow 直接红。
    check('test "$SEAL_TARGET" = "17.4"' in r69_ios
          and 'test "$TARGET" = "17.4"' in r69_fast
          and 'test "$TARGET" = "17.4"' in r69_release
          and "17.0" not in r69_ios
          and "17.0" not in r69_fast
          and "17.0" not in r69_release,
          "R69③: 三份 workflow 的部署目标断言必须都是 17.4（`ios.yml` / `ios-fast.yml` / "
          "`ios-release.yml`）—— 只改 `project.yml` 而漏改断言会让 CI 直接红")
    # ④ 界面口径必须与门槛一致。旧文案承诺「iOS 17.0–17.3.1 会改用本机配对」，
    #    而新门槛下这些机器**根本装不上** ⇒ 属于「显示与行为相反」（与 R68⑦ 同一类毛病）。
    check('infoRow("最低支持", "iOS 17.4")' in r69_about
          and "Seal 仅支持 iOS 17.4 及以上。" in r69_pairing_view
          and "iOS 17.0–17.3.1 会改用" not in r69_pairing_view,
          "R69④: 界面必须说清「最低支持 iOS 17.4」—— 旧文案承诺「17.0–17.3.1 改用本机配对」，"
          "但新门槛下那些机器连装都装不上，用户会照着一句做不到的承诺去折腾")
    # ⑤ Lockdown 通道**刻意保留**（用户明确要求「代码保留」）。配对助手仍按版本分流，
    #    老版本 Seal（≤ 1.3.7）的用户还能用 ⇒ 断言它没被「顺手清理死代码」清掉。
    check("Some(false) => PairingMode::Lockdown" in r69_assistant
          and "fn seal_ios_supports_remote_pairing(" in r69_assistant
          and "seal_lockdown_only" in r69_assistant_ui,
          "R69⑤: 配对助手的「< 17.4 ⇒ Lockdown」分流必须保留 —— 本轮只抬 Seal 的门槛，"
          "不删 Lockdown 通道（用户明确要求代码保留）")

    # R119: 灵动岛品牌状态放在展开内容区，账号证书 App 行只显示应用名。
    pairing_widget = squash(strip_comments(load("SealLiveActivity/PairingLiveActivityWidget.swift")))
    check("DynamicIslandExpandedRegion(.leading) { EmptyView() }" in pairing_widget
          and "DynamicIslandExpandedRegion(.trailing) { EmptyView() }" in pairing_widget
          and "DynamicIslandExpandedRegion(.bottom) { VStack(spacing: 8) { brandingRow(context.state) pairingDetails(context.state, codeSize: 30) } }" in pairing_widget
          and "} compactLeading: { EmptyView() }" in pairing_widget
          and "} minimal: { statusIcon(for: context.state.stage) }" in pairing_widget,
          "R119①: 灵动岛胶囊不得承载 Seal 品牌图标或状态文案；展开内容区必须显示品牌状态行")
    pairing_branding = squash(section(
        strip_comments(load("SealLiveActivity/PairingLiveActivityWidget.swift")),
        "private func brandingRow(",
        "private func pairingDetails("
    ))
    check("sealMark" in pairing_branding and "Text(state.title)" in pairing_branding
          and "status(for: state)" in pairing_branding,
          "R119②: 展开内容区与锁屏共用的品牌行必须包含图标、Seal 名称和配对状态")
    apple_account_view = strip_comments(load("Seal/Features/Settings/AppleAccountDetailView.swift"))
    apple_account_row = section(
        apple_account_view,
        "private struct AppleAccountAppRowView",
        "private func accountDetailRow("
    )
    check("Text(item.name)" in apple_account_row
          and 'accountDetailRow("应用名称", item.name' not in apple_account_row,
          "R119③: 已签名 App 行只显示应用名，不得再显示「应用名称」标签")
    pairing_project = strip_yaml_comments(load("project.yml"))
    pairing_controller = strip_comments(load("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift"))
    pairing_attributes = strip_comments(load("Shared/PairingActivityAttributes.swift"))
    pairing_attribute_tests = load("SealTests/Settings/PairingActivityAttributesTests.swift")
    check('attributes: PairingActivityAttributes(deviceName: deviceName)' in pairing_controller
          and 'sealIconPNG:' not in pairing_controller
          and 'case sealIconPNG' in pairing_attributes
          and 'container.encode(deviceName, forKey: .deviceName)' in pairing_attributes
          and 'forKey: .sealIconPNG' not in pairing_attributes
          and 'brandingRow(context.state)' in pairing_widget
          and 'context.attributes.sealIconPNG' not in pairing_widget
          and 'UIImage(data:' not in pairing_widget
          and 'if let image = UIImage(named: "SealBrandIconSmall", in: .main, compatibleWith: nil)' in pairing_widget
          and 'Bundle.main.url(forResource: "SealBrandIcon", withExtension: "png")' in pairing_widget
          and "UIImage(contentsOfFile: imageURL.path)" in pairing_widget
          and 'Image(systemName: "seal.fill")' in pairing_widget
          and 0 <= pairing_widget.find('UIImage(named: "SealBrandIconSmall", in: .main, compatibleWith: nil)')
              < pairing_widget.find('UIImage(named: "SealBrandIcon", in: .main, compatibleWith: nil)')
              < pairing_widget.find('Bundle.main.url(forResource: "SealBrandIcon", withExtension: "png")')
          and ".widgetAccentedRenderingMode(.fullColor)" in pairing_widget
          and "SealLiveActivity/Assets.xcassets" in pairing_project
          and "SealLiveActivity/Resources/SealBrandIcon.png" in pairing_project
          and os.path.isfile(ROOT / "SealLiveActivity/Resources/SealBrandIcon.png")
          and os.path.isfile(ROOT / "Seal/Resources/Assets.xcassets/SealBrandIconSmall.imageset/icon@3x.png")
          and os.path.isfile(ROOT / "SealLiveActivity/Assets.xcassets/SealBrandIconSmall.imageset/icon@3x.png")
          and '"filename" : "icon@3x.png"' in load("Seal/Resources/Assets.xcassets/SealBrandIconSmall.imageset/Contents.json")
          and '"scale" : "3x"' in load("Seal/Resources/Assets.xcassets/SealBrandIconSmall.imageset/Contents.json")
          and '"filename" : "icon@3x.png"' in load("SealLiveActivity/Assets.xcassets/SealBrandIconSmall.imageset/Contents.json")
          and '"scale" : "3x"' in load("SealLiveActivity/Assets.xcassets/SealBrandIconSmall.imageset/Contents.json")
          and "func activityAttributesDoNotSerializeTheBundledSealIcon()" in pairing_attribute_tests
          and "func olderActivityAttributesDecodeAndDiscardTheLegacyIconBytes()" in pairing_attribute_tests,
          "R119④: Live Activity attributes must stay small, decode the legacy icon field, and load the small brand asset from the extension")
    ipa_verifier = load("Scripts/verify-ipa.sh")
    check("Seal IPA is missing required extension: ${extension}.appex" in ipa_verifier
          and "SealTunnel" in ipa_verifier
          and "NSExtension.NSExtensionPointIdentifier" in ipa_verifier
          and "com.apple.widgetkit-extension" in ipa_verifier
          and "com.apple.networkextension.packet-tunnel" in ipa_verifier,
          "R119⑤: 发布 IPA 必须含有 Live Activity 与 SealTunnel 扩展，且扩展类型正确")
    pairing_host = strip_comments(load("Seal/Infrastructure/Pairing/PhonePairingHost.swift"))
    rust_pairing_host = load("Vendor/Minimuxer/RustBridge/src/phone_pairing.rs")
    check("timeoutSeconds: TimeInterval = 310" in pairing_host
          and "DISCOVERY_TIMEOUT_SECS: u64 = 180" in rust_pairing_host
          and "CONFIRMATION_TIMEOUT_SECS: u64 = 120" in rust_pairing_host
          and "HOST_TIMEOUT_SECS: u64 = DISCOVERY_TIMEOUT_SECS + CONFIRMATION_TIMEOUT_SECS + 10" in rust_pairing_host
          and "Duration::from_secs(DISCOVERY_TIMEOUT_SECS), listener.accept()" in rust_pairing_host
          and "Duration::from_secs(CONFIRMATION_TIMEOUT_SECS)" in rust_pairing_host
          and "preparationLifetime: TimeInterval = PhonePairingHost.timeoutSeconds + 30" in pairing_controller,
          "R119⑥: Live Activity 准备态必须覆盖 Rust 手机配对的完整等待窗口")

    # R125: 重装后 CoreData / Accounts.json 中的 UUID 索引会消失；接管判定仍须查找
    # 同一 Keychain service 下的旧账号条目，并按运行中的证书序列号验证私钥。
    keychain_vault = strip_comments(load("Seal/Infrastructure/Security/KeychainVault.swift"))
    # ⚠️ kSecMatchLimitAll 在本文件现有两处（loadAllSecrets 与 allKeyedSecrets），整文件
    # `in` 判会让变异改掉第一处后仍被第二处顶住而漏网（R71③ 同族）⇒ 按函数段钉。
    keychain_load_all = section(
        keychain_vault,
        "func loadAllSecrets() throws -> [AccountSecret] {",
        "func loadAllSecretsIncludingVault() async throws -> [AccountSecret] {",
    )
    signing_coordinator = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))
    settings_vm_self_management = section(
        strip_comments(load("Seal/Features/Settings/SettingsViewModel.swift")),
        "func refreshSelfManagementState() async {",
        "func refreshCertificateInventory("
    )
    self_management_tests = load("SealTests/Settings/SelfManagementPresentationTests.swift")
    check("func loadAllSecrets() throws -> [AccountSecret]" in keychain_vault
          and "request[kSecMatchLimit as String] = kSecMatchLimitAll" in keychain_load_all
          and "if let unindexedSecrets = try? await keychain.loadAllSecrets() {" in signing_coordinator
          and "LocalSigningCertificateLookup.hasMatchingPrivateKey(" in signing_coordinator
          and "keychain.loadAllSecrets()" in settings_vm_self_management
          and "LocalSigningCertificateLookup.hasMatchingPrivateKey(" in settings_vm_self_management
          and "func orphanedKeychainSecretStillProvesSealWasTakenOver()" in self_management_tests
          and "func orphanedSecretWithoutMatchingPrivateKeyDoesNotSkipBootstrap()" in self_management_tests,
          "R125: Seal 重装后须按当前签名者序列号检索旧 UUID 钥匙串私钥，并让续签与证书页共用判据")

    certificate_settings_view = strip_comments(
        load("Seal/Features/Settings/SigningCertificateSettingsView.swift")
    )
    check(".task(id: viewModel.selfManagement.state)" not in certificate_settings_view
          and "Task.sleep(nanoseconds: 2_000_000_000)" not in certificate_settings_view
          and "publisher(for: .sealSelfRecordUpdated)" in certificate_settings_view
          and 'Text("检查安装结果")' in certificate_settings_view,
          "R131: install-result confirmation must be event-driven with a manual fallback, never a polling loop")
    self_management_refresh = section(
        strip_comments(load("Seal/Features/Settings/SettingsViewModel.swift")),
        "func refreshSelfManagementState() async {",
        "func refreshCertificateInventory("
    )
    check("selfManagementRefreshGeneration.issue()" in self_management_refresh
          and self_management_refresh.count("selfManagementRefreshGeneration.accepts(generation)") >= 4,
          "R132: stale overlapping install-result reads must not overwrite the newest certificate-page state")

    update_notice_view = strip_comments(load("Seal/Features/UpdateNoticeView.swift"))
    update_notice_policy = strip_comments(load("Seal/Infrastructure/UpdateChecker.swift"))
    update_notice_tests = load("SealTests/Update/UpdateCheckerAssetTests.swift")
    about_view = strip_comments(load("Seal/Features/Settings/AboutView.swift"))
    root_tab_view = strip_comments(load("Seal/App/RootTabView.swift"))
    seal_drawer = strip_comments(load("Seal/DesignSystem/SealDrawer.swift"))
    check("SealDrawer(" in update_notice_view
          and "fixedHeader: AnyView(header)" in update_notice_view
          and ".interactiveDismissDisabled(notice.isRequired)" in update_notice_view
          and ".presentationDetents(" not in update_notice_view
          and ".fraction(0.9)" in seal_drawer
          and "ScrollView {" in seal_drawer
          and "await updateCoordinator.checkManually()" in about_view
          and ".sheet(item: updateNoticeItem, onDismiss: updateSheetDidDismiss)" in root_tab_view
          and "appsViewModel.isUpdateProtectedWorkActive" in root_tab_view
          and "UpdateNoticeContentPolicy.blocks(from: notice.message, version: notice.version)"
              in update_notice_view
          and "verifier.isValidSignature(envelope.signature, for: envelope.payload)" in update_notice_policy
          and "func releaseVersionHeadingIsNotRepeatedInUpdateItems()" in update_notice_tests,
          "R120: 更新抽屉由 SealDrawer 呈现，强制策略须校验签名并避开进行中的操作")

    update_downloader = strip_comments(load("Seal/Infrastructure/UpdateIPADownloader.swift"))
    check("URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)" in update_downloader
          and "func urlSession(" in update_downloader
          and "didWriteData bytesWritten:" in update_downloader
          and "downloadProgressIsDeterminateWhenTheResponseHasAContentLength()" in update_notice_tests,
          "R122: 后台下载器必须把进度代理绑定到任务")

    signing_coordinator = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))
    ipa_parser = strip_comments(load("Seal/Core/Import/IPAParserService.swift"))
    signing_workspace = strip_comments(load("Seal/Infrastructure/Signing/SigningWorkspace.swift"))
    signing_workspace_tests = load("SealTests/Signing/SigningWorkspaceTests.swift")
    check("IPADeviceCompatibility" not in signing_coordinator
          and "compatibilityMetadata" not in ipa_parser
          and not os.path.exists(ROOT / "Seal/Core/Signing/IPADeviceCompatibility.swift")
          and not os.path.exists(ROOT / "SealTests/Signing/IPADeviceCompatibilityTests.swift")
          and "try removeDeviceThinningWhitelist(at: appURL)" in signing_workspace
          and "try removeDeviceThinningWhitelist(at: extensionURL)" in signing_workspace
          and 'info.removeValue(forKey: "UISupportedDevices")' in signing_workspace
          and "func removesAppStoreDeviceThinningWhitelistFromEverySignedTarget()" in signing_workspace_tests,
          "R123: 不得签名前置拒绝设备；重签时清除 App Store 型号白名单并保留系统安装判定")

    app_group_policy = strip_comments(load("Seal/Core/Signing/AppGroupOrderingPolicy.swift"))
    app_group_tests = load("SealTests/Signing/AppGroupOrderingPolicyTests.swift")
    check("existing.contains(identifier)" in app_group_policy
          and 'let teamSuffix = ".\\(teamIdentifier)"' in app_group_policy
          and "return identifier + teamSuffix" in app_group_policy
          and "AppGroupIdentifierPolicy.mappedIdentifiers(" in portal_source
          and "existingGroupIdentifiers = availableAppGroups.map(\\.groupIdentifier)" in portal_source
          and "reusesAnExistingAppGroupAndMapsForeignGroupsToTheCurrentTeam()" in app_group_tests
          and "requestedEntitlements[mappedBundleID] = entitlementValues" in portal_source,
          "R124: 复用本团队已有 App Group，否则映射到本团队组，并用同一标识校验 profile")

    # R70: 「悬空绑定」不得用裸 UUID 比较拦下续签（2026-09-25 真机，构建 37）。
    #
    # 与 R68（`RenewalAccountResolver`）是**同一个「悬空引用」陷阱家族的第三处**：
    # 解析器负责「选哪个账号」（已按同 Team 回退选对），
    # `SigningCertificateSelectionPolicy` 负责「校验选得对不对」——
    # 两处判据必须一致，否则**上游放行、下游又拦，等于没修**。
    #
    # 真机现象：删 Apple ID → 重新添加之后，「只有 Seal 自己能续签，其他应用一律报
    # `SEAL-AUTH-111` Apple ID 不匹配」（Seal 走 `isSeal` 分支，那条只比 Team、不比 UUID）。
    r70_policy = load("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift")
    r70_coordinator = load("Seal/Core/Signing/SigningCoordinator.swift")
    r70_viewmodel = load("Seal/Features/Apps/AppsViewModel.swift")
    r70_sheet = load("Seal/Features/Apps/AppSigningSheet.swift")
    check("boundAccountID != account.id" in r70_policy
          and "knownAccountIDs?.contains(boundAccountID)" in r70_policy
          and "guard boundAccountID == account.id" not in r70_policy,
          "R70①: `validateAccountAndTeam` 必须按「绑定账号是否仍在账号库」分流 —— "
          "裸的 UUID 相等比较会让「删过 Apple ID 再重新添加」的应用**永远无法续签**"
          "（`SEAL-AUTH-111` 误拦，2026-09-25 构建 37 真机实证）。")
    check("knownAccountIDs?.contains(boundAccountID) ?? true" in r70_policy,
          "R70②: `knownAccountIDs` 缺省（`nil`）时必须按「绑定账号仍然存在」处理"
          "（`?? true`）⇒ 保持旧行为、宁可拒绝。写成 `?? false` 会让未提供账号库的"
          "调用点**静默放行**。")
    check("enum AccountBinding" in r70_policy
          and "case recoveredFromDanglingBinding(previousAccountID: UUID)" in r70_policy
          and "SEAL-AUTH-111a" in r70_coordinator,
          "R70③: 悬空回退必须能被调用方看见 —— `AccountBinding` 要报出"
          " `.recoveredFromDanglingBinding`，`SigningCoordinator` 要写 `SEAL-AUTH-111a`。"
          "否则日志里只有「续签成功」，说不出用的是哪个账号、也看不出记录已过期。")
    check(r70_coordinator.count("knownAccountIDs: knownAccountIDs") == 2
          and "knownAccountIDs: Set(accounts.map(\\.id))" in r70_viewmodel
          and "knownAccountIDs: Set(viewModel.accounts.map(\\.id))" in r70_sheet,
          "R70④: 四处调用点（`SigningCoordinator` 的 `validateAccountAndTeam` 与 "
          "`resolvedSerialNumber`、`AppsViewModel`、`AppSigningSheet`）必须都把"
          "**现存账号集合**传进去 —— 少传一处，那条路径就仍然按旧行为误拦。")
    check(r70_policy.count(
              "guard teamID.caseInsensitiveCompare(account.teamID) == .orderedSame else {") == 2,
          "R70⑤: 悬空回退之后**必须**仍然过 Team 判据（换 Team 要拒绝，`SEAL-AUTH-112`）——"
          "否则「悬空」会变成绕过团队校验的后门。两处（Seal 分支 ＋ 第三方分支）都要在。")

    # R81: `accountID` 缺失不得拦下续签（2026-09-25 真机，构建 43）。
    #
    # 与 R68（`RenewalAccountResolver`）／R70（悬空 UUID）是**同一个「悬空引用」陷阱家族的
    # 第四处**：前两处讲「UUID 指向一个已不存在的账号」，这一处是「**从来没记过**账号」。
    #
    # 成因：`AppRecordRecovery.recoverRecordsFromDeviceProfiles` 扫回记录时按 Team 匹配账号
    # （`accounts.first { $0.teamID == draft.teamIdentifier }?.id`），而扫回发生在
    # 「配对成功之后、用户添加 Apple ID 之前」⇒ 那一刻账号库是空的 ⇒ 记录里 `accountID`
    # 写 nil；导入覆盖更新会**如实继承**它（`ImportWorkflow.makeInstalledUpdateRecord`
    # 传的就是 `existing.accountID`）⇒ 这条记录**永远**续签不了。
    #
    # 真机现象（构建 43）：重装 Seal → 扫回 2 个应用 → 导入 IPA 覆盖更新 → 点「立即续签」
    # ⇒ 全部报 `SEAL-AUTH-110`，而**紧邻的上一条**日志正是
    # `开始续签：Guoguo，Apple ID：sun***@gmail.com` ⇒ 上游已按同 Team 解析成功，
    # 是 policy 又拦下的（又一次「上游放行、下游又拦，等于没修」）。
    r81_policy = load("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift")
    r81_coordinator = load("Seal/Core/Signing/SigningCoordinator.swift")
    r81_tests = load("SealTests/Signing/SigningCertificateSelectionPolicyTests.swift")
    # ⚠️ 只查**代码形式**（`code: "SEAL-AUTH-110"`）：本函数的文档注释里刻意写了
    #    `SEAL-AUTH-110` 来记录第四种表现，查裸串会恒假红。
    check('code: "SEAL-AUTH-110"' not in r81_policy,
          "R81①: `validateAccountAndTeam` 不得再因「记录里没有账号绑定」拒绝续签 —— "
          "`accountID` 缺失是**合法状态**（设备端扫回的记录），旧实现抛 `SEAL-AUTH-110` "
          "让这类记录**永远**续签不了（2026-09-25 构建 43 真机）。")
    check("        if let boundAccountID = app.accountID {" in r81_policy
          and "binding = .recoveredFromMissingBinding" in r81_policy
          and "case recoveredFromMissingBinding" in r81_policy,
          "R81②: `accountID` 缺失必须走 `.recoveredFromMissingBinding` 分支、"
          "落到同 Team 判据，而不是提前 `throw`。")
    check("SEAL-AUTH-111b" in r81_coordinator,
          "R81③: 缺绑定回退必须能被调用方看见 —— `SigningCoordinator` 要写 "
          "`SEAL-AUTH-111b`（与悬空的 `-111a` **分开**记：两种成因的下一步动作不同）。")
    # ④ 缺绑定分支**不得提前 return**，且它之后必须紧跟着同 Team 判据 ——
    #    否则「缺绑定」就成了绕过团队校验的后门（换 Team 也会被放行）。
    #    ⚠️ 区段终点用 `title: "缺少团队记录"`（唯一）而**不是**那行 `guard let teamID`：
    #    后者在 Seal 分支（12 空格）里也含 8 空格子串 ⇒ `split` 会取到更早那处、提前截断。
    r81_tail = section_or_empty(
        r81_policy,
        "        } else {",
        'title: "缺少团队记录"'
    )
    check("binding = .recoveredFromMissingBinding" in r81_tail
          and "guard let teamID = normalized(app.signingTeamID) else {" in r81_tail
          and "return" not in r81_tail,
          "R81④: 缺绑定分支**不得提前 return** —— 它必须落到下面的同 Team 判据"
          "（换 Team 要拒绝），否则「缺绑定」会变成绕过团队校验的后门。")
    # ⑤ 行为由单测钉住（源码断言只能证明「结构在」，证明不了「真的放行」）。
    check("missingAccountBindingFallsBackToSameTeam" in r81_tests
          and "missingAccountBindingStillRejectsDifferentTeam" in r81_tests
          and "missingAccountBindingAndMissingTeamStillRejected" in r81_tests
          and "#expect(binding == .recoveredFromMissingBinding)" in r81_tests,
          "R81⑤: 缺绑定必须有三条单测（同 Team 放行 / 换 Team 拒绝 / 连 Team 都没有也拒绝）"
          "—— 这类判据的错法不崩、不编译失败，只在真机上「点了续签没反应」。")

    # R82: Seal 自己**不再被排除**在 profile-only 之外（2026-09-25 真机，构建 44）。
    #
    # 现象：批量续签跑到 Seal 那一项时进程被**自替换**换掉 ⇒ 队列项还停在 `running`
    # 就随进程消失 ⇒ 新进程启动后降级成未知，报 `SEAL-RENEW-007`「1 个应用的结果未知，
    # 需要重新核验」；同一轮 `SEAL-SELF-109`（Seal 自更新安装遇到未预期错误）连报两次，
    # 并引出多轮自替换结算 + `SEAL-INSTALL-707`。用户只能手动重试「续签全部」。
    #
    # 根因：`ProfileOnlyRenewalPolicy.evaluate` 第一句按**身份**排除 Seal
    # （`guard app.isSeal == false else { … .sealSelfReplacement }`）⇒ Seal 续签
    # **永远**走完整重签 + 自替换安装。而上游 SideStore 的 `refresh` 管线
    # （`fetchProvisioningProfiles` / `cacheResignedMetadata` / `refreshApp`）对它自己
    # 同样只注入描述文件、从不重签重装 —— 自替换只出现在 install / update / resign 管线里。
    #
    # ⚠️ 这几条守的是「**不得按身份一刀切**」，不是「Seal 一定要走快路径」：
    #    记录不完整时回落完整重签是**正确**行为，由单测
    #    `sealWithIncompleteRecordStillRequiresFullResign` 单独钉住。
    r82_policy = strip_comments(load("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift"))
    r82_coordinator = load("Seal/Core/Signing/SigningCoordinator.swift")
    r82_renewal_coordinator = load("Seal/Core/Renewal/RenewalCoordinator.swift")
    r82_tests = load("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift")
    check("guard app.isSeal == false else" not in r82_policy
          and "func sealIsEligibleForProfileOnlyLikeAnyThirdPartyApp()" in r82_tests
          and "func sealRecordFallbackRequiresPersistedIdentityTargetsAndArtifact()"
              in r82_tests,
          "R82①: 续签准入**不得**再按身份排除 Seal ✗ —— 2026-09-25 真机（构建 44）："
          "旧实现第一句 `guard app.isSeal == false else { … }` 让 Seal 续签**永远**走"
          "完整重签 + 自替换安装 ⇒ 批量续签跑到 Seal 那一项时进程被系统换掉、队列项留在 "
          "`running` ⇒ `SEAL-RENEW-007`「1 个应用的结果未知」＋ `SEAL-SELF-109`。"
          "允许完整记录续签，仅拒绝不完整回退；完整记录和缺字段的负向行为都必须有单测")
    check("sealSelfReplacement" not in r82_policy,
          "R82②: 那个「按身份一刀切」的枚举 case（`sealSelfReplacement`）不得复活 —— "
          "删掉它是为了让「Seal 必须走完整重签」不再是一个**恒真**的默认结论")
    r82_should_use = section_or_empty(
        r82_coordinator,
        "    private func shouldUseProfileOnlyRenewal(",
        "    private func renewProfilesOnly("
    )
    r82_renew_only = section_or_empty(
        r82_coordinator,
        "    private func renewProfilesOnly(",
        "    /// 只有「本机无私钥/绑定失效/证书名额满」"
    )
    check("isSeal" not in r82_should_use and "isSeal" not in r82_renew_only,
          "R82③: `shouldUseProfileOnlyRenewal` 与 `renewProfilesOnly` 都**不得**再出现 "
          "`isSeal` 判据 —— 只要任一处按身份排除，Seal 就又回到自替换那条路 ✗"
          "（准入放行、执行侧又拦，等于没改）")
    check("func sealIsEligibleForProfileOnlyLikeAnyThirdPartyApp()" in r82_tests
          and "func liveIdentityAdmitsAnAppWhoseRecordIsIncomplete()" in r82_tests
          and "func sealRecordFallbackRequiresPersistedIdentityTargetsAndArtifact()" in r82_tests,
          "R82④: 必须覆盖完整记录正常续签、实时身份恢复，以及不完整记录回退；"
          "缺少实时身份时仍回落完整重签。"
          "源码断言只能证明「结构在」，证明不了「真的放行」")

    # R82（续）：**准入放行还不够** —— 批量结算侧原先**假定 Seal 续签必然是自替换**。
    #
    # `RenewalCoordinator` 的结算分支原来只判 `updated.isSeal`，然后无条件
    # 「不计成功、留在 running、等新进程核验」。准入放行 profile-only 之后，Seal 那一项
    # 其实**已经成功且进程没重启**，却仍会被记成「等待新进程核验」⇒ 启动时没有自替换事务
    # 可结算 ⇒ 又变成 `SEAL-RENEW-007`「1 个应用的结果未知」。
    # 这正是本项目反复出现的「**上游放行、下游又拦**」：改了一半、看起来改完了。
    check("if updated.isSeal, renewalExecutionPaths[item.appID] != .profileOnly {"
          in r82_renewal_coordinator,
          "R82⑤: 批量结算必须按**实际路径**判断 Seal 那一项要不要等新进程核验 ✗ —— "
          "只按 `updated.isSeal` 判断等于假定「Seal 续签必然是自替换」，"
          "会让已经成功的快路径项永远停在等待确认里（`SEAL-RENEW-007`）。"
          "判据用 `!= .profileOnly`：信号缺失时退回保守行为，不谎报成功")
    check("await self.rememberRenewalExecutionPath(path, for: item.appID)" in r82_renewal_coordinator,
          "R82⑥: 结算要用的路径信号必须真的被**记录**下来 ✗ —— "
          "`onRenewalExecutionPath` 回调只推给界面（`progress(...)`）是不够的，"
          "协调器自己也得留住它，否则 R82⑤ 的判据恒为「非 profile-only」")
    # R82⑦（2026-10-04 并行续签）：路径信号从「单变量 + 每项重置」改成
    # 「按 appID 隔离的字典」—— 并行下单变量是竞态，字典天然按项隔离，
    # 不需要重置也不会泄漏。
    check("private var renewalExecutionPaths: [UUID: RenewalExecutionPath]" in r82_renewal_coordinator
          and "currentRenewalExecutionPath" not in r82_renewal_coordinator,
          "R82⑦: 路径信号必须**按项隔离** ✗ —— 上一项的 `.profileOnly` 泄漏到下一项，"
          "就会把「其实换了进程」的 Seal 项误记成成功（静默丢一次核验）；"
          "并行下单变量 + 重置是竞态，必须按 appID 隔离")

    # R71: 已安装列表设备核验 ＋ 安装重试路径的三条保护（2026-09-25 审查项 P1/P2/P4）。
    r71_verifier = load("Seal/Features/Apps/InstalledAppDeviceVerifier.swift")
    r71_channel = load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    r71_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    # ① 无效的「重置 Install provider」不得再出现在这两条路径上（注释里的说明不算）。
    check("Install.resetProvider()" not in strip_comments(r71_verifier)
          and "Install.resetProvider()" not in strip_comments(r71_channel),
          "R71①: `InstalledAppDeviceVerifier` 与 `MinimuxerInstallChannel` 都不得再调"
          "「重置 Install provider」—— 它只清 Swift 侧对象、**清不掉 Rust 的 RSD 会话缓存**，"
          "对「死连接」不是杠杆（同结论见 `MinimuxerInstallChannel.probeCachedSessionIfStale`）；"
          "在逐条循环里调用还可能拆掉正在服务安装的连接（R05）。")
    # ② 默认值必须在「不打扰用户」那一侧。
    check(re.search(r"func refreshInstalledApps\(\s*userInitiated: Bool = false,", r71_vm) is not None
          and "userInitiated: Bool = true" not in r71_vm,
          "R71②: `refreshInstalledApps` 的 `userInitiated` 默认值必须是 `false` —— "
          "设备查询失败在「刚启动、通道还没就绪」时是**预期**现象（构建 37 真机：三次 "
          "`SEAL-INSTALL-707` 全部落在冷启动 / 自替换重启后的十几秒内），默认 `true` 会让"
          "将来任何不带参数的调用**突然弹阻断式提示**。")
    # ③ 先问完再动手（防止「删一半」）。
    check("var missingOnDevice: [AppRecord] = []" in r71_vm
          and "missingOnDevice.append(app)" in r71_vm
          and "for app in missingOnDevice {" in r71_vm
          and "本轮未删除任何记录" in r71_vm,
          "R71③: `reconcileInstalledAppsWithDevice` 必须**先问完再动手** —— 先把"
          "「设备上确认不存在」的记录收集到 `missingOnDevice`，全部查询成功后才删；"
          "「边问边删」在通道中途变坏时会**删一半**。中止文案要写明「本轮未删除任何记录」。")

    # ── R72：证书轮换必须**无条件**确认「运行中 Seal 的真实签名证书」──────────
    # 2026-09-25 构建 38 真机：签名 Guoguo 时撤销了 Seal **正在使用**的证书
    #（日志写「运行中Seal=否」，可 01:44:18 刚结算确认 Seal 用的就是那张），
    # 随后那次自替换安装又没落盘 ⇒ Seal 停在「已被撤销证书签名的旧包」上，点开即闪退。
    # 根因：`runningIdentity` 写成了 `isSeal ? … : nil`。撤销决策影响的是 **Seal 自己**，
    # 与「本轮在签谁」无关 —— 免费团队只有一个活动槽位时，签第三方 App 同样只能先撤销
    # 旧证书才能建新的。只在签 Seal 时读 ⇒ 候选的 `isRunningSealCertificate` 恒为 false、
    # `rotationRank` 全是 2 ⇒ 日志「当前 Seal 在用证书排在最后」变成**假话**，
    # 命根子证书被当成普通「无本机私钥」证书盲撤。
    r72_portal = load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    check("let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()" in r72_portal
          and "let runningIdentity = await isSeal ?" not in r72_portal,
          "R72①: 运行中 Seal 的签名者必须**无条件**读取。写成 `isSeal ? … : nil` 会让签名"
          "第三方 App 时 `sealActualSignerSerials` 恒为空、`isRunningSealCertificate` 恒为"
          "false，Seal 正在用的证书被当普通证书盲撤（构建 38 就是这么变砖的）。")
    check("SelfAppMetadata.installedIdentitySnapshot()" in r72_portal,
          "R72②: 轮换前必须在后台读出运行中 Seal 的真实 CMS 签名者（描述文件授权列表不是签名者）。")
    check("本轮将撤销" in r72_portal and "Seal 正在使用的证书" in r72_portal,
          "R72③: 本轮要撤销 Seal 正在用的证书时必须留下**后果说明** —— 撤销后 Seal 只能靠"
          "本事务末尾的自替换安装恢复，那一步失败 Seal 立刻打不开。")

    # ── R73：「候选未落盘」时必须把记录拉回设备现实 ────────────────────────
    # 自更新在**签名阶段**就把顶层 `provisioningProfile*` 乐观推进（`app.isSeal` ⇒
    # `advancesInstalledSnapshot` 恒为 true，那是「安装前唯一的写入机会」）。
    # 而 `.closeAsNotInstalled` 刚确认「候选没落盘」⇒ 设备上 Seal 用的还是**旧 profile**，
    # 记录却指向一份设备上并不存在的新 profile。不拉回来，维护作业第 4 步的
    # `profileKeepMap` 就会拿这份错位记录当保留集合，把设备上**正在用的那一份**删掉
    # ⇒ Seal 当场打不开、「VPN 与设备管理」里的描述文件消失（真机 01:46:30 → 01:46:50）。
    r73_registrar = load("Seal/Core/Renewal/SelfAppRegistrar.swift")
    r73_close = section(
        r73_registrar,
        "case .closeAsNotInstalled:",
        "case .requireRecovery(let reason):"
    )
    # ⚠️ 断言必须落在**调用形式**上（`try await … (`），不能只查函数名 ——
    # 这个分支里的说明注释也含该函数名，只查名字的话「调用被删掉」照样是绿的
    #（2026-09-25 实际踩到：变异删掉调用后 R73① 仍绿 ⇒ 白跑一整轮）。
    check("try await reconcileSealRecordFromRunningBundleIfNeeded(" in r73_close,
          "R73①: 「候选未落盘」分支必须按**运行中的 Bundle** 回补记录（描述文件 / 证书序列号 / "
          "安装状态）—— 否则记录停在签名阶段的乐观值，维护作业会据此删掉设备上正在用的 profile。")
    check("SEAL-SELF-115" in r73_close,
          "R73②: 回补失败必须留痕（`SEAL-SELF-115`）—— 记录错位期间任何「按记录清理」的判断都不可信。")

    # ── R74：keep-map 里 Seal **永不进严格保留集合** ─────────────────────────────
    # 2026-10-07 真机：profile-only 续签只注入新 profile、不重装 App，
    # `Bundle.main` 里还是旧的 embedded profile。保留集合若用运行时 UUID，
    # 刚注入的新 UUID 就不在集合里 ⇒ 被当旧账删掉。
    # 索性 Seal 的 profile 维护作业一律不动（`protectedBundleIDs` 会兜住不被回收），
    # 清理只走 `SEAL-PROFILE-322` 自替换结算那条路。
    r74_job = load("Seal/Core/Maintenance/AppMaintenanceJob.swift")
    r74_seal = section(
        r74_job,
        "// Seal 自己：**永远不进保留集合**",
        "return map"
    )
    check("map.removeValue(forKey: sealBundleID)" in r74_seal,
          "R74①: Seal 必须从严格保留集合里摘出 —— 运行时 UUID 在 profile-only 续签后是旧值，"
          "进集合会让维护作业删掉刚注入的新 profile。")
    check("profile-only" in r74_seal and "Bundle.main" in r74_seal,
          "R74②: 必须明确注释 Seal 永不进保留集合的原因（profile-only 后 Bundle.main 里还是旧值）。")

    # ── R77：自替换必须给 installd 一个「替换窗口」宽限期 ──────────────────
    # `InstallChannel.install()` 返回只代表「传输完成 + installd 接受命令」，真正的替换
    # 是异步的、对外不可观测。窗口内重启读到旧包**属正常**，按 `.closeAsNotInstalled`
    #（终态：写 `settledAt`、之后每次启动都不再对账）关闭就**再也回不来** —— 记录永久停在
    # 签名阶段的乐观值。真机 01:46:19 上传完成、01:46:30 判失败（11 秒），
    # 而同一台设备另一次 8 秒就结算成功了 ⇒ 耗时没有判别力，只能用明确的宽限期表达。
    r77_policy = load("Seal/Core/Renewal/SelfReplacementPolicy.swift")
    check("withinReplacementGrace: Bool = false" in r77_policy
          and "return withinReplacementGrace ? .awaitNextLaunch : .closeAsNotInstalled" in r77_policy,
          "R77①: 「仍在安装前身份」必须区分「真失败」与「还在替换中」—— 前者关闭事务，"
          "后者保留事务等下次启动再判。")
    r77_coordinator = load("Seal/Core/Renewal/SelfReplacementCoordinator.swift")
    check("SEAL-SELF-114" in r77_coordinator
          and "isWithinReplacementGrace" in r77_coordinator,
          "R77②: 宽限期判据必须可观测（`SEAL-SELF-114`）—— 「为什么这次启动没结算」是"
          "真机排障时最先要回答的问题，静默保留事务会让它无从查起。")

    # ── R80：设备端扫回已安装记录（2026-09-25 用户需求 A）────────────────────
    # 「只卸载了 Seal、其他应用没卸载」⇒ 记录（Seal.sqlite）随 Seal 一起没了，设备上的 App 还在。
    # 恢复读取描述文件的实际 Bundle ID，不依赖 Seal 或其它签名工具的命名格式。
    #
    # 这条链路会**写记录**，而它的错法不崩、不编译失败，只在真机上多造或少造记录 ——
    # 多造 = 列表里出现点开就报错的僵尸；少造 = 用户的应用永远回不来。所以每条判据都要钉住。
    r80_policy = load("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift")
    r80_profile_scan = section_or_empty(
        r80_policy,
        "static func drafts(\n        profiles:",
        "static func drafts(\n        installedApplications:",
    )
    r80_scan_records = (
        section_or_empty(
            r80_policy,
            "static func makeRecord(\n        from draft: InstalledAppDraft,",
            "static func originalBundleIdentifier(",
        ),
        section_or_empty(
            r80_policy,
            "static func makeRecord(\n        from draft: Draft,",
            "static func normalizedTeamIdentifier(",
        ),
    )
    check("guard raw.isEmpty == false else { continue }" in r80_policy
          and "context.knownTeamIdentifiers.contains(team)" in r80_policy
          and "isSealGeneratedBundleIdentifier(raw)" not in r80_policy,
          "Scan/nonempty-id: 扫回需保留描述文件实际 Bundle ID 并验证可信 Team，"
          "不得把 Seal 自己生成的后缀当作识别门槛")
    check("context.knownTeamIdentifiers.contains(team)" in r80_profile_scan,
          "Scan/team: 候选的 Team 必须在可信集合里 —— 设备端 dump 出来的是**全部**描述文件，"
          "含别的工具与旧账号留下的（真机实测 39 个 Bundle ID 变体 / 33 份孤儿）")
    check("context.dismissedBundleIdentifiers.contains(normalized) == false" in r80_profile_scan,
          "Scan/tombstone: 用户主动从列表删过的 Bundle ID 不得被扫回 —— "
          "否则删一次回来一次，永远删不掉")
    check("canonicalBundleIdentifier: context.sealCanonicalBundleIdentifier" in r80_policy,
          "Scan/seal: Seal 自己不得参与扫回（它的记录由 SelfAppRegistrar 专门管理，"
          "再造一条会得到「两条都叫 Seal」）")
    check("ProfileReclaimPolicy.isExtensionBundleID(" not in r80_policy,
          "Scan/extension: 不得按 Bundle ID 前缀猜扩展；交由设备安装查询确认")
    check(all(all(token in record for token in (
              "signedIPARelativePath: nil", "signedIPASHA256: nil",
              "signedArtifactStatus: nil",
          )) for record in r80_scan_records),
          "Scan/identity: 扫回记录不得带任何「已签名产物」痕迹 —— 它从来没有过本地 IPA，"
          "填了会让下游拿一个不存在的文件去签名/安装")
    check(all("            certificateSerialNumber: nil," in record for record in r80_scan_records),
          "Scan/certificate: 扫回记录不得填证书序列号 —— 描述文件里的 DeveloperCertificates 是"
          "**授权列表**、不是实际签名者；填了会让证书轮换把它排进「自动重签」（必然失败），"
          "并让撤销证书的确认弹窗承诺一件做不到的事")
    check("originalBundleIdentifier: draft.originalBundleIdentifier," in r80_scan_records[0],
          "Scan/original-identity: 扫描恢复记录要保留还原出的原始 Bundle ID，"
          "否则重导入原 IPA 会新建重复记录并在签名时撞上已安装身份")
    check("recoveredOriginalBundleIdentifier(for: record)" in load("Seal/Core/Import/ImportReplacementPolicy.swift"),
          "Scan/legacy-takeover: 已保存的旧恢复记录必须可由原始 IPA 接管修复，不能要求用户清空应用数据")
    r80_import_workflow = load("Seal/Core/Import/ImportWorkflow.swift")
    check("guard existing.needsIPAImport == false,\n"
          "                  existing.ipaRelativePath.isEmpty == false," in r80_import_workflow,
          "Scan/empty-ipa-path: 空路径或待补 IPA 的旧记录不得被误判成同版本且已有原始 IPA")
    check("AppConfiguration.Paths.dismissedInstalledRecordsFile" in r80_policy
          and "UserDefaults.standard" not in r80_policy,
          "Scan/storage: 墓碑必须落在与其它状态文件同目录的 JSON 文件里 —— "
          "UserDefaults 会被 Seal 自签覆盖安装清掉，墓碑一丢被删的记录就自己回来了")

    r80_scanner = load("Seal/Infrastructure/Installation/DeviceInstalledAppScanner.swift")
    check("            guard control == true else { return nil }" in r80_scanner,
          "Scan/control: 设备核验必须先过阳性对照 —— Rust 侧 lookup 会把 RPC 失败也返回成 nil，"
          "这种静默失败在单条查询上看不出来；对照不过就整轮不建记录")
    check(squash("guard let installed = try? await InstalledAppDeviceVerifier.isInstalled("
                 " bundleIdentifier: candidate, operationCoordinator: operationCoordinator ) else { return nil }")
          in squash(r80_scanner),
          "Scan/abort: 任一条核验失败必须**整轮中止**（不得逐条 continue）—— "
          "通道一抖动，剩下的候选会被读成「没装」，该补的 App 永远补不回来")
    check("        guard candidates.isEmpty == false else { return [] }" in r80_scanner,
          "Scan/empty: 候选为空时一次设备查询都不许发（常见情况只花一次 dump）")

    r80_recovery = load("Seal/Core/Recovery/AppRecordRecovery.swift")
    check("        return await recoverRecordsFromLocalInventory(localInventoryOnly: localInventoryOnly)" in r80_recovery,
          "Scan/append: 扫回必须接在 restoreMissingRecords() 的**最后** —— "
          "它要读前两步刚修好的记录（「已覆盖的 Bundle ID」必须是最新的）")
    check("    @discardableResult\n    func restoreMissingRecords(localInventoryOnly: Bool = false) async throws"
          " -> InstalledRecordRecoverySummary {" in r80_recovery,
          "Scan/summary: restoreMissingRecords 必须回传摘要 —— "
          "「扫了 0 个」与「根本没扫」在日志上必须分得开")

    r80_job = load("Seal/Core/Maintenance/AppMaintenanceJob.swift")
    check("recoverySummary = try await recovery.restoreMissingRecords()" in r80_job,
          "Scan/step1: 扫回必须在维护作业第 1 步「记录恢复」里取摘要")
    r80_scan_call = r80_job.find("recovery.restoreMissingRecords()")
    r80_sweep_call = r80_job.find("await sweepStaleProfiles(token: token)")
    check(r80_scan_call != -1 and r80_sweep_call != -1 and r80_scan_call < r80_sweep_call,
          "Scan/order: 扫回必须排在设备端描述文件清理**之前** —— 新补回的记录是那份 profile "
          "唯一的本地引用，反过来的顺序会让清理把它当旧账删掉，而设备上的 App 正靠它运行")
    check('                    code: "SEAL-RECOVER-001"' in r80_job,
          "Scan/log: 扫回结果必须留痕（SEAL-RECOVER-001），否则「一条都没补」无从归因")
    check("            if recoverySummary.shouldLog {" in r80_job,
          "Scan/quiet: 没有候选时不得写日志 —— 每次启动一条「扫了 0 个」会把真实信号挤出环形缓冲")

    check('                code: "SEAL-RECOVER-002"' in signing,
          "Scan/reject: 扫回记录缺本地 IPA 时必须在重签入口明确拒绝 —— "
          "否则下游 Data(contentsOf:) 抛的泛化「找不到文件」会让用户以为 Seal 坏了")
    r80_reject_pos = signing.find('code: "SEAL-RECOVER-002"')
    r80_accounts_pos = signing.find("let knownAccounts = try await accountRepository.fetchAll()")
    check(r80_reject_pos != -1 and r80_accounts_pos != -1 and r80_reject_pos < r80_accounts_pos,
          "Scan/before-accounts: 拒绝必须发生在账号解析与免费账号 3-app 预检**之前**，"
          "否则用户会先被一条与真实原因无关的错误挡住")

    r80_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    check(squash("if app.belongsInInstalledList { DismissedInstalledRecordTombstones.insert(")
          in squash(r80_vm),
          "Tombstone/write: 删除已安装记录时必须写墓碑 —— 删除**不会**卸载设备上的应用，"
          "少了这一笔扫回下次启动就把它加回来")
    check("    private static func tombstoneBundleIdentifiers(for app: AppRecord)"
          " -> [String] {" in r80_vm,
          "Tombstone/coverage: 墓碑必须覆盖主 App 与扩展的全部生效 Bundle ID —— "
          "扫回是按设备端 profile 的 Bundle ID **逐个**判定的")

    # ── R80b：所有用户可见有效期与证书到期时刻都精确到秒 ──
    # 续签结果、日志页和到期提醒也必须使用完整时间精度。
    r80_formatters = load("Seal/Features/Settings/SettingsFormatters.swift")
    r80_round_summary = load("Seal/Core/Renewal/RenewalRoundSummary.swift")
    r80_expiry_notification = load("Seal/Infrastructure/Notifications/ExpiryNotificationScheduler.swift")
    r80_integrity = load("Seal/Core/Diagnostics/AppIntegrityCheck.swift")
    r80_root = load("Seal/App/RootTabView.swift")
    expiry_ui_sources = [
        load(path) for path in (
            "Seal/Features/Apps/InstalledAppActionSheet.swift",
            "Seal/Features/Apps/SigningProgressView.swift",
            "Seal/Features/Apps/CertificateSacrificePickerView.swift",
            "Seal/Features/Apps/AppDetailView.swift",
            "Seal/Features/Settings/AppleAccountDetailView.swift",
            "Seal/Features/Settings/SigningCertificateSettingsView.swift",
        )
    ]
    check('formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"' in r80_formatters
          and "stringWithoutSeconds" not in r80_formatters
          and all("SealSettingsDateFormatter.string(from:" in source for source in expiry_ui_sources)
          and 'f.dateFormat = "yyyy-MM-dd HH:mm:ss"' in r80_round_summary
          and 'formatter.dateFormat = "HH:mm:ss"' in r80_expiry_notification
          and "unexpectedDynamicLibrary" in r80_integrity
          and "bundleIdentifierChanged" not in r80_integrity
          and "debuggerAttached" not in r80_integrity
          and "return identifiers" in r80_root,
          "SecondLevel/format: 所有有效期时间必须显示到秒；完整性提醒只基于未知动态库且跨版本去重")
    # 2026-10-04 死代码清理：AppSigningSheet 里的同格式 dateFormatter 零调用已删除，
    # 不再需要"两处一起改"的约束（只剩 SettingsFormatters.swift 一处真相源）。
    check('private static let dateFormatter: DateFormatter' not in load("Seal/Features/Apps/AppSigningSheet.swift"),
          "SecondLevel/copy: AppSigningSheet 里的死代码 dateFormatter 副本不得复活 —— "
          "要用就用 SealSettingsDateFormatter")

    # ── R80c：取消 ≠ 超时（2026-09-25 真机 14:10:49）─────────────────────────
    # `BlockingCall.bounded` 的 `catch { return nil }` 会把 `CancellationError` 折叠成 nil
    # ⇒ 用户主动取消落进超时分支，被记成 `SEAL-INSTALL-702t` 失败
    #（真机同一秒里 `SEAL-INSTALL-702t` 与 `SEAL-SIGN-012` 同时出现）。
    r80_channel = load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    check('if Task.isCancelled { await log( "安装等待被取消：' in squash(r80_channel),
          "Cancel/progress: 带进度那条路径必须把取消与超时分开 —— 取消要原样抛 "
          "CancellationError（runSigning 的 catch is CancellationError 才是它的出口："
          "不弹窗、不记失败历史）")
    check("if Task.isCancelled { throw CancellationError() }" in r80_channel,
          "Cancel/staged: 已暂存包那条路径同样必须区分取消与超时")
    check("if error is CancellationError || Task.isCancelled {" in r80_channel,
          "Cancel/retry: 重试循环必须先识别取消 —— 否则会把同一笔安装再推一遍，"
          "还会 Minimuxer.reset() 拆掉可能仍在跑的那条连接")
    r80_timeout_region = section_or_empty(
        r80_channel,
        "                    guard outcome != nil else {",
        "                        throw Self.installTimeoutFailure"
    )
    check("let waited = Int(Date().timeIntervalSince(startedAt))" in r80_timeout_region,
          "Cancel/waited: 超时日志必须报**实际**等待 —— 真机同一条日志里心跳写「已等待 46 秒」、"
          "超时行却写「已等待 803 秒」（用的是预算上限），两个数字互相矛盾。"
          "⚠️ 判据必须**只落在超时那条路径内**：`beginInstallHeartbeat` 里有一句一模一样的"
          "`let waited = ...`，断言整文件会让「只改超时那处」的变异照旧通过（2026-09-25 实踩）")
    check("已等待 \\(Int(mergedTimeout)) 秒" not in r80_channel,
          "Cancel/no-budget: 超时日志不得再报预算上限（已改为实际等待 ＋ 上限括注）")
    # 取消判定必须是 catch 块里**最先**执行的判定：先 `lastError = error` 会把「我点了取消」
    # 记成失败，再 `Minimuxer.reset()` 会拆掉可能仍在跑的那条连接并把整包重推一遍。
    # ⚠️ 必须 `strip_comments` 后再比下标：这段区间里有一句**注释**写着 `Minimuxer.reset()`，
    # 不比注释的话「取消判定被挪到 reset 之后」照样能通过（2026-09-25 实踩）。
    r80_retry_code = strip_comments(section_or_empty(
        r80_channel,
        "                if error is CancellationError || Task.isCancelled {",
        "        throw Self.installationFailure(lastError!)"
    ))
    check("throw CancellationError()" in r80_retry_code
          and "lastError = error" in r80_retry_code
          and "Minimuxer.reset()" in r80_retry_code
          and r80_retry_code.index("throw CancellationError()")
              < r80_retry_code.index("lastError = error")
              < r80_retry_code.index("Minimuxer.reset()"),
          "Cancel/order: 取消判定必须是 catch 块里**最先**执行的判定 —— 必须排在 "
          "`lastError = error`（把取消记成失败）与 `Minimuxer.reset()`（拆掉可能仍在跑的"
          "连接并重推一遍）之前；顺序一换，「我点了取消」就会被记成失败并重试")

    check("deviceScanner: (any InstalledAppScanning)? = nil" in r80_recovery,
          "Scan/inject: 设备扫描必须**注入 ＋ 默认 nil** —— AppRecordRecoveryTests 的三个用例"
          "直接调 restoreMissingRecords()，写死就会在 CI 的模拟器上真的去调 "
          "Provision.dumpProfiles（无设备可连的同步 FFI：白等 15 秒、还可能崩掉测试进程）")
    check("guard let deviceScanner else {" in r80_recovery
          and '"skipped-not-wired"' in r80_recovery,
          "Scan/notwired: 未接线时必须留下 stage（skipped-not-wired）—— "
          "否则「没人接这根线」会被读成「设备端确实没有可补的」，扫回静默失效")
    app_container_source = load("Seal/Application/AppContainer.swift")
    check("let deviceInstalledAppScanner = DeviceInstalledAppScanner(" in app_container_source
          and "deviceScanner: deviceInstalledAppScanner" in app_container_source,
          "Scan/wire: 生产路径必须由 AppContainer 接上真扫描器 —— "
          "漏接线不会编译失败，只会让扫回永远停在 skipped-not-wired")

    # R83: 安装失败的**归因**不得按错误码前缀一刀切（2026-09-25 用户诉求：
    #      「只要开了外部 LocalDevVPN，就一定不要以为 VPN 来影响所有体验」）。
    #
    # 现象：`AppsViewModel.settingsRoute(for:)` 里一条 `hasPrefix("SEAL-INSTALL-")`
    # 就把**全部**安装族错误路由到 `.localDevVPN` —— 包括与本地隧道毫无关系的那些：
    # `702s`（设备存储空间不足）、`702l`（免费账号 3 应用上限）、`702f`（DRM 元数据残留）、
    # `702t`（安装超时 —— 超时 ≠ 失败）、`711…730` / `735`（签名包内容类，需重新签名）、
    # `737` / `738`（需重启 Seal）、`716`（本机签名包记录不完整）。
    # 用户点弹窗上唯一的「恢复」按钮之后被送到一个**解决不了他问题**的页面。
    #
    # 同族第二处：`703`（设备配对不可用）/ `707`（无法刷新已安装应用）也带
    # `SEAL-INSTALL-` 前缀，落进 `InstallFailureActionPolicy.action(for:)` 的前缀兜底
    # ⇒ 界面给出「重新安装」按钮，而重装修不好一份失效的配对文件。
    r83_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    r83_route = load("Seal/Features/Settings/InstallFailureSettingsRoute.swift")
    r83_diag = load("Seal/Core/Installation/InstallChannelDiagnostic.swift")
    r83_progress = load("Seal/Features/Apps/SigningProgressView.swift")
    r83_channel = load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    r83_vpn = load("Seal/Infrastructure/Installation/SealVPNOnDemandActivator.swift")
    r83_tunnel = load("SealTunnel/PacketTunnelProvider.swift")
    r83_project = load("project.yml")
    r83_route_tests = load("SealTests/Settings/InstallFailureSettingsRouteTests.swift")
    r83_action_tests = load("SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift")

    check('InstallFailureSettingsRoute.route(for: failure)' in r83_vm
          and 'hasPrefix("SEAL-INSTALL-") { return .localDevVPN }' not in r83_vm,
          "R83①: `AppsViewModel.settingsRoute` 必须委派给 `InstallFailureSettingsRoute`，"
          "且不得再出现「前缀判断 ⇒ `.localDevVPN`」那条老路 —— 一条前缀判断就把全部安装码"
          "送去 LocalDevVPN 页，而其中大半与本地隧道无关；用户点「恢复」跳到解决不了问题的"
          "页面，正是「把所有问题都算到 VPN 头上」")

    r83_vpn_set = section_or_empty(
        r83_route,
        "    static let localDevVPNCodes: Set<String> = [",
        "    ]"
    )
    r83_expected_vpn = [
        "SEAL-INSTALL-701", "SEAL-INSTALL-705", "SEAL-INSTALL-706",
        "SEAL-INSTALL-706a", "SEAL-INSTALL-706b", "SEAL-INSTALL-706t",
        "SEAL-INSTALL-708", "SEAL-INSTALL-710",
    ]
    check(all(('"' + code + '"') in r83_vpn_set for code in r83_expected_vpn),
          "R83②: 通道码集合必须**逐个点名**列出 8 个码（701 / 705 / 706 / 706a / 706b / "
          "706t / 708 / 710）—— 少一个就会让那条失败退回「不跳转」，用户拿不到引导；"
          "多一个就会把无关失败送去 VPN 页")
    check(r83_vpn_set.count('"SEAL-INSTALL-') == 8,
          "R83③: 通道码集合必须**恰好 8 条**（6 条 recovery 恰为「检查是否打开 LocalDevVPN」"
          "＋ 706 由 `presentVPNRecovery` 配套 `pendingVPNAction` ＋ 706a 是设置页自己的码）"
          "—— 新增/删除通道类码时要同步这里与单测")
    check("usesBuiltInTunnel ? .pairing : .localDevVPN" in r83_vpn
          and "usesBuiltInTunnel ? \"检查设备连接后重试\" : \"打开 LocalDevVPN 后重试\"" in r83_vpn
          and "action: .openLocalDevVPN" in r83_vpn,
          "R83③b: 通道失败的 route 与恢复提示必须按运行中的签名身份分流")
    check("SEAL-INSTALL-703" not in r83_vpn_set and "SEAL-INSTALL-707" not in r83_vpn_set,
          "R83④: 通道码集合里**不得**出现配对码 703 / 707 —— 它们有各自的页面（`.pairing`），"
          "放进来会让同一个码在 `route(forCode:)` 里命中先判的那条、后判的静默失效")

    r83_pairing_set = section_or_empty(
        r83_diag,
        "    static let pairingCodes: Set<String> = [",
        "    ]"
    )
    check('"SEAL-INSTALL-703"' in r83_pairing_set and '"SEAL-INSTALL-707"' in r83_pairing_set,
          "R83⑤: `InstallFailureActionPolicy.pairingCodes` 必须显式列出 703 与 707 —— "
          "它是**单一真源**：`SigningProgressView.isPairingFailure` 与 "
          "`InstallFailureSettingsRoute.route` 都引用它，不要各自再抄一份")

    r83_action = section_or_empty(
        r83_diag,
        "    static func action(for code: String) -> InstallFailureAction? {",
        "\n    }"
    )
    check("pairingCodes.contains(code)" in r83_action
          and 'hasPrefix("SEAL-INSTALL-")' in r83_action
          and r83_action.index("pairingCodes.contains(code)")
              < r83_action.index('hasPrefix("SEAL-INSTALL-")'),
          "R83⑥: `action(for:)` 里配对码判定必须排在**前缀兜底之前** —— 顺序就是安全本身："
          "排到后面时 703 / 707 会被算成「重新安装」，界面给出一个改不了结果的按钮，"
          "而代码看起来仍然有配对判据（最难发现的一种退化）")

    check("InstallFailureActionPolicy.pairingCodes.contains(failure.code)" in r83_progress,
          "R83⑦: `SigningProgressView.isPairingFailure` 必须把 703 / 707 一并认成配对失败 —— "
          "它原先只认 `SEAL-PAIR-` 前缀，于是这两条会落到 `isInstallChannelFailure`，"
          "把「重新配对设备」按钮换成「重新安装」")

    check("struct SealVPNOnDemandActivator: VPNOnDemandActivating" in r83_vpn
          and "ProvisioningProfileReader.runningSealDistribution" in r83_vpn
          and "case .enterprise?" in r83_vpn
          and "return await LocalDevVPNOnDemandActivator().probeTunnel()" in r83_vpn
          and "func ensureTunnel() async -> Bool" in r83_vpn
          and "usesBuiltInTunnel ? .pairing : .localDevVPN" in r83_vpn
          and "usesBuiltInTunnel ? \"检查设备连接后重试\" : \"打开 LocalDevVPN 后重试\"" in r83_vpn
          and "10.7.0.1" in r83_tunnel and "10.7.0.2" in r83_tunnel
          and "reflectIPv4PacketToLoopback" in r83_tunnel
          and "com.apple.developer.networking.networkextension" in r83_vpn
          and "packet-tunnel-provider" in r83_vpn
          and "SealTunnel/SealTunnel.entitlements" in r83_project,
          "R83⑧: 仅企业签名 Seal 使用获授权的内置回环通道；其他签名必须保留外部 LocalDevVPN")

    r83_tunnel_routing = r83_channel + r83_vpn
    check("免费账号需先安装并打开外部 LocalDevVPN 软件" not in r83_tunnel_routing
          and "免费账号需使用外部 LocalDevVPN 软件" not in r83_tunnel_routing,
          "R83⑨: 通道分流必须按运行中的签名身份，而非 Apple ID 账户类型")

    check("func channelFailuresRouteToLocalDevVPN(" in r83_route_tests
          and "func nonChannelInstallFailuresDoNotRouteAnywhere(" in r83_route_tests
          and "func pairingPrefixedInstallFailuresRouteToPairing(" in r83_route_tests,
          "R83⑩: 必须有三个方向的单测 —— ① 通道码 ⇒ `.localDevVPN`；② 与 VPN 无关的安装码 "
          "⇒ `nil`（不跳转）；③ 703 / 707 ⇒ `.pairing`。源码断言只能证明「集合在」，"
          "证明不了「路由真的按集合走」")
    check("func pairingPrefixedInstallCodesAreNotReinstall(" in r83_action_tests,
          "R83⑪: `InstallChannelDiagnosticClassificationTests` 必须有 703 / 707 的回归单测 —— "
          "「不落进前缀兜底」这件事只在界面上可见，守卫与单测缺一不可")

    # R84: 续签「全部不重装」的闭环（2026-09-26，构建 46 真机）。
    #
    # 现象（用户原话「签名续签链路你弄坏了」＋「续签需要全部不重装」）：构建 46 日志
    # 01:24:24 → 01:29:40 这五分钟里，Seal 与 Guoguo 的续签**全部**回落成完整重签 + 重装。
    #
    # 根因 A：`ProfileOnlyRenewalPolicy.evaluate` 只看持久化记录，而 Seal 自身的记录由
    #   `SelfAppRegistrar` 维护 —— 它**从不写** `signedDeviceIdentifier` /
    #   `signingTargets` / `signedIPARelativePath`（⇒ `hasSignedArtifact` 恒为 false）
    #   ⇒ 2026-09-25 那次「不按身份排除 Seal」（R82）在真机上**一次都没生效过**。
    # 根因 B：`SEAL-PROFILE-363` 把「设备端核验未确认」当成回落条件 ⇒ 每次续签都重装。
    # 根因 C（🔴 **已被构建 47 真机推翻**）：R84 第一版判断「证书轮换自动撤销运行中 Seal 的证书」
    #   是续签中断的根因，于是在调用点加了「剔除运行中 Seal 的证书」的闸门。结果免费账号
    #  （1 个活动槽位 ＋ Seal 自己的证书覆盖安装后必然丢本机私钥）**彻底死锁**：签任何 App 都报
    #   `SEAL-CERT-204b`（3022）。⇒ 已撤销该闸门；安全性改由「排最后 + 撤销前 warning +
    #   末尾重签恢复」保证（R84⑥ 现在守的是这个**反向**契约）。
    #
    # ⚠️ 这几条守的是「**不得再退回按记录 / 按核验结果一刀切**」，不是「一定要走快路径」：
    #    运行产物身份读不出来时回落完整重签是**正确**行为。
    r84_policy = load("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift")
    r84_coord = load("Seal/Core/Signing/SigningCoordinator.swift")
    r84_portal = load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    r84_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    r84_material_policy = load("Seal/Core/Signing/SigningCertificateMaterialPolicy.swift")
    r84_policy_tests = load("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift")
    r84_material_policy_tests = load("SealTests/Signing/SigningCertificateMaterialPolicyTests.swift")
    r84_profile_only_flow = section_or_empty(
        r84_coord,
        "if useProfileOnlyRenewal {",
        "let originalURL = try await fileStore.fileURL("
    )
    r84_live_identity = section_or_empty(
        r84_policy,
        "static func liveIdentity(",
        "\n    static func pendingUpdateKind("
    )
    check("static func liveIdentity(" in r84_policy
          and "installedIdentity.canSafelyIdentifySigners," in r84_live_identity
          and "let targetTeamIdentifier = nonBlank($0.teamIdentifier) ?? teamIdentifier" in r84_live_identity
          and "mainTarget.bundleIdentifier.caseInsensitiveCompare(mappedMainBundleIdentifier) "
              "== .orderedSame" in r84_policy,
          "R84①: 续签准入必须有**记录之外的实时签名身份通道**，并验证签名者及目标身份 ✗ —— "
          "只认持久化记录时 Seal 自身永远不合格（`SelfAppRegistrar` 从不写 "
          "`signedDeviceIdentifier` / `signingTargets` / `signedIPARelativePath`）"
          "⇒ 每次续签都完整重签 + 自替换（构建 46：`SEAL-SELF-109` ＋ 续签被中断）。"
          "上游 SideStore 的 `refresh` 准入看的是**已安装产物的签名证书**，不看记录")
    check("return .eligible(targetBundleIdentifiers: liveTargets)" in r84_policy,
          "R84②: 实时身份命中并校验目标后必须直接判 `.eligible`，**不得**再走记录判据 ✗ —— "
          "否则「新增了通道」只是装饰：记录缺字段的应用（Seal 自身）照旧被拒")
    # ⚠️ 2026-09-26（R89）：准入改成「先算 `decision` 再进 guard」—— 判据本身没变
    #（`evaluate(app:liveIdentity:)` 仍然真的收到实时身份），但**调用形态**变了：
    # 原断言钉的是 `case .eligible = ProfileOnlyRenewalPolicy.evaluate(` 这段内联调用。
    # 断言必须跟着**新的调用形态**走，同时保留「算了却不用」这条真退化。
    r84_coord_code = strip_comments(r84_coord)
    check("let decision = ProfileOnlyRenewalPolicy.evaluate(app: app, liveIdentity: liveIdentity)"
          in r84_coord_code
          and "guard case .eligible = decision" in r84_coord_code
          and "await liveProfileOnlyIdentity(for: app)" in r84_coord_code,
          "R84③: 准入必须**真的用上**双通道 ✗ —— `liveProfileOnlyIdentity(for:)` 算了"
          "却不传给 `evaluate`，等于「上游算好了、下游又退回记录判据」——"
          "这正是本项目反复出现的「改了一半、看起来改完了」")
    # The only full-resign fallback in the profile-only path is Apple's explicit
    # inactive-certificate response; a device profile preflight would race injection.
    r84_profile_only_code = strip_comments(r84_profile_only_flow)
    check("DeviceProfileInspector.containsProfile(" not in r84_profile_only_code
          and 'where failure.code == "SEAL-PROFILE-335"' in r84_profile_only_code,
          "R84④: profile-only must avoid device preflight and fall back only when Apple rejects the active certificate")
    r84_device_binding = section_or_empty(
        r84_policy,
        "static func isBoundToCurrentDevice(",
        "\n    /// 准入通过后取"
    )
    check("static func isBoundToCurrentDevice(" in r84_policy
          and "return nonBlank(deviceIdentifier) != nil" in r84_device_binding
          and "liveIdentity.mainBundleIdentifier.caseInsensitiveCompare(mappedBundleIdentifier) != .orderedSame"
              in r84_device_binding
          and "signedDeviceIdentifier" not in r84_device_binding,
          "R84⑤: 使用本轮设备标识及实时 Bundle ID 核验；不把旧设备快照当额外门槛 ✗ —— "
          "换设备时由 Apple 当前设备注册状态和新描述文件决定")
    # ⚠️ 这一段守的是**反向**契约（2026-09-26，构建 47 真机）：R84 第一版在这里加了
    # 「剔除运行中 Seal 的证书」的闸门，结果免费账号（只有一个活动槽位，而 Seal 自己的
    # 证书在覆盖安装后必然丢失本机私钥）**彻底死锁** —— 签任何 App 都报
    # `SEAL-CERT-204b`（3022 名额满），用户「啥也干不了」。
    # ⇒ 安全网不是「不撤」，而是「**排到最后** + 撤销前 warning + 末尾重签恢复」。
    # ⚠️ 必须 `strip_comments` 之后再判 `not in`：本段上面那几行注释里就写着闸门的名字。
    r84_portal_code = strip_comments(r84_portal)
    check("SigningCertificateRotationGate" not in r84_portal_code
          and "candidatesExcludingRunningSealCertificate" not in r84_portal_code
          and "guard rotationCandidates.isEmpty == false else {" not in r84_portal_code
          and "candidates: candidates," in r84_portal_code
          and "if candidate.isRunningSealCertificate { return 3 }" in r84_material_policy,
          "R84⑥: 证书轮换**必须**能撤到「运行中 Seal」那一张，且它必须排在**最后** ✗ —— "
          "把 Seal 的证书从候选里剔除 = 免费账号（只有一个活动槽位）**永久死锁**："
          "它覆盖安装后必然丢本机私钥，剔除后就再也建不出新证书，"
          "签任何 App 都报 `SEAL-CERT-204b`（3022）。构建 47 真机实测三条路径全被拦死。"
          "安全性由「排最后 + 撤销前 warning + 末尾重签恢复」保证，不靠「不撤」")
    r84_reconcile = section(
        r84_vm,
        "private func reconcileInstalledAppsWithDevice(userInitiated: Bool, records installedRecords: [AppRecord]) async -> Bool {",
        "private func ",
    )
    operation_coordinator_source = load("Seal/Application/OperationCoordinator.swift")
    operation_coordinator_tests = load("SealTests/ApplicationOperationCoordinatorTests.swift")
    device_reconcile_conflict_at = r84_reconcile.find(
        "if operationCoordinator?.hasDeviceSessionConflict == true"
    )
    device_reconcile_write_guard = section_or_empty(
        r84_reconcile,
        "if operationCoordinator?.hasDeviceSessionConflict == true {",
        "removeDuplicateInstalledRecords",
    )
    device_reconcile_mutation_at = r84_reconcile.find("removeDuplicateInstalledRecords")
    conflict_property = section(
        operation_coordinator_source,
        "var hasDeviceSessionConflict: Bool {",
        "func beginWaiting("
    )
    check(r84_reconcile.count("if operationCoordinator?.hasDeviceSessionConflict == true {") == 1
          and "installedAppRefreshPendingAfterOperation = true" in device_reconcile_write_guard
          and "return false" in device_reconcile_write_guard
          and device_reconcile_conflict_at > r84_reconcile.find("var missingOnDevice")
          and device_reconcile_conflict_at < device_reconcile_mutation_at
          and "case .signing, .installing, .renewing:" in conflict_property
          and "case .resettingPairing, .scanningDeviceInventory, .managingDeviceProfiles," in conflict_property
          and "func pairingAndProfileMaintenanceDoNotHideLocalInstalledApps()" in operation_coordinator_tests,
          "R84⑦: list reconciliation may read during other work; only app-changing device writes defer record mutations")
    check("func liveIdentityAdmitsAnAppWhoseRecordIsIncomplete()" in r84_policy_tests
          and "teamIdentifier: \"\"" in section_or_empty(
              r84_policy_tests,
              "func liveSignerIdentityWithoutAProfileUUIDCanRenewProfiles()",
              "// MARK: - 「已导入的更新源尚未安装」"
          )
          and "let mismatchedExtension = SignedTargetIdentity(" in r84_policy_tests
          and "let mismatchedSignerExtension = SignedTargetIdentity(" in r84_policy_tests
          and "func liveIdentityForADifferentBundleIdentifierDoesNotAdmitTheRecord()"
              in r84_policy_tests
          and "func incompleteLiveIdentityIsNeverAnAdmissionTicket()" in r84_policy_tests
          and "func liveIdentityPathDoesNotRequireAPersistedDeviceBinding()" in r84_policy_tests
          and "func capacityRecoveryStillOffersTheRunningSealCertificateWhenItIsTheOnlyOne()"
              in r84_material_policy_tests,
          "R84⑧: 必须有两个方向的单测 —— ① 实时身份完整 ⇒ 放行；② 身份读不出来 / "
          "Bundle ID 对不上 ⇒ 照旧回落；③ 轮换候选**唯一**是运行中 Seal 的证书时，"
          "候选**不得**为空（它排最后但仍可撤）。源码断言只能证明「结构在」，"
          "证明不了「真的放行」")
    r84_record_gate = strip_comments(section_or_empty(
        r84_policy,
        "static func evaluate(app: AppRecord) -> Decision {",
        "\n    /// 从「运行包身份」"
    ))
    check("if app.isSeal {" in r84_record_gate
          and "app.signedDeviceIdentifier" in r84_record_gate
          and "app.hasSignedArtifact" in r84_record_gate
          and "app.signingTargets" in r84_record_gate
          and ".isSubset(of:" in r84_record_gate
          and "func sealRecordFallbackRequiresPersistedIdentityTargetsAndArtifact()"
              in r84_policy_tests,
          "R84⑨: Seal 的实时身份缺失或不匹配时，记录回退必须核对完整签名身份、目标和已装产物 ✗ —— "
          "部分记录不得继续放行 profile-only")

    # R85: 普通 profile-only 续签由 Apple 当前证书与描述文件状态裁决；Seal 首次接管是协调层的一次性例外。
    r85_policy = load("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift")
    r85_coord = load("Seal/Core/Signing/SigningCoordinator.swift")
    r85_present = load("Seal/Features/Apps/AppPresentation.swift")
    r85_progress = strip_comments(load("Seal/Features/Apps/SigningProgressView.swift"))
    r85_detail = load("Seal/Features/Apps/AppDetailView.swift")
    r85_sheet = load("Seal/Features/Apps/InstalledAppActionSheet.swift")
    r85_policy_tests = load("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift")
    r85_present_tests = load("SealTests/Apps/AppPresentationTests.swift")
    r85_portal = load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")

    check("enum LocalCertificateAvailability" in r85_policy
          and "case undetermined" in r85_policy
          and "case ready" in r85_policy
          and "case missingPrivateKey" in r85_policy
          and "needsFullResign" not in r85_policy,
          "R85①: 本机私钥状态只用于说明；缺私钥不能被定义成必须完整重签")

    r85_availability = section_or_empty(
        r85_policy,
        "    static func localCertificateAvailability(",
        "\n    /// 把「账号密钥表」"
    )
    check("guard let secret, let serialNumber = nonBlank(certificateSerialNumber) else { return .undetermined }"
          in squash(strip_comments(r85_availability))
          and "SigningCertificateMaterialPolicy.availableCertificate(" in r85_availability
          and "? .missingPrivateKey : .ready" in squash(r85_availability),
          "R85②: 私钥状态需区分读不到与确认缺失，但不得决定续签路径")

    check("for app in apps where app.belongsInInstalledList {" in r85_policy
          and "certificateSerialNumber: app.certificateSerialNumber" in r85_policy,
          "R85③: 本机私钥状态只展示在已安装应用，并按该应用记录读取")

    check('static let localCertificateRebuildNote = "本机未保存此证书私钥"' in r85_present
          and "static let localCertificateRebuildDetail" in r85_present,
          "R85④: 私钥说明文案必须统一维护")

    r85_note_fn = section_or_empty(
        r85_present,
        "    static func localCertificateNote(",
        "\n    /// 证书序列号展示值"
    )
    check(r85_note_fn.count("availability == .missingPrivateKey ?") == 2,
          "R85⑤: 详情与进度文案只说明确认缺少私钥，不暗示一定要完整重签")

    check("AppSigningPresentationHelpers.localCertificateCompactNote(" in r85_progress
          and "AppSigningPresentationHelpers.localCertificateNote(" in r85_detail
          and 'metadataRow("Apple 证书", certificateStatus' in r85_sheet
          and 'case .missingPrivateKey: "本机无私钥"' in r85_sheet,
          "R85⑥: 进度、详情和操作抽屉展示一致的本机私钥状态")

    r85_gate = section_or_empty(
        r85_coord,
        "    private func shouldUseProfileOnlyRenewal(",
        "\n    private func renewProfilesOnly("
    )
    r85_gate_code = strip_comments(r85_gate)
    check("effectiveCertificateSerialNumber(" in r85_gate_code
          and "localCertificateMaterialBlock(" not in r85_gate_code
          and "SigningCertificateMaterialPolicy" not in r85_gate_code
          and "SEAL-PROFILE-364" not in r85_gate_code,
          "R85⑦: profile-only 准入不得因本机私钥缺失而降级完整重签")

    r85_certificate = section_or_empty(
        r85_portal,
        "    private func existingProfileOnlyCertificate(",
        "\n    private static func shouldRetryWithFreshSigningCertificate("
    )
    check("fetchCertificates(team: team, session: session)" in r85_certificate
          and "SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)" in r85_certificate
          and "== SigningCertificateSelectionPolicy.normalizedSerialNumber(expectedSerialNumber)" in r85_certificate
          and "SigningCertificateMaterialPolicy.availableCertificate" not in r85_certificate,
          "R85⑧: profile-only 证书必须按 Apple 当前清单核验，不要求本机持有私钥")

    check("func missingLocalPrivateKeyDoesNotImplyProfileRenewalNeedsAFullResign()" in r85_policy_tests
          and "func unreadableSecretOrMissingSerialIsNeverReportedAsMissingPrivateKey()" in r85_policy_tests
          and "func availabilityIsComputedOnlyForInstalledAppsAndByTheirOwnAccount()" in r85_policy_tests,
          "R85⑨: 覆盖缺私钥不拦续签、未知状态不误报及只展示已安装应用")
    check("func localCertificateNoteOnlySpeaksWhenTheDeviceIsReallyMissingTheKey()"
          in r85_present_tests,
          "R85⑩: 私钥状态文案 helper 必须有单测")

    r85_bootstrap = strip_comments(load("Seal/Core/Renewal/SelfSigningIdentity.swift"))
    r85_bootstrap_tests = load("SealTests/Settings/SelfManagementPresentationTests.swift")
    check("enum SelfSigningBootstrapPolicy" in r85_bootstrap
          and "guard isSeal" in r85_bootstrap
          and "return signerHasLocalPrivateKey == false" in r85_bootstrap
          and r85_coord.count("SelfSigningBootstrapPolicy.requiresFullResign(") == 2
          and "func keylessSealSignerRequiresOneFullResign()" in r85_bootstrap_tests,
          "R85⑪: 只有无本机私钥的 Seal 首次接管才完整重签；预测、执行与纯函数回归必须同步")

    # R86: 子流程的阶段**不得覆盖父会话**（2026-09-26 构建 48 真机，用户需求②）。
    #
    # 用户原话：「签名新 ipa 容易出现到安装步骤后又重签一次」。
    #
    # 真机日志逐行印证：父会话是 Guoguo 的续签，10:07:44 已经进入 `verifying`（安装已返回），
    # 紧接着 10:07:44-10:07:47 被**子流程**（证书轮换事务里重签 Seal）推来的
    # `waitingForChannel` / `preparingAccount` / `preparingBundle` / `preparingCertificate`
    # 覆盖 ⇒ 抽屉在装完之后跳回签名阶段 ⇒ 用户看到「又重签一次」。
    #
    # 根因：`updateSigningStage` 收到阶段后**无条件**写 `signingSession?.status`
    #（R66 让信号带上了主体，但状态层没有按主体分叉）。
    #
    # ⚠️ 修的时候**不能顺手把 Seal 自替换的「回主屏」也关掉**（那是 R66 的正向契约）：
    #   它的判据是「**Seal** 被覆盖安装」，与父会话是谁无关 ——
    #   构建 31 真机就是因为拿会话主体去判，子流程里恒假，installd 一直等旧进程让位。
    # ⚠️ 子流程的「首次进入安装阶段」闸门必须落在**子流程自己的**簿记上：
    #   父会话的 `InstallStageTimeline` 收不到子流程的阶段（这正是本次的修复），
    #   拿它当闸门等于没有闸门。
    r86_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    r86_update = load("Seal/Core/Signing/SigningStageUpdate.swift")
    r86_tests = load("SealTests/Signing/SigningStageAttributionTests.swift")

    check("enum SigningStageAttribution" in r86_update
          and "static func target(for subject: SigningStageSubject?, sessionAppID: UUID?) -> Target"
              in r86_update
          and "case otherApp(SigningStageSubject)" in r86_update
          and "static func isFirstInstallEntry(entering stage: SigningStage, previous: SigningStage?) -> Bool"
              in r86_update,
          "R86①: 阶段归属必须抽成**纯判据**（`SigningStageAttribution`）✗ —— "
          "它的错法只在真机上表现为「抽屉显示了别人的阶段」，不崩、不编译失败，只能靠单测钉住")

    r86_session_branch = section_or_empty(
        r86_vm,
        "        case .session:\n",
        "        case .otherApp(let other):"
    )
    r86_other_branch = section_or_empty(
        r86_vm,
        "        case .otherApp(let other):",
        "\n    }\n"
    )
    check("signingSession?.status = .running(stage)" in r86_session_branch
          and "signingSession?.status =" not in r86_other_branch
          and "signingSession?.installStartedAt =" not in r86_other_branch
          and "signingSession?.stageStartedAt =" not in r86_other_branch,
          "R86②: **只有属于会话主体**的阶段才写父会话的显示状态 ✗ —— "
          "子流程（证书轮换里重签的另一个 App）写进去就是用户看到的"
          "「签名到安装步骤后又重签一次」（构建 48 真机 10:07:44-10:07:47）")

    check("SelfInstallAutoBackground.returnToHomeAfterSealUpload(" in r86_other_branch,
          "R86③: 子流程里 **Seal 自替换的「回主屏」必须保留** ✗ —— "
          "这条判据是「Seal 被覆盖安装」，与父会话是谁无关；"
          "构建 31 真机就是因为拿会话主体去判，子流程里恒假，installd 一直等旧进程让位"
          "（`waitForSelfReplacement` 的 894 秒上限）")

    check("SigningStageAttribution.isFirstInstallEntry(" in r86_other_branch
          and "rotationSubflowStage" in r86_other_branch,
          "R86④: 子流程的「首次进入安装阶段」闸门必须落在**子流程自己的簿记**上 ✗ —— "
          "父会话的 `InstallStageTimeline` 收不到子流程的阶段，拿它当闸门等于没有闸门，"
          "`.installing` 被重复推送时会排出多个「回主屏」任务")

    check(r86_vm.count("rotationSubflowStage = nil") == 2,
          "R86⑤: 开新会话（`startSigning`）与重试（`restartSigning`）都**必须**清空子流程簿记 ✗ —— "
          "上一轮留下的「上次停在 .installing」会让本轮 Seal 自替换的「回主屏」判据拿不到 "
          "`.restart`（静默不触发）")

    check("func stageFromAnotherAppNeverBelongsToTheSession()" in r86_tests
          and "func missingSubjectMeansTheSessionItself()" in r86_tests
          and "func installEntryGateFiresOnlyOncePerSubflow()" in r86_tests
          and "func sealSelfReplacementIsStillRecognisedFromTheSubflow()" in r86_tests,
          "R86⑥: 必须有四个方向的单测 —— ① 别人的阶段 ⇒ `.otherApp`；"
          "② 不传 subject ⇒ 等价于会话主体（旧调用点全靠它）；"
          "③ 闸门只触发一次；④ 子流程里 Seal 的阶段**仍**被认出来（R66 的反向契约）。"
          "源码断言只能证明「分支在」，证明不了「归属判对了」")

    # R87: 阶段文案必须与**真实发生的操作**对应（2026-09-26 构建 48 真机，用户需求④：
    # 原话「将签名链路和续签和安装实际的真实操作对应的文案写精准，没有做的事不写」）。
    #
    # 两处具体错法（都属「宣称一件没发生的事」）：
    #   · `.preparingCertificate` 写「正在申请证书」，而这一阶段做的是
    #     「读远端列表 → 查本机私钥 → 决定复用 / 撤销重建」，**绝大多数时候是复用**
    #     （真机日志紧随其后的是「证书决策：复用 Apple 生效列表中的本机证书 …976EFE08」）；
    #   · `.preparingAppID` 写「正在注册 Bundle ID」，而这一阶段先读账号已有的 App ID，
    #     只对缺失的发注册请求（真机日志：「本次需 1 个…需新注册 0 个」）。
    #
    # ⚠️ 同类错法历史上把用户推进过死循环：`.preparingBundle` 曾被算进「正在验证 Apple ID」，
    #   用户盯着那行等了 2 分钟，跑去重新验证 Apple ID，然后被限流。
    r87_stage = load("Seal/Core/Signing/SigningStage.swift")
    r87_copy_tests = load("SealTests/Signing/SigningStageCopyTests.swift")
    r87_stage_code = strip_comments(r87_stage)


    check("正在注册 Bundle ID" not in r87_stage_code,
          "R87②: App ID 阶段不得再写「正在注册 Bundle ID」✗ —— 它先读账号已有列表，"
          "只对缺失的发注册请求；复用那一轮一个都不注册（真机「需新注册 0 个」）")

    check("已注册" not in r87_stage_code
          and 'return "已准备 ' in r87_stage_code,
          "R87③: App ID 阶段的计数行必须报「**已准备**」而不是「已注册」✗ —— "
          "`ApplePortalSigningService` 是在 App ID **解析完成**（复用的 + 新建的都算）之后"
          "才上报计数（那里的注释原文：「用**已就绪的个数**而不是循环下标」）")

    check('return "正在准备证书"' in r87_stage_code
          and 'return "正在核对 App ID"' in r87_stage_code,
          "R87④: 两条文案的**新写法**必须在位 ✗ —— 只断言旧文案不在，"
          "把整段删空也能通过（那是「绿着坏掉」）")

    check("func certificateStageNeverClaimsItIsApplyingForACertificate()" in r87_copy_tests
          and "func appIDStageNeverClaimsItIsRegisteringWhenItOnlyChecks()" in r87_copy_tests
          and "func appIDWorkUnitsCountWhatIsReadyNotWhatWasRegistered()" in r87_copy_tests,
          "R87⑤: 必须有三个方向的单测 —— ① 证书阶段不说「申请」；② App ID 阶段不说「注册」；"
          "③ 计数行报的是「已准备」。文案类不变量只有单测能钉住「说的是不是真的」")

    # ── R88：已安装页对账必须做**阳性对照**（2026-09-26 构建 49 真机复盘）──────────
    #
    # `reconcileInstalledAppsWithDevice` 用设备查询结果**决定删不删本地记录**，而它的下游
    # `delete` 会连带 `fileStore.removeApp` 删掉本地文件。姊妹路径
    #（`DeviceInstalledAppScanner.confirmedInstalledBundleIdentifiers`、`DeviceProfileCleaner`）
    # 都有「拿确定装着的 Seal 自己先问一次」这道网，唯独这里漏了 —— 而它们调的是**同一个**
    # `Minimuxer.isAppInstalled`：Lockdown 路径下它的实现是 `inst.lookup(appId:) != nil`，
    # 而 Rust 侧把 RPC 失败与「没查到」返回成**同一个空指针** ⇒ 通道半坏时它对**每一个**
    # Bundle ID 静默答「没装」（不抛错、只答否），而 `InstalledAppDeviceVerifier` 只能抓到
    # **抛错**的失败（404 / 超时 / 冷却）⇒ 没有这一步，「通道说假话」与「App 真的没装」
    # 在代码里完全同形。真机先例：`DeviceProfileCleaner` 的注释里就留着
    # 「阳性对照未通过（com.mjorb.seal.<TEAM_ID> 被答成未安装）」—— 同一个 API、同一台设备。
    r88_vm = load("Seal/Features/Apps/AppsViewModel.swift")
    r88_body = section_or_empty(
        r88_vm,
        "private func reconcileInstalledAppsWithDevice(",
        "private func installedBundleIdentifier(for app: AppRecord) -> String? {"
    )
    r88_code = strip_comments(r88_body)
    r88_flat = squash(r88_code)

    check("controlBundleID = Bundle.main.bundleIdentifier" in r88_flat,
          "R88①: 已安装页对账必须拿**正在运行的 Seal 自己**做阳性对照 ✗ —— "
          "姊妹路径都有这一步，而这里的下游是 `delete`（连带删本地文件）")

    check("installedAppScanner.scanUserApplications()" in r88_flat
          and "InstalledAppRefreshProbePolicy.hasPositiveControl(" in r88_flat
          and re.search(
              r"InstalledAppDeviceVerifier\.isInstalled\(\s*"
              r"bundleIdentifier:\s*controlBundleID,\s*"
              r"operationCoordinator:\s*operationCoordinator\s*\)",
              r88_code
          ) is not None,
          "R88②: 阳性对照必须来自真实设备清单或设备查询 ✗ —— 只取到 Bundle ID 不算对照")

    r88_control_at = r88_flat.find("guard controlInstalled else")
    r88_collect_at = r88_flat.find("var missingOnDevice")
    r88_delete_at = r88_flat.find("mutations.append(await markMissingOnDevice(app))")
    check(r88_control_at >= 0 and r88_collect_at >= 0 and r88_delete_at >= 0
          and r88_control_at < r88_collect_at < r88_delete_at,
          "R88③: 阳性对照必须排在「收集缺失」与状态变更**之前** ✗ —— "
          "排到后面时代码看起来仍然有对照，但列表已经被错误改写（顺序就是安全本身）")

    check("return false" in squash(section_or_empty(
              r88_code, "guard controlInstalled else {", "var missingOnDevice: [AppRecord] = []")),
          "R88④: 对照未通过必须**整轮中止**（`return false`）✗ —— "
          "「继续问剩下的」只会让更多记录被一条不可信的通道判定")

    check(r88_code.count("SEAL-INSTALL-739") == 2
          and r88_code.count("本轮一条记录都不删") == 2,
          "R88⑤: 阳性对照的两条中止路径都要留痕（`SEAL-INSTALL-739` ×2 ＋ "
          "「本轮一条记录都不删」×2）✗ —— 「本轮一条都没删」只有日志能证明；"
          "⚠️ 码必须是**新**的（709 已是 `MinimuxerInstallChannel` 的「安全握手未完成」）")

    check("return false" in squash(section_or_empty(
              r88_code, "guard let controlBundleID", "let deviceSnapshot:")),
          "R88⑥: 拿不到对照 Bundle ID 也必须 fail closed（`return false`）✗ —— "
          "对照缺失时「当作通过」等于把整道网拆掉")

    # ── R89：「记录里的源包版本 ≠ 正在运行的版本」⇒ 不得走 profile-only 快路径 ─────────
    #
    # 用户 2026-09-26 实测（原话）：「我是将 1.3.20 直接导入 1.3.19 的 seal 里，它没有在待签名页
    # 而是在已安装显示了 1.3.20 版，点续签是直接续签了，但是关于里还是 1.3.19 —— 是不是续签的
    # 还是 1.3.19、显示的是 1.3.20」。
    #
    # 根因：覆盖更新（`ImportWorkflow.makeSelfUpdateRecord` / `makeInstalledUpdateRecord`）
    # **刻意**把记录写成**新导入包**的版本号并置 `hasPendingSelfUpdateSource` —— 这条记录要
    # 保留新版本号，等下一次安装生效（否则更新源与「已安装列表显示的版本号」都会丢）。
    # 而实时身份通道原先只比对 **Bundle ID 相等** ⇒ 放行 profile-only
    #（只换描述文件、**从不安装**）⇒ 新版本永远装不上，界面却一直显示新版本号。
    #
    # ⚠️ 判据必须是**版本比较**，不能用 `hasPendingSelfUpdateSource`：那个标志对 Seal
    # **永远清不掉**（自替换安装成功后进程被系统换掉，清标志那行走的是普通安装路径；
    # 而 `SelfAppRegistrar` 的待安装分支刻意一直保留它）⇒ 拿它当判据会把快路径永久关停，
    # 那正是 1.3.17「续签全都要重装」的坑。
    #
    # ⚠️ 也不能只看「记录版本更新」这一侧：两边任一读不出来时**不得声称**有待安装更新，
    # 否则会把一次正常的续签说成必须重装（与 R85 的 `.undetermined` 同一条纪律）。
    r89_policy = load("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift")
    r89_coord = load("Seal/Core/Signing/SigningCoordinator.swift")
    r89_present = load("Seal/Features/Apps/AppPresentation.swift")
    r89_detail = load("Seal/Features/Apps/AppDetailView.swift")
    r89_sheet = load("Seal/Features/Apps/InstalledAppActionSheet.swift")
    r89_policy_tests = load("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift")
    r89_present_tests = load("SealTests/Apps/AppPresentationTests.swift")
    r89_index = load("docs/qa/log-code-index.md")

    r89_judge = section_or_empty(
        r89_policy,
        "    static func pendingUpdateKind(",
        "\n    static func hasPendingUpdateSource("
    )
    check("Version.compare(recorded, running)" in r89_judge
          and "nonBlank(recordedVersion)" in r89_judge
          and "nonBlank(runningVersion)" in r89_judge,
          "R89①: 「有已导入的更新源」判据必须是**版本比较**（经 pendingUpdateKind 分类），"
          "且两边任一读不出来时返回 `none`/`false` ✗ —— "
          "读不出来就说「有待安装」会把一次正常的续签说成必须重装；"
          "而改用 `hasPendingSelfUpdateSource` 更糟：它对 Seal 永远清不掉 ⇒ 快路径被永久关停")

    r89_live_eval = section_or_empty(
        r89_policy,
        "    static func evaluate(\n",
        "\n    /// 准入通过后判定「设备绑定」是否成立。"
    )
    check("hasPendingUpdateSource(" in r89_live_eval
          and "liveIdentity.runningVersion" in r89_live_eval
          and ".requiresFullResign(.pendingSelfUpdateSource)" in r89_live_eval,
          "R89②: 实时身份通道必须比对「记录版本 vs 运行版本」，不一致就回落完整重签 ✗ —— "
          "只看 Bundle ID 相等会把「已导入 1.3.20、实际跑着 1.3.19」判成合格，"
          "于是新版本永远装不上而界面一直显示新版本号")

    check(r89_policy.count("let runningVersion: String") == 1
          and "runningVersion: resolvedRunningVersion" in r89_policy
          and "let resolvedRunningVersion = nonBlank(runningVersion) else {" in r89_policy,
          "R89③: 运行版本必须随实时身份一起取出，并过 `nonBlank` 守卫 ✗ —— "
          "空串会被 `Version.compare` 当成 0，与任何真实版本都不等 ⇒ 误判成「有待安装更新」")

    r89_live_identity_fn = section_or_empty(
        r89_coord,
        "    private func liveProfileOnlyIdentity(for app: AppRecord) async -> LiveProfileOnlyIdentity? {",
        "\n    private func shouldUseProfileOnlyRenewal("
    )
    # 规矩盒子化后：liveIdentity 委托给 policy；SelfManagedRenewalPolicy 读 Bundle.main，
    # DefaultRenewalPolicy 返回 nil（第三方读 Bundle.main 会得到 Seal 自己的身份，造成假阳性）。
    r89_policy_file = load("Seal/Core/Renewal/SealRenewalPolicy.swift")
    check("runningVersion: installedIdentity?.version," in r89_policy_file
          and "await policy(for: app).liveIdentity(for: app)" in r89_live_identity_fn,
          "R89④: 调用点必须传**正在运行的版本**（`installedIdentity?.version`），"
          "且仍只在自管理应用时读 ✗ —— 只读签名身份快照，"
          "对第三方 App 用它会得到 Seal 自己的版本（假阳性）；"
          "而传成 `app.version`（记录版本）会让这条判据恒假 —— 那正是本次要修的 bug")
    check("func liveIdentity(for app: AppRecord) async -> LiveProfileOnlyIdentity? {\n        nil\n    }" in r89_policy_file,
          "R89④b: 第三方规矩的 liveIdentity 必须返回 nil，绝不读 Bundle.main")

    r89_gate = section_or_empty(
        r89_coord,
        "    private func shouldUseProfileOnlyRenewal(",
        "\n    private func renewProfilesOnly("
    )
    # ⚠️ 必须 `strip_comments` 之后再判：这段代码**上面就有一行注释**写着
    # `SEAL-PROFILE-365`（解释「为什么这次没走快路径」）—— 直接用 `in` 会被注释满足，
    # 把 `code:` 改名的变异判成「有判别力」，留痕其实已经没了（2026-09-26 实测：⑤b NO POWER）。
    r89_gate_code = strip_comments(r89_gate)
    check('code: "SEAL-PROFILE-365"' in r89_gate_code
          and "if case .requiresFullResign(.pendingSelfUpdateSource) = decision" in r89_gate_code
          and "let decision = ProfileOnlyRenewalPolicy.evaluate(" in r89_gate_code,
          "R89⑤: 这条拒绝必须**留痕**（`SEAL-PROFILE-365`），且归因**精确**"
          "（只认这一个 case）✗ —— guard 里只判 `case .eligible`，被拒的理由会被吞掉，"
          "真机只能看到「需要完整重签并安装」而查不出为什么；"
          "把所有拒绝都算到这一条头上则会误导排查")

    check('case .pendingSelfUpdateSource: "已导入的更新源尚未安装"' in r89_policy,
          "R89⑥: `describe(_:)` 必须给这条理由一句可读说明 ✗ —— "
          "新 case 漏了它，日志里就会出现一个没有解释的枚举名")

    check("| `SEAL-PROFILE-365` |" in r89_index,
          "R89⑦: 新日志码必须登记进 `docs/qa/log-code-index.md` 的**主表** ✗ —— "
          "用户发来日志时第一件事就是查码表")

    check("AppSigningPresentationHelpers.pendingUpdateNote(" in r89_detail
          and 'Text(app.needsIPAImport ? "v\\(app.version) · 设备已安装" : "v\\(app.version) · \\(app.size.sealFormattedByteCount)")' in r89_sheet
          and "static func pendingUpdateNote(" in r89_present
          and "ProfileOnlyRenewalPolicy.hasPendingUpdateSource(" in r89_present
          and "guard app.isSeal," in r89_present,
          "R89⑧: 详情页必须说清「列表上的版本号是**待安装的源包**」，操作抽屉仍须展示"
          "该源包版本；判据与准入必须同源、且只对 Seal 生效 ✗ —— "
          "操作抽屉按已确认设计只保留五项签名事实，完整的安装解释不能恢复到那里；"
          "拿 Seal 的运行版本去比第三方应用的记录版本则必然误报")

    check("func liveIdentityRefusesProfileOnlyWhileAnImportedUpdateIsNotInstalledYet()"
          in r89_policy_tests
          and "func pendingUpdateSourceIsClaimedOnlyWhenBothVersionsAreComparable()"
              in r89_policy_tests
          and "func unreadableRunningVersionIsNeverAnAdmissionTicket()" in r89_policy_tests,
          "R89⑨: 必须有三个方向的单测 —— ① 版本不一致 ⇒ 回落完整重签、一致 ⇒ 回快路径；"
          "② 判据三态（读不出来**不声称**）；③ 运行版本读不出来 ⇒ 整条通道放弃。"
          "源码断言只能证明「结构在」，证明不了「判对了」")

    check("func pendingUpdateNoteOnlySpeaksWhenTheRecordDescribesSomethingNotInstalledYet()"
          in r89_present_tests,
          "R89⑩: 文案 helper 必须有单测 —— 版本一致 / 第三方应用 / 运行版本读不到"
          "都必须返回 `nil`（「只在真的有待安装更新时才说话」这件事只在界面上可见）")

    # ── R90：「不打开 App 的后台自动续签」必须真的能在后台跑完 ─────────────────────
    #
    # 需求原话（2026-09-26）：「做到不打开 seal，自己设置好快捷指令包括所需网络条件后，
    # 后台自动续签」。这条链路是**三层拼装**：① 保活（静音音频无限循环）
    # ② 触发（App Intent ＋ 快捷指令，只负责点火）③ 网络（LocalDevVPN）。
    #
    # 🔴 本项目**原有**的「后台保活」只有 `UIApplication.beginBackgroundTask`
    # （约 30 秒、一次性，见 `SigningCoordinator.swift:306-320` / `:1813-1821`）
    # —— 只在**已经在前台发起**的续签里兜底，**没有任何东西能让 App 在后台长期活着**。
    # 所以这一轮补的是第 ① 与第 ② 层，而两层**缺一层整条链路就不成立**：
    #   · 只有触发、没有保活 ⇒ 点火后进程被挂起，大包续签半途而废；
    #   · 只有保活、没有触发 ⇒ 用户还是得手动打开 App。
    # ⚠️ 这一整块在真机上是**静默**的（后台没有界面、用户看不见）⇒ 判据只能落在
    # 源码 ＋ 日志码 ＋ 单测上，不能靠「用户会看到」。
    r90_project = load("project.yml")
    r90_service = load("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift")
    r90_app = load("Seal/App/SealApp.swift")
    r90_env = load("Seal/Application/SealAppEnvironment.swift")
    r90_intent = load("Seal/Features/Intents/SealRenewalIntent.swift")
    r90_view_model = load("Seal/Features/Apps/AppsViewModel.swift")
    r90_container = load("Seal/Application/AppContainer.swift")
    r90_tests = load("SealTests/Background/BackgroundKeepAliveTests.swift")
    r90_index = load("docs/qa/log-code-index.md")

    # ⚠️ `project.yml` 里 `#` 注释不会被 `strip_comments` 剥掉（它只认 Swift 的 `//`），
    # 而本轮的注释里**正好写了** `UIBackgroundModes` 这个词 ⇒ 判据必须带上缩进与列表项，
    # 否则「注释里的那个词」会把变异满足掉（skill 规则 1 的同族坑）。
    check("\n        UIBackgroundModes:\n          - audio\n" in r90_project,
          "R90①: `UIBackgroundModes` 必须声明 `audio` ✗ —— "
          "静音音频只有在声明了 audio 后台模式时才能让进程在后台不被挂起；"
          "少了它，`AVAudioSession` 配得再对也只在**前台**有效")

    r90_service_code = strip_comments(r90_service)
    check("try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])"
          in r90_service_code
          and "try session.setActive(true)" in r90_service_code,
          "R90②: 保活必须用 `.playback` ＋ `.mixWithOthers` 并激活会话 ✗ —— "
          "类别不是 playback 时后台不生效；不带 `mixWithOthers` 会抢占用户正在听的音频"
          "（保活把用户的音乐掐掉是不可接受的副作用）")

    check("player.numberOfLoops = -1" in r90_service_code,
          "R90③: 静音音频必须无限循环（`numberOfLoops = -1`）✗ —— "
          "只播一遍的话 1 秒之后保活就结束了，而日志里仍然是「已启动」（最难查的那种）")

    check("player.volume = 0.01" in r90_service_code,
          "R90④: 音量必须是 `0.01`，**不能是 0** ✗ —— "
          "完全静音时系统可能判定为「没有在播放」而不予保活；"
          "上游 SideStore 用的正是 0.01（`BackgroundAudioService.swift:56`）")

    r90_interruption = strip_comments(section_or_empty(
        r90_service,
        "    private func handleInterruption(rawType: UInt?) {",
        "\n    private func append("
    ))
    # ⚠️ 2026-09-27 收窄：恢复动作已抽进**唯一实现** `reactivate(reason:)`
    #（`start()` 与三种自愈回调共用），所以这里改判「中断分支确实走恢复」
    # ＋「恢复实现确实激活会话并播放」。旧写法把 `setActive(true)` / `play()` 直接
    # 钉在 `handleInterruption` 里，等于**鼓励**为每种原因各写一份恢复（本仓已踩过五次）。
    r90_reactivate = strip_comments(section_or_empty(
        r90_service,
        "    private func reactivate(reason: BackgroundKeepAliveActivationReason) {",
        "\n    private func makeSilentAudioFile("
    ))
    check("BackgroundKeepAlivePolicy.shouldResume(afterInterruption: type)" in r90_interruption
          and "reactivate(reason: .interruptionResumed)" in r90_interruption
          and "try session.setActive(true)" in r90_reactivate
          and "player.play()" in r90_reactivate,
          "R90⑤: 音频中断结束后必须重新激活会话并继续播放 ✗ —— "
          "不恢复的话，**一次来电或闹钟就能把保活永久打断**，而日志里一行异常都没有")

    check("BackgroundKeepAliveAssets.silentWAVData()" in r90_service_code
          and "static func silentWAVData() -> Data" in r90_service,
          "R90⑥: 静音音频必须**运行时生成**（调用 `silentWAVData()`）、不打包音频资源 ✗ —— "
          "上游 SideStore 就是这么做的：不用往仓库塞二进制，也不会被第三方签名工具"
          "当成资源漏签（本项目刚被 `PlugIns` 类漏签坑过）")

    check("static let openAppWhenRun: Bool = false" in strip_comments(r90_intent),
          "R90⑦: App Intent 必须 `openAppWhenRun = false` ✗ —— "
          "改成 true 会让快捷指令自动化每次把 Seal 界面弹到前台，"
          "「不打开 App」这条需求本身就不成立了")

    r90_phrases = section_or_empty(r90_intent, "phrases: [", "],")
    r90_phrase_lines = [
        line.strip() for line in r90_phrases.splitlines() if line.strip().startswith('"')
    ]
    check(len(r90_phrase_lines) >= 1
          and all(".applicationName" in line for line in r90_phrase_lines),
          "R90⑧: 快捷指令的**每一条** phrase 都必须带 `\\(.applicationName)` ✗ —— "
          "Apple 的硬要求：漏了它这条 App Shortcut **不会注册**，"
          "编译不报错、运行不报错，只是界面上永远不出现（排查起来极贵）")

    r90_trigger = section_or_empty(
        r90_view_model,
        "    func refreshAllFromBackgroundTrigger(activityID:",
        "    private var hasActiveSigningWork:"
    )
    check("refreshAll()" in r90_trigger
          and "container.appsViewModel.refreshAllFromBackgroundTrigger()" in r90_intent,
          "R90⑨: 后台触发必须**复用**现成的续签链路（`refreshAll()`），不得自己拼一套 ✗ —— "
          "另起一套会绕过 `batchRefreshTask` / `signingTask` 的单飞判据，"
          "造出第二次 installd 命令（历史事故，见 R05）")

    check('code: "SEAL-BACKGROUND-006"' in r90_view_model
          and "SEAL-BACKGROUND-006" in r90_index,
          "R90⑩: 后台触发必须留痕（「是谁触发的续签」），并登记进 "
          "`docs/qa/log-code-index.md` ✗ —— 这条链路在后台跑、界面上什么都没有，"
          "日志是唯一的证据；用户发来日志时第一件事就是查码表")

    check("container.backgroundKeepAlive.start()" not in r90_app
          and "container.backgroundKeepAlive.start()" not in r90_intent
          and "backgroundKeepAlive.setApplicationForeground" in r90_app
          and "backgroundKeepAlive.setOperationActive(isActive)" in r90_container
          and "operationCoordinator.onLeasesChanged" in r90_container
          and "onBackgroundWorkActivityChanged" in r90_view_model
          and "didSet { refreshBackgroundWorkActivity() }" in r90_view_model
          and "backgroundTriggerAdmissionPending = false" in r90_view_model
          and "SEAL-BACKGROUND-025" in r90_service_code
          and "SEAL-BACKGROUND-025" in r90_index,
          "R90⑪: 音频保活必须由实际签名/安装/续签任务持有，且只在后台播放；"
          "应用启动、Intent busy/notReady 和快捷指令结算后不得遗留常驻音频 ✗")

    check("func setApplicationForeground(_ isForeground: Bool)" in r90_view_model
          and "monitor.cancel()" in r90_view_model
          and "guard self.isApplicationForeground || self.hasActiveBackgroundKeepAliveWork else { return }"
              in r90_view_model,
          "R90⑰: 空闲进入后台后必须注销设备路径监听；只有前台或后台签名任务运行时才监听/预热 ✗")

    check("AppContainer.live" not in strip_comments(r90_env),
          "R90⑫: `SealAppEnvironment` 只允许**读**容器，不得自己新建 ✗ —— "
          "第二个 `AppContainer.live()` 会造出第二份 CoreData store 与安装通道实例，"
          "绕过 `OperationCoordinator` 的单飞闸门")

    check("func silentWAVDataIsARecognizableOneSecondMonoPCMFile()" in r90_tests
          and "func silentWAVPayloadIsEntirelySilent()" in r90_tests
          and "func keepAliveResumesOnlyAfterTheInterruptionEnds()" in r90_tests
          and "func keepAliveReactivatesAfterRouteChangesThatCanStopPlayback()" in r90_tests
          and "func keepAliveIgnoresRouteChangesThatCannotOrShouldNotTriggerRecovery()" in r90_tests
          and "func keepAliveActivationReasonsHaveDistinctLogCodes()" in r90_tests,
          "R90⑬: 必须有单测覆盖「生成的是合法 WAV」「采样全为 0」「中断结束后才恢复」"
          "「路由变更判据（该恢复的恢复、不该恢复的不恢复）」「四种恢复原因各有不同日志码」✗ —— "
          "这几件事错了都不会崩，只会在真机上表现为「保活没生效、后台续签跑一半停了」")

    # 🔴 保活**自愈**（2026-09-27）：上面 R90⑤ 只覆盖了「音频中断」一种打断。
    # 真机上「锁屏 / 看电视 / 听歌时续签不成功」的病根是另外两种**没有任何通知被漏掉**、
    # 只是从没处理过的打断 —— 而它们的共同症状都是「进程还在后台、音频早停了」：
    #   · 路由变更：拔耳机 / 断蓝牙 ⇒ 系统 `setActive(false)` 并停掉播放；
    #   · 媒体服务重置：媒体守护进程重启 ⇒ 所有音频对象作废（`AVAudioPlayer` 变无效）。
    # 判据分两层：① 幂等/自愈的**状态判据**必须区分「意图」与「事实」；
    #            ② 两种打断都必须有监听、且恢复走**同一个**实现。
    check("player?.isPlaying == true" in r90_service_code
          and "private(set) var isEnabled = false" in r90_service_code
          and "guard isRunning == false else { return }" in r90_service_code,
          "R90⑭: 保活的 `isRunning` 必须是**真实播放状态**（`player?.isPlaying`），"
          "`start()` 的幂等闸门按它判，且另设 `isEnabled` 表达「意图」 ✗ —— "
          "保活的失败模式全是「进程还在、音频早停了」；用一个自维护的布尔位当判据时，"
          "它仍为 true 会把后续**每一次**自愈请求全部挡掉 ⇒ 保活一旦死掉就再也起不来，"
          "而后台续签会在无人察觉时被挂起")

    check("AVAudioSession.routeChangeNotification" in r90_service_code
          and "AVAudioSession.mediaServicesWereResetNotification" in r90_service_code
          and "reactivate(reason: .routeChanged)" in r90_service_code
          and "reactivate(reason: .mediaServicesReset)" in r90_service_code,
          "R90⑮: 保活必须监听**路由变更**与**媒体服务重置**并自愈 ✗ —— "
          "拔耳机 / 断蓝牙后系统会停掉播放、媒体守护进程重启会让 `AVAudioPlayer` 作废；"
          "不恢复的话保活静默失效（进程还在后台、日志一行异常都没有），"
          "用户报的正是「锁屏 / 看电视 / 听歌时续签不成功」")

    check("SEAL-BACKGROUND-010" in r90_index
          and "SEAL-BACKGROUND-011" in r90_index
          and "SEAL-BACKGROUND-012" in r90_index
          and "SEAL-BACKGROUND-013" in r90_index,
          "R90⑯: 新增的自愈日志码必须登记进 `docs/qa/log-code-index.md` ✗ —— "
          "这条链路在后台跑、界面上什么都没有，日志是唯一的证据；"
          "用户发来日志时第一件事就是查码表")

    # ── R91：签名/续签的**性能**改动不得改变产物语义（2026-09-26）──────────────────
    #
    # 这一轮全是「省时间」的改动，而它们的共同特征是 —— **改错了也不会崩**：
    #   · 尺寸算错 ⇒ `LC_CODE_SIGNATURE` 指向错位置 ⇒ iOS 拒绝启动（闪退），`sign()` 不报错；
    #   · 页哈希算错 ⇒ 签名无效，本地一切正常、设备上才炸；
    #   · 签名输入改成原地改写 mmap 页 ⇒ 真机 SIGBUS（本仓已经踩过一次）；
    #   · 压缩策略错 ⇒ IPA 体积或 installd 兼容性受损，本地看不出来；
    #   · `layoutOnly` 多跳/少跳一步 ⇒ 目标集合与记录对不上 ⇒ 每次续签退化成完整重签。
    # ⇒ 每条都要「源码结构断言 ＋ 单测清单」两层，缺一层都拦不住上面任何一种。
    # ⚠️ 本机无 Swift 工具链 ⇒ 这些单测**只能在 CI 的 `signer-tests` / `swift-regression` 里跑**，
    # 守卫能证明的只是「它们还在、还没被改名/删掉」。
    r91_cdb = load("Vendor/CodeSignKit/Sources/CodeDirectoryBuilder.swift")
    r91_cdb_code = strip_comments(r91_cdb)
    r91_macho = load("Vendor/CodeSignKit/Sources/MachOSigner.swift")
    r91_macho_code = strip_comments(r91_macho)
    r91_codesigner_code = strip_comments(load("Vendor/CodeSignKit/Sources/CodeSigner.swift"))
    r91_cms_code = strip_comments(load("Vendor/CodeSignKit/Sources/CMSSigner.swift"))
    r91_ws = load("Seal/Infrastructure/Signing/SigningWorkspace.swift")
    r91_ws_code = strip_comments(r91_ws)
    r91_self_code = strip_comments(load("Seal/Core/Renewal/SelfAppRegistrar.swift"))
    r91_portal_code = strip_comments(
        load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift")
    )
    r91_cdb_tests = load("Vendor/CodeSignKit/Tests/CodeDirectoryBuilderTests.swift")
    r91_macho_tests = load("Vendor/CodeSignKit/Tests/MachOSignerTests.swift")
    r91_cms_tests = load("Vendor/CodeSignKit/Tests/CMSSignerTests.swift")
    r91_ws_tests = load("SealTests/Signing/SigningWorkspaceTests.swift")
    r91_scan_tests = load("SealTests/Signing/SigningWorkspaceChunkedScanTests.swift")

    check("public func size() -> Int { layout().totalSize }" in r91_cdb_code
          and "private func layout() -> Layout {" in r91_cdb_code
          and "let layout = layout()" in r91_cdb_code,
          "R91①: `CodeDirectoryBuilder.size()` 必须存在，且与 `build()` **共用** `layout()` ✗ —— "
          "`MachOSigner` 的 Pass 1 只调 `size()`（不再 build 一份全零缓冲）；"
          "尺寸公式写两份的话，日后只改一处就会让 `LC_CODE_SIGNATURE` 的偏移/长度错 "
          "⇒ iOS 拒绝启动（闪退），而 `sign()` 自己不会报错")

    check("binaryData: Data(),\n            codeLimit: codeLimit," in r91_macho_code
          and "let dummyCDData = Data(count: dummyCD.size())" in r91_macho_code
          and "cmsSigner?.sign(codeDirectoryData: dummyCDData)" in r91_macho_code,
          "R91②: Pass 1 必须**只算尺寸**（`binaryData: Data()` ＋ `dummyCD.size()`），"
          "但**必须保留** dummy CMS 预签 ✗ —— "
          "退回 `Data(count: codeLimit)` 会白分配 `codeLimit` 字节零缓冲、再逐页哈希一遍；"
          "而删掉 dummy CMS 会让 SuperBlob 长度估错 ⇒ 签名损坏")

    check("binaryData.subdata(in: pageStart..<pageEnd)" not in r91_cdb_code
          and "UnsafeRawBufferPointer(rebasing: raw[pageStart..<pageEnd])" in r91_cdb_code,
          "R91③: 页哈希必须零拷贝，不得再 `subdata` 复制每一页 ✗ —— "
          "200 MB 二进制按 16 KB 页算约 1.2 万次 malloc ＋ memcpy，"
          "而每份副本马上就被哈希器吃掉、没有任何用途")

    check("try Data(contentsOf: executableURL, options: .mappedIfSafe)" in r91_codesigner_code,
          "R91④: 签名输入必须走 mmap（`.mappedIfSafe`）✗ —— "
          "它对每个 Mach-O 跑一次，整块读等于把每一份都白搬进内存"
          "（抖音主二进制上百 MB，内存峰值会被 iOS jetsam 盯上）")

    check("let workingData = sliceData" in r91_macho_code
          and "var finalBinary = workingData.subdata(in: 0..<min(codeLimit, workingData.count))"
              in r91_macho_code,
          "R91④b: `MachOSigner` 对传入的 `binaryData` 必须**全程只读** ✗ —— "
          "`workingData` 只能是 `sliceData` 的别名（不复制、只读），"
          "所有原地改写必须落在 `subdata` **复制**出来的 `finalBinary` 上。"
          "一旦改成在输入上原地改写 ⇒ mmap 出来的只读页被写 ⇒ **真机 SIGBUS**"
          "（`rewriteExecutablePathReferences` 就是这么崩的，见构建 151 的 `.ips`）")

    check("private lazy var parsedPKCS12: Result<PKCS12Parser, Error> = Result {"
              in r91_cms_code
          and "(try? parsedPKCS12.get())?.leafCertificate" in r91_cms_code
          and "let parser = try parsedPKCS12.get()" in r91_cms_code,
          "R91⑤: `CMSSigner` 的 PKCS#12 必须**只解析一次**，且 `leafCertificate` 与 `sign()` "
          "共用同一份结果 ✗ —— 原实现每访问一次就重解一遍"
          "（PBKDF2 2048 轮 ＋ AES-CBC ＋ DER），33 个二进制约 99 次。"
          "⚠️ 缓存必须用 `Result` 而不是 `PKCS12Parser?`：后者会把 `sign()` 的**真实解析错误**"
          "换成一句笼统的 `certificateError`，排障时丢掉真因")

    check("finalBinary.reserveCapacity(codeLimit + realSuperBlobData.count)" in r91_macho_code,
          "R91⑥: 追加 SuperBlob 前必须 `reserveCapacity` ✗ —— "
          "`finalBinary` 此时 count == codeLimit，直接 append 会触发「分配新缓冲 ＋ 整份复制」，"
          "不预留时几何增长还可能在超大二进制上多来一次")

    check("Data(buffer[0..<total]).range(of: needle)" not in r91_ws_code
          and "return Self.bufferContains(base, count: total, needle: needleBytes)" in r91_ws_code
          and "memmove(base, base.advanced(by: total - overlap), overlap)" in r91_ws_code,
          "R91⑦: 分块扫描必须零拷贝（`bufferContains`），且**必须保留**跨块 overlap 与 `memmove` ✗ —— "
          "改回 `Data(buffer[...])` 会每轮多一次 256 KB 复制（抖音全树 1.46 GB 白搬）；"
          "而丢掉 overlap ⇒ 跨块匹配被漏掉 ⇒ 该改写的没改 ⇒ **装完闪退**；"
          "把 `memmove` 换成 `replaceSubrange` ⇒ 缓冲区变短而 `read` 仍按原长度算 "
          "⇒ **越界写堆**（构建 163 真机崩溃）")

    check("try SigningWorkspace.writeIPA(from: payload, to: ipaURL)" in r91_self_code
          and "FileManager.default.zipItem(" not in r91_self_code,
          "R91⑧a: 自替换打包必须**复用** `SigningWorkspace.writeIPA` ✗ —— "
          "自己再抄一份 `zipItem` 会让「按类型选压缩方法」这条规则出现两份实现"
          "（改了一处、另一处照旧），这正是本项要修的病根")

    # 2026-10-26: signing IPA uses the single-pass SideSign writer to avoid
    # quadratic central-directory rewrites; ZIPFoundation remains for ZIP64.
    check("if canUseStreamingWriter(payloadRoot: payloadURL, subPaths: subPaths) {\n"
          "            do {\n"
          "                try writeIPAUsingStreamingWriter(" in r91_ws_code
          and "try archive.addEntry(" in r91_ws_code
          and "compressionMethod: compressionMethod(forRelativePath: entryPath)" in r91_ws_code
          and "static let alreadyCompressedExtensions: Set<String>" in r91_ws_code,
          "R91⑧b: 常规 IPA 必须走单遍写入以避免重复重写中央目录，并保留逐条目压缩策略 ✗ —— "
          "`FileManager.zipItem` 把同一个 `compressionMethod` 透传给每个条目、"
          "ZIPFoundation `Archive.addEntry` 会反复改写不断增长的中央目录；"
          "对已压过的载荷（png / jpg / mp4 / `Assets.car`）再 deflate 一遍是纯浪费 CPU。"
          "超出经典 ZIP 字段范围时仍由 ZIPFoundation 提供 ZIP64 兼容回退")

    check("if purpose == .signing {\n"
          "                try stripArm64eArchitecture(in: appURL)\n"
          "            }" in r91_ws_code
          and "if purpose == .signing {\n"
              "                try normalizeRootFrameworksIntoFrameworksDirectory(in: appURL)\n"
              "            }" in r91_ws_code,
          "R91⑨a: `PreparePurpose.layoutOnly` 必须**真的**跳过瘦身与归一化 ✗ —— "
          "这两步只为「产物能装能跑」服务，而 profile-only 续签不产出新 IPA ⇒ 纯浪费"
          "（归一化在根目录有 `.framework`/`.dylib` 时要遍历全树，抖音实测 30–35 秒）")

    check(r91_ws_code.count("if purpose == .signing {") == 4
          and "if purpose == .signing {\n                try removeDeviceThinningWhitelist(at: appURL)\n            }" in r91_ws_code
          and "if purpose == .signing {\n                    try removeDeviceThinningWhitelist(at: extensionURL)\n                }" in r91_ws_code,
          "R91⑨b: `purpose` 只能控制瘦身、归一化和主 App / 扩展的设备白名单清理 ✗ —— "
          "不能把 `removeUnsupportedBundles` / `removeMissingAppExtensionReferences` / "
          "bundle ID 改写 / 扩展映射包进条件，否则两种用途会看到不同目标集合，"
          "描述文件与设备记录对不上，续签退化成完整重签（`SEAL-PROFILE-331a`）")

    check("private func machOStripScan(of url: URL) -> Arm64eStripScan {" in r91_ws_code
          and "return (cpusubtype & 0x00FFFFFF) == 2 ? .blocksStripping : .alreadyPlainArm64"
              in r91_ws_code
          and "return sawArm64e ? .blocksStripping : .irrelevant" in r91_ws_code
          and "case .blocksStripping:\n                return" in r91_ws_code
          and "var thinnable: [(url: URL, offset: UInt64, size: UInt64)] = []" in r91_ws_code
          and "for item in thinnable {" in r91_ws_code,
          "R91⑨c: 「剥离 arm64e」必须**全树都能瘦才瘦**（第一遍只分类、第二遍才改文件）✗ —— "
          "瘦身是**逐文件**做的，而 dyld 要求**同一 bundle 内主二进制与它加载的每个 dylib "
          "架构一致**：主二进制是 thin arm64e（越狱工具，没有普通 arm64 slice）时若把 "
          "fat(arm64 + arm64e) 的 `Frameworks/*.dylib` 瘦成 arm64，dyld 启动即 halt —— "
          "`Library not loaded: @rpath/libgrabkernel2.dylib` + "
          "`incompatible architecture (have 'arm64', need 'arm64e')` ⇒ 一打开就 SIGABRT "
          "（2026-09-27 真机 `Lara` / `Eagle`）")

    check("            purpose: .layoutOnly\n" in r91_portal_code
          and r91_portal_code.count("purpose: .layoutOnly") == 1
          and r91_portal_code.count("signingWorkspace.prepare(") == 2,
          "R91⑩: **只有** profile-only 续签那一处 `prepare` 允许传 `.layoutOnly` ✗ —— "
          "完整签名路径（同一文件里另一处 `prepare`）必须走默认的 `.signing`，"
          "否则产物不会被瘦身/归一化 ⇒ 真机 installd 的 bundle discovery 失败"
          "（`APIInternalError(\"Failed to discover bundles in directory .../Frameworks\")`）")

    check("func sizeMatchesBuildLengthForManyShapes()" in r91_cdb_tests
          and "func codeDirectorySizeIgnoresBinaryContent()" in r91_cdb_tests
          and "func pageHashesMatchLegacySubdataImplementation()" in r91_cdb_tests
          and "func codeSignatureLoadCommandMatchesTheAppendedSuperBlob()" in r91_macho_tests
          and "func signingIsUnaffectedByHowTheInputDataWasLoaded()" in r91_macho_tests
          and "func repeatedAccessIsStableAndKeepsTheOriginalError()" in r91_cms_tests
          and "func bufferContainsHandlesBoundaries()" in r91_scan_tests
          and "func compressionPolicyStoresOnlyAlreadyCompressedPayloads()" in r91_ws_tests
          and "func layoutOnlyKeepsMappingsAndExtensionSetIdenticalToSigning()" in r91_ws_tests,
          "R91⑪: 本轮的性能改动必须有单测钉住**语义等价** ✗ —— "
          "尺寸算错 ⇒ 闪退；页哈希算错 ⇒ 签名无效；mmap 被改成原地改写 ⇒ SIGBUS；"
          "压缩策略错 ⇒ 体积或 installd 兼容性受损；`layoutOnly` 少跳一步 ⇒ "
          "目标集合对不上。这些**都不会在本地暴露**，只能靠 CI 里的新单测")

    # ── R112：2026-10-03 签名/续签提速三件套 ──
    #
    # 三个改动都是「省时间」的，而它们的错法同样**不会崩、只在真机上错**：
    #   · FastSHA256 输出与 swift-crypto 不一致 ⇒ 页哈希错 ⇒ 签名无效 ⇒ 装完秒退；
    #   · 门户缓存把写操作也缓存了 / 恢复性重拉没 bypass ⇒ App ID 列表过期 ⇒
    #     新 App ID 匹配不上 ⇒ profile-only 误报 SEAL-PROFILE-337；
    #   · 后台预测式把手动路径也过滤了 ⇒ 用户点「续签全部」却只续了到期的；
    #   · total == 0 的后台轮弹 SEAL-RENEW-001 ⇒ 下次进 App 看到莫名其妙的报错。
    r112_fasthash = load("Vendor/CodeSignKit/Sources/FastHash.swift")
    r112_fasthash_code = strip_comments(r112_fasthash)
    r112_crbuilder_code = strip_comments(load("Vendor/CodeSignKit/Sources/CodeResourcesBuilder.swift"))
    r112_fasthash_tests = load("Vendor/CodeSignKit/Tests/FastSHA256Tests.swift")
    r112_portal_tests = load("SealTests/Signing/PortalReadCacheTests.swift")
    r112_predictive_tests = load("SealTests/Renewal/PredictiveRenewalPolicyTests.swift")
    r112_planner_code = strip_comments(load("Seal/Core/Renewal/RefreshPlanner.swift"))
    r112_coordinator_code = strip_comments(load("Seal/Core/Renewal/RenewalCoordinator.swift"))
    r112_vm_code = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))

    check(r91_cdb_code.count("FastSHA256.hashPage(page)") >= 2
          and "let sha256 = FastSHA256.hash(data: fileData)" in r112_crbuilder_code,
          "R112①: 页哈希与资源哈希必须走 `FastSHA256` ✗ —— "
          "退回裸 `Crypto.SHA256` 等于丢掉 Apple 平台的 ARM SHA 硬件加速，"
          "而这是签名里最大的两块 CPU 开销（页哈希每 16KB 一页、资源哈希全树文件）")

    check("#if canImport(CryptoKit)" in r112_fasthash_code
          and "CryptoKit.SHA256" in r112_fasthash_code
          and "Crypto.SHA256" in r112_fasthash_code
          and "func hashMatchesReferenceForVariousInputs()" in r112_fasthash_tests
          and "func hashPageMatchesReference()" in r112_fasthash_tests,
          "R112②: `FastSHA256` 必须有 CryptoKit 分支（Apple 平台加速）**且** "
          "Linux 分支保持 swift-crypto（CI `signer-tests` 在 Linux 跑，一字不差）；"
          "输出一致性单测必须存在 —— 哈希错一位 ⇒ 签名无效 ⇒ 真机秒退，本地不报错")

    check("teamCache.cachedTeams(accountIdentifier: account.identifier)" in r91_portal_code
          and "cachedAppIDsByTeamIdentifier[team.identifier]" in r91_portal_code
          and "cachedDevicesByTeamAndDeviceIdentifier[cacheKey]" in r91_portal_code,
          "R112③a: 批量门户读缓存必须存在 ✗ —— "
          "`fetchTeams` / `fetchAppIDs` / `ensureDevice` 逐 App 重拉是纯浪费 "
          "（3 个 App = 9 次冗余 Apple RTT），一轮批量里它们对同一账号/Team 返回完全相同。"
          "Team 缓存自 2026-10-22 起是跨服务共享的 `PortalTeamCache`（见 R112③d）")

    # `invalidateAppIDsCache` 也会在删除旧 App ID 后调用。这里必须只验证
    # `addAppID` 成功路径，否则另一处调用会把「新建后未失效」的变异误判为安全。
    r112_add_app_id_success_start = r91_portal_code.find("appID = createdBox.value")
    r112_add_app_id_success_end = r91_portal_code.find(
        "} catch ALTAppleAPIError.bundleIdentifierUnavailable",
        r112_add_app_id_success_start
    )
    r112_add_app_id_success_block = (
        r91_portal_code[r112_add_app_id_success_start:r112_add_app_id_success_end]
        if r112_add_app_id_success_start >= 0
        and r112_add_app_id_success_end > r112_add_app_id_success_start
        else ""
    )
    r112_recovery_block = section_or_empty(
        r91_portal_code,
        "} catch ALTAppleAPIError.bundleIdentifierUnavailable {",
        "guard let found = refreshed.first(where: {",
    )

    check("invalidateAppIDsCache(forTeamIdentifier: team.identifier)" in r112_add_app_id_success_block
          and "bypassCache: true" in r112_recovery_block
          and "func isPortalReadCacheFresh(" in r91_portal_code,
          "R112③b: 缓存的**安全网**缺一不可 ✗ —— "
          "`addAppID` 成功后必须失效对应 Team 的 App ID 列表缓存"
          "（否则后一个 App 拿着缺新 App ID 的旧列表匹配）；"
          "`bundleIdentifierUnavailable` 的恢复性重拉必须 bypass"
          "（它就是要「再看一眼」远端，不能拿缓存糊弄）；"
          "新鲜度判据必须是可单测的纯函数（`isPortalReadCacheFresh`）")

    # ── R112③d：2026-10-22 门户再提速 —— Team 缓存跨服务共享 + 验证结果回填 ──
    #
    # 错法同样不崩、只在真机上慢：回填被去掉 ⇒ 会话验证刚用实时请求确认完会话，
    # 签名主流程再冷拉一次同一份团队列表（慢网络 10–21 秒纯等待）；
    # 共享被去掉 ⇒ 证书 / 库存服务各自再拉一次 `listTeams`。
    # ⚠️ 边界：能省的只有「为拿 Team 标识」的往返；会话验证的 bypass 实时请求
    # 本身（R112③b 的恢复性重拉同理）与撤销决策的最新证书清单**都不许省**。
    r112_cert_service_code = strip_comments(load("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift"))
    r112_inventory_service_code = strip_comments(load("Seal/Infrastructure/Signing/ApplePortalInventoryService.swift"))
    r112_signing_coordinator_code = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))

    check("await teamCache.store(box.value, accountIdentifier: account.identifier)" in r91_portal_code
          and "teamCache.cachedTeams(accountIdentifier: account.identifier)" in r112_cert_service_code
          and "await teamCache.store(box.value, accountIdentifier: account.identifier)" in r112_cert_service_code
          and "teamCache.cachedTeams(accountIdentifier: account.identifier)" in r112_inventory_service_code
          and "await teamCache.store(box.value, accountIdentifier: account.identifier)" in r112_inventory_service_code
          and r112_signing_coordinator_code.count("teamCache: portal.teamCache") >= 4,
          "R112③d: Team 缓存必须**跨服务共享且验证结果回填** ✗ —— "
          "`fetchTeams` 成功（含 bypass 的会话验证）必须回填共享 `PortalTeamCache`，"
          "证书 / 库存服务必须先查同一份缓存、`SigningCoordinator` 必须把签名服务的"
          "缓存传给它们；任一处退回私有缓存或不回填，同一轮签名就会为同一份团队"
          "列表多发 1–3 次 `listTeams`（慢网络每次 10–21 秒）")

    check("predictiveWindow: TimeInterval? = nil" in r112_planner_code
          and "PredictiveRenewalPolicy.needsBackgroundRenewal" in r112_planner_code,
          "R112④a: 预测式过滤必须只在后台路径生效 ✗ —— "
          "`RefreshPlanner.makeQueue` 的 `predictiveWindow` 默认为 nil（不过滤），"
          "手动「续签全部」照旧全量；把它改成默认过滤 ⇒ 用户点的全量续签被静默缩水")

    check("result = try await renewalCoordinator.refreshAll(triggerSource:" in r112_vm_code
          and "refreshPredictive" not in r112_vm_code,
          "R112④b: 后台快捷指令触发必须走 `refreshAll`（全量），不得走预测式 ✗ —— "
          "2026-10-03 用户明确要求：触发就走续签。预测式（48h 窗口）让测试连点时"
          "每轮 0 个纳入、静默结束 —— 用户要的是「点了就有动作」")

    check('code: "SEAL-RENEW-029"' in r112_vm_code
          and 'code: "SEAL-RENEW-001"' in r112_vm_code,
          "R112④c: 预测式后台轮「本轮无事可做」不能弹 SEAL-RENEW-001 ✗ —— "
          "那是「没有可续签的应用」的异常 alert，留给下次进 App 的用户看是莫名其妙的报错；"
          "后台 total == 0 必须静默（只写 SEAL-RENEW-029 日志），通知也不发")

    check("func unknownExpiryFailsOpen()" in r112_predictive_tests
          and "func windowWidensForWeeklyTrigger()" in r112_predictive_tests
          and "func plannerFiltersByPredictiveWindow()" in r112_predictive_tests
          and "func defaultTTLIsFiveMinutes()" in r112_portal_tests,
          "R112⑤: 三件套的单测必须存在 ✗ —— "
          "未知过期时间 fail open、低频触发窗口放宽、planner 接线、缓存 TTL，"
          "这些判据错了**都不崩**，只在真机上表现为「该续的没续 / 不该续的续了」")

    # ── R133：2026-10-22 签名被双重认证中断（101a）后自动续跑 ──
    #
    # 背景：签名中途会话失效走已保存密码恢复登录时，Apple 要求 2FA，而签名
    # 路径按纪律不能输码（恢复闭包写死 `{ nil }`）⇒ 登录当场中止、推送的码
    # 随即作废，用户被留在失败页。A 方案（MJ 2026-10-22 拍板）：输码入口仍只
    # 在账号验证页；失败页跳走前把签名上下文存下，账号重新验证成功后自动续跑。
    # 错法不崩、只在真机上表现为「验证完了签名没动静，用户还得手动重发」，
    # 或更糟 —— 任意失败都被账号验证事件顺带重跑。
    r133_progress_code = strip_comments(load("Seal/Features/Apps/SigningProgressView.swift"))
    r133_settings_vm_code = strip_comments(load("Seal/Features/Settings/SettingsViewModel.swift"))
    r133_session_code = strip_comments(load("Seal/Core/Signing/SigningSession.swift"))
    r133_root_code = strip_comments(load("Seal/App/RootTabView.swift"))
    r133_tests = load("SealTests/Signing/SigningReauthenticationResumeTests.swift")

    check("viewModel.stashInterruptedSigningForReauthentication()" in r133_progress_code
          and "func stashInterruptedSigningForReauthentication()" in r112_vm_code
          and "failure.isTwoFactorInterruption" in r112_vm_code
          and "var isTwoFactorInterruption: Bool" in r133_session_code,
          "R133①: 跳去账号验证前必须先存下被双重认证中断的签名上下文 ✗ —— "
          "不存 ⇒ 验证成功后无从续跑，用户只能手动重发整个签名；"
          "判据必须是 `ImportFailure.isTwoFactorInterruption` 这一份"
          "（错误码或结构化动作），其他失败存了会被无关的验证事件误触发重跑")

    check("name: .sealAccountReverified" in r133_settings_vm_code
          and ".sealAccountReverified" in r112_vm_code
          and "resumeInterruptedSigningAfterReauthentication(accountID:" in r112_vm_code
          and "pending.account.id == accountID" in r112_vm_code
          and "shouldOpenApps = true" in r112_vm_code
          and "appsViewModel.shouldOpenApps" in r133_root_code,
          "R133②: 自动续跑的接线缺一不可 ✗ —— "
          "账号落库后必须发 `.sealAccountReverified`（带 accountID）；"
          "AppsViewModel 必须只在「验证的是当初签名用的那个账号」时续跑；"
          "续跑必须置 `shouldOpenApps` 并由 RootTabView 切回应用页呈现签名抽屉")

    check("func twoFactorCodeIsAnInterruption()" in r133_tests
          and "func ordinaryFailuresAreNotInterruptions()" in r133_tests
          and "func sharedTeamCacheServesStoredTeamsUntilTTL()" in r112_portal_tests,
          "R133③: 101a 续跑判据与共享 Team 缓存的单测必须存在 ✗ —— "
          "判据错了不崩，只在真机上表现为「该续的没续 / 不该续的被重跑」")

    # ── R134：2026-10-22 灵动岛「配对完成」看不到（时机错位）──
    #
    # 今早 5694084 修过一轮（end 时一并提交内容 + .after 收起、保留 15 秒），
    # build 138 真机仍复现。剩余根因不在渲染、而在时机：用户在系统设置里完成
    # 配对时 Seal 在后台被挂起，`.completed` 之后的「导入凭证 → 提交完成态」
    # 要等用户切回 Seal 才跑；那时 App 已回前台，系统不展开灵动岛，完成态只剩
    # 紧凑区一个小绿勾，十几秒后收起 ⇒ 用户感知为「没有配对成功的显示」。
    # 修法三件：① 完成/失败事件入口先申请后台执行时间，导入与提交在后台做完；
    # ② 终态先 `update()` 正式送达再 `end()` 收起；③ 完成态保留 30 秒、
    # 提交后写日志（旧代码成功路径无日志，无法定案提交没提交、何时提交）。
    #
    # 2026-10-23 追加（147 真机，MJ 报）：配对一完成灵动岛直接消失、不变
    # 「配对成功 · 点击返回 Seal」。根因是平台语义而非时机：苹果 HIG 写明
    # 活动一旦 end，系统立刻把它从灵动岛移除，最终内容只留在锁屏，
    # `.after` 管的只是锁屏保留期——② 的「update 后紧跟 end」等于亲手把
    # 成功态从岛上撤下。改法：终态只 update 不 end，展示窗口（30 秒）内
    # 保持活动 active，到点由本地计时器（scheduleDismiss → 前台回收 /
    # finish）收尾；点岛回 Seal 时 dismissIfTerminal 立即收。R134① 据此
    # 改为「终态段内不得出现 .end(」。失败态同一函数、同一处理。
    r134_controller_code = strip_comments(
        load("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift"))
    r134_event_section = section(
        r133_settings_vm_code,
        "private func handlePhonePairingEvent",
        "func cancelPhonePairing")
    r134_finish_section = section(
        r133_settings_vm_code,
        "private func finishPhonePairing",
        "private func releasePhonePairingLease")

    r134_end_section = section(
        r134_controller_code,
        "private func endWithResult(",
        "private func scheduleDismiss(at expiry: Date)")
    check("private static let completionLifetime: TimeInterval = 30" in r134_controller_code
          and "await activityForEnd.update(content, alertConfiguration: alertConfiguration)" in r134_controller_code
          and ".end(" not in r134_end_section
          and "scheduleDismiss(at: dismissalDate)" in r134_end_section
          and "func awaitPendingOperation()" in r134_controller_code
          and "已向灵动岛提交「配对成功」状态" in r134_controller_code,
          "R134①: 配对终态只许 update 送达、终态段内禁止 end，完成保留 30 秒 ✗ —— "
          "活动一旦 end，系统立刻把它从灵动岛移除、最终内容只留锁屏（苹果 HIG），"
          "在终态提交里 end 等于亲手撤下配对成功态（147 真机复现）；"
          "保留过短，用户在设置页多停一会儿就错过；提交必须写日志，否则下次仍无法定案")

    check(squash(r134_event_section).count(
              'beginBackgroundTask( withName: "Seal Pairing Completion" )') == 2
          and "markPairingPaired()" in r134_finish_section
          and r134_finish_section.count(
              "await pairingLiveActivity.awaitPendingOperation()") >= 3,
          "R134②: 配对完成/失败事件必须先申请后台执行时间、终态提交必须被等待 ✗ —— "
          "没有后台执行时间，导入与提交只能等用户切回 Seal 才跑，完成态提交时 App "
          "已在前台、灵动岛不展开；不等待提交就结束后台任务，提交会被挂起打断")

    # ── R135：本机清单与安装标记只作为存在证据 ──
    r135_apps_vm_code = strip_comments(
        load("Seal/Features/Apps/AppsViewModel.swift"))
    r135_local_section = section(
        r135_apps_vm_code,
        "private func reconcileInstalledAppsFromLocalSnapshot",
        "private func reconcileInstalledAppsWithDevice")
    check("!InstalledAppRefreshProbePolicy.contains(bundleIdentifier, in: installedBundleIdentifiers)"
              in r135_local_section
          and "!SealInstalledAppMarker.isDeclared(for: bundleIdentifier)" in r135_local_section
          and "canReconcileAbsence(lastInstalledAt: app.lastInstalledAt)" in r135_local_section
          and "markMissingOnDevice(" not in r135_local_section
          and "reconcileInstalledAppsWithDevice(userInitiated: userInitiated, records: unresolved)"
              in r135_apps_vm_code,
          "R135①: 本机清单或标记缺失必须交由设备核验，安装刚完成时保留记录。")

    # ── R136：2026-10-22 共享 Team 缓存读出跨 actor 必须装 LegacyBox ──
    #
    # 0.1.51 首次完整 CI（run 39746927442）实证：`PortalTeamCache` 是 actor，
    # `cachedTeams` 直接返回 `[ALTTeam]?`——ALTTeam 不是 Sendable，存在缓存
    # actor 里的数组跨 actor 返回被 Swift 6 严格并发拒绝，三处调用点（签名 /
    # 证书 / 库存）全部编译失败，swift-regression 与 build-package 两 job 齐红。
    # 存入方向没事（值刚由调用方自己的 LegacyBox 产生、region 未连接），读出
    # 方向必须同样装箱：返回值改 `LegacyBox<[ALTTeam]>?`、调用点取 `.value`，
    # 与门户其余 AltSign 值跨界传递的既有套路一致，不给 ALTTeam 加全局 Sendable。
    r136_cache_code = strip_comments(
        load("Seal/Infrastructure/Signing/PortalTeamCache.swift"))
    r136_cache_tests_code = strip_comments(
        load("SealTests/Signing/PortalReadCacheTests.swift"))

    check("func cachedTeams(accountIdentifier: String, now: Date = Date()) -> LegacyBox<[ALTTeam]>?"
              in r136_cache_code
          and "fresh?.value.first?.identifier" in r136_cache_tests_code
          and "return LegacyBox(entry.teams)" in r136_cache_code
          and "return cached.value" in section(
              r91_portal_code,
              "let cached = await teamCache.cachedTeams",
              "let box: LegacyBox<[ALTTeam]>")
          and "return cached.value" in section(
              r112_cert_service_code,
              "let cached = await teamCache.cachedTeams",
              "let box: LegacyBox<[ALTTeam]>")
          and "return cached.value" in section(
              r112_inventory_service_code,
              "let cached = await teamCache.cachedTeams",
              "let box: LegacyBox<[ALTTeam]>"),
          "R136①: 共享 Team 缓存读出必须装 LegacyBox ✗ —— [ALTTeam] 不是 Sendable，"
          "缓存 actor 的存储值直接跨 actor 返回在 Swift 6 下无法编译"
          "（0.1.51 首次 CI 三处实证）；调用点不取 .value 同样过不了编译")

    # ── R137：2026-10-22 灵动岛配对三态呈现（0.1.52，MJ 拍板：只改呈现时机、不改视觉）──
    #
    # MJ 原话要点：配对码出现应持久展开、输入期间保持展开、完成原地变
    # 「配对成功 · 点击返回 Seal」，不要手动点开岛再点跳转。系统边界：App 不能
    # 强制岛常开，能做的是在两个关键时点用带 AlertConfiguration 的 update
    # 让系统主动弹出展开态。配对码阶段原有 180 秒 staleDate + 本地 dismiss
    # 计时器会在输码途中收掉活动，一并摘除——活动活到配对出结果为止
    # （配对会话自身有 180 秒超时走失败终局，不会无限残留）。
    # 视觉 1:1：Widget 只许 statusText 的 paired 文案「配对完成」→「配对成功」，
    # 视图结构一行不动；失败态呈现不带 alert、保持原样。
    r137_controller_code = strip_comments(
        load("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift"))
    r137_widget_code = strip_comments(
        load("SealLiveActivity/PairingLiveActivityWidget.swift"))
    r137_show_code_section = section(
        r137_controller_code, "func showCode(_ code: String)", "func markCredentialsSaved()")
    r137_mark_paired_section = section(
        r137_controller_code, "func markCredentialsSaved()", "func markFailed()")

    check("alertConfiguration: Self.codeAlertConfiguration(code)" in r137_show_code_section
          and ".init(state: Self.codeState(code), staleDate: nil)" in r137_show_code_section
          and "scheduleDismiss" not in r137_show_code_section
          and "codeLifetime" not in r137_controller_code,
          "R137①: 配对码送达必须带 alert 弹出展开态、且输码窗口内不得设 stale/本地收尾 ✗ —— "
          "静默 update 只换紧凑态，用户在设置页看不到码到了；staleDate 或本地计时器"
          "在输码途中收掉活动，用户正输一半岛没了")

    check("alertConfiguration: Self.credentialsSavedAlertConfiguration" in r137_mark_paired_section
          and 'detail: "返回 Seal 验证连接"' in r137_mark_paired_section
          and "await activityForEnd.update(content, alertConfiguration: alertConfiguration)"
              in r137_controller_code
          and 'case .paired: return "配对信息已保存"' in r137_widget_code
          and 'return "配对完成"' not in r137_widget_code
          and 'return "配对成功"' not in r137_widget_code,
          "R137②: 配对成功必须带 alert 送达终态、岛上文案为「配对成功」 ✗ —— "
          "不带 alert 时完成态只剩紧凑区小绿勾（R134 的老问题换个时点重演）；"
          "文案回退「配对完成」与 MJ 拍板不一致")

    # ── R138：2026-10-22 更新下载后台会话＋断点续传＋进度节流＋校验下沉（0.1.52 第 1 项）──
    #
    # 旧实现是前台 URLSession：切后台/进程被挂起即断、会话还被
    # finishTasksAndInvalidate 销毁；失败一律删档重来（全仓无 resumeData）；
    # 进度每块数据起一个无结构 Task 洪泛 UI；sha256 校验只在 View 层，
    # 下载器本身不设防。本项：单例后台会话（永不 invalidate）、resumeData
    # 按源 URL 摘要持久化、进度判据节流、校验下沉下载器 fail closed。
    r138_dl_code = strip_comments(
        load("Seal/Infrastructure/UpdateIPADownloader.swift"))
    check('static let backgroundSessionIdentifier = "eu.seal.update-ipa-download"' in r138_dl_code
          and "configuration.sessionSendsLaunchEvents = true" in r138_dl_code
          and "configuration.waitsForConnectivity = true" in r138_dl_code
          and "URLSessionConfiguration.default" not in r138_dl_code
          and "session.download(for:" not in r138_dl_code,
          "R138①: 更新下载必须走永不失效的后台会话 ✗ —— 前台会话切后台即停、"
          "会话被 invalidate 销毁后 27MB 更新包弱网必断")

    check("task = session.downloadTask(withResumeData: resumeData)" in r138_dl_code
          and "task?.cancel(byProducingResumeData: { _ in })" in r138_dl_code
          and "UpdateDownloadResumePolicy.startDecision(hasStoredResumeData: resumeData != nil)" in r138_dl_code
          and "UpdateDownloadResumePolicy.failurePlan(" in r138_dl_code
          and "state.attemptKind == .resumed && http.statusCode == 206" in r138_dl_code
          and "didResumeAtOffset fileOffset: Int64" in r138_dl_code
          and "state.receivedBytesAfterResume += max(0, bytesWritten)" in r138_dl_code
          and r138_dl_code.count("case .discardResumeDataAndRetryFresh:") == 2,
          "R138②: 断点续传必须真走策略纯函数（起点决策＋失败四路矩阵）✗ —— "
          "失败/取消不落 resumeData 就是删档重来；续传失效不回退全新一次会死循环或永败")

    check("UpdateDownloadProgressPolicy.shouldEmit(" in r138_dl_code
          and "func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {" in r138_dl_code
          and "let box = ContinuationBox<URL>(continuation)" in r138_dl_code,
          "R138③: 进度必须经节流判据、后台完成事件必须有转发点、delegate 桥必须复用既有 ContinuationBox ✗ —— "
          "每块数据起一个 Task 会把 UI 回调洪泛；新造第 6 份并发盒违反仓库上限")

    check('static let failureCode = "SEAL-UPDATE-DL-506"' in r138_dl_code
          and "actual = try AppFileStore.streamingSHA256(url: fileURL)" in r138_dl_code
          and "UpdateChecker.hashMatches(expected: expected, actual: actualSHA256)" in r138_dl_code,
          "R138④: sha256 校验必须下沉在下载器内落盘后流式完成、失败 fail closed ✗ —— "
          "校验只在 View 层时换个调用方就裸奔；清单校验值缺失时放行等于不校验")

    # ── R139：2026-10-22 SEAL-SIGN-404 记录就绪门（0.1.52 第 2 项）──
    #
    # 签名入口旧形态单次 fetchAll 查不到即抛 404，且单签/批量两条外层重试
    # 都不认 404，记录只是还没就绪时连点必然连败、每次 0 秒（log-46 实证）。
    # 就绪门只在查不到时付出有界复查（最多 4 次、退避合计最坏 1.75s），
    # 第一次命中零新增等待，profile-only 快路径无可感延迟。
    r139_signing_code = strip_comments(
        load("Seal/Core/Signing/SigningCoordinator.swift"))

    check("enum SignRecordReadinessPolicy" in r139_signing_code
          and "static let maxAttempts = 4\n" in r139_signing_code
          and "worstCaseTotalDelayNanoseconds" in r139_signing_code
          and 'diagnosticCode: "SEAL-SIGN-404"' in r139_signing_code
          and 'diagnosticCode: "SEAL-INSTALL-719"' in r139_signing_code
          and "应用记录缺失诊断" in r139_signing_code,
          "R139①: 签名/安装入口查记录必须经就绪门（有界复查＋终态诊断）✗ —— "
          "单次查询查不到即抛终态时，未就绪与已删除无法区分、用户连点连败；"
          "两入口诊断码串用会把安装问题记到签名头上，下次归因又断线")

    # ── R140：2026-10-22 待更新记录误删根因（0.1.52 第 2 项根因轮）──
    #
    # 2026-10-09 重设计后待更新记录是独立新记录（replacesInstalledAppID
    # 指向已安装记录、只带指纹），而自注册的待更新保护仍判已安装记录的
    # 旧标志（恒 false），cleanupDuplicateSealRecords 无豁免、且拿函数
    # 开头快照做删除决定 ⇒ 待更新记录连文件被误删（404 的真根因）。
    r140_identity_code = strip_comments(
        load("Seal/Core/Renewal/SelfAppIdentity.swift"))
    r140_registrar_code = strip_comments(
        load("Seal/Core/Renewal/SelfAppRegistrar.swift"))
    r140_sheet_code = strip_comments(
        load("Seal/Features/Apps/AppSigningSheet.swift"))

    check("enum SelfAppPendingUpdateProtection" in r140_identity_code
          and "record.isSeal && record.replacesInstalledAppID != nil" in r140_identity_code,
          "R140①: 待更新源判据只能有一份且只认替换链接 ✗ —— 指纹会被同指纹/同构建号"
          "导入刻意置 nil（链接仍在），把指纹设成必要条件等于把误删请回来")

    check("SelfAppPendingUpdateProtection.pendingUpdateSource(in: records)" in r140_registrar_code
          and "SelfAppPendingUpdateProtection.duplicateCleanupCandidates(" in r140_registrar_code
          and "guard let currentRecords = try? await appStore.fetchAll() else { return }" in r140_registrar_code,
          "R140②: 重复清理必须按执行时刻现行记录算候选且待更新记录豁免 ✗ —— "
          "拿函数开头快照删记录会把刚导入的待更新源连文件删掉；重取失败还删是 fail open")

    check("private var isWorkingRecordMissing: Bool" in r140_sheet_code
          and "if isWorkingRecordMissing {" in r140_sheet_code,
          "R140③: 签名抽屉必须校验工作记录仍在 ✗ —— 记录被删后靠旧快照回落放行点击，"
          "用户点的是已不存在的记录（就绪门挡短窗口、本处挡终态）")

    # ── R141：2026-10-22 抽屉呈现仲裁＋冷启动结果解耦（0.1.52 第 4＋9 项）──
    #
    # 旧形态跨流程交接靠 250ms 硬等＋onChange 强清＋绑定门禁三层补丁，
    # 没有串行语义；冷启动时批量结果在后台进程内被 load() 直接恢复消费
    # （RENEW-024 与持久化 023 同秒），前台无待呈现标记可弹，且假呈现
    # 状态把列表点击与操作抽屉绑定一并锁死（log-47 实证）。
    r141_arb_code = strip_comments(
        load("Seal/Core/Renewal/SheetArbitration.swift"))
    r141_root_code = strip_comments(
        load("Seal/Features/Apps/AppsRootView.swift"))
    r141_vm_code = strip_comments(
        load("Seal/Features/Apps/AppsViewModel.swift"))

    check("struct SheetArbiter: Equatable, Sendable" in r141_arb_code
          and "mutating func sheetDidDismiss(" in r141_arb_code
          and "_ sheet: ArbitratedSheet," in r141_arb_code
          and "promotingPending: Bool = true" in r141_arb_code
          and "-> SheetArbitrationAction" in r141_arb_code
          and "enum BatchResultRestorePolicy" in r141_arb_code
          and "sheetArbiter.request(.batchResult)" in r141_root_code
          and r141_root_code.count("sheetArbiter.request(.operation)") == 3,
          "R141①: 抽屉呈现必须经单一仲裁状态机串行交接 ✗ —— 没有仲裁时跨流程交接"
          "只能靠延时＋强清拼凑，谁先谁后全凭时序，撞层与互吞必然复发")

    check("Task.sleep(for:.milliseconds(250))" not in r141_root_code
          and "batchRefreshSheet.wrappedValue" not in r141_root_code,
          "R141②: 250ms 硬等与会话 id 强清补丁不得回潮 ✗ —— 硬等治不了交接竞态、"
          "强清会把用户正在看的抽屉掀掉，都是已被仲裁替代掉的补丁形态")

    check("batchResultPresentationAuthorized = true" in r141_vm_code
          and "private func registerPendingBatchResultAwaitingPresentation(" in r141_vm_code
          and "@Published private(set) var hasPendingBatchResultAwaitingPresentation = false" in r141_vm_code
          and "func installedActionToRenewalHandoffIsSerial()" in load("SealTests/Renewal/SheetArbitrationTests.swift")
          and "func backgroundRestoreOnlyRegistersAwaitingPresentation()" in load("SealTests/Renewal/BatchResultPresentationDecouplingTests.swift"),
          "R141③: 后台进程只许登记待呈现、呈现必须经一次性授权令牌 ✗ —— "
          "后台 load() 直接恢复消费结果，前台就没有抽屉可弹、列表还会被假呈现锁死")

    # ── R142：2026-10-22 证书页已安装区取源统一＋悬空判据（0.1.52 第 5 项）──
    #
    # 已安装区三层叠加：本地扫描分支遮蔽记录口径列表、区域与硬门只认
    # certificateSerialNumber（健康口径是 selected ?? certificate ?? secret，
    # 切证书只写 selected ⇒ 区域拿旧/空序列号比对，空串归一为 "0" 恒不命中）、
    # 详情页与删除计数裸比 accountID（悬空 UUID 陷阱家族）。页面视觉零改动。
    r142_certs_code = strip_comments(
        load("Seal/Features/Settings/CertificatesRootView.swift"))
    r142_signing_cert_code = strip_comments(
        load("Seal/Features/Settings/SigningCertificateSettingsView.swift"))
    r142_detail_code = strip_comments(
        load("Seal/Features/Settings/AppleAccountDetailView.swift"))
    r142_svm_code = strip_comments(
        load("Seal/Features/Settings/SettingsViewModel.swift"))

    check("knownAccountIDs.contains(boundAccountID) == false" in r142_certs_code
          and "relatedApps.filter { $0.accountID == account.id }" not in r142_certs_code
          and "knownAccountIDs.contains(boundAccountID) == false" in r142_detail_code
          and "$0.accountID == accountID" not in r142_detail_code
          and "where app.accountID == accountID" not in r142_detail_code,
          "R142①: 证书页/详情页的账号匹配不得裸比 accountID ✗ —— 删号重加换新 UUID 后"
          "旧绑定恒悬空，裸比会把关联应用算成 0、详情富化全部落空")

    check(r142_signing_cert_code.count("effectiveCertificateSerialNumber(for: account)") == 7
          and 'serialNumber: account.certificateSerialNumber ?? ""' not in r142_signing_cert_code
          and "CertificateInstalledAppsPolicy.display(" in r142_signing_cert_code,
          "R142②: 已安装区序列号必须走三级健康口径 ✗ —— 只认 certificateSerialNumber 时"
          "切过证书就拿旧/空序列号比对，整区恒显「暂无」或整区不渲染")

    check("isLocalCertificate(serialNumber: serialNumber, account: localCertificateSource)" in r142_svm_code
          and "isLocalCertificate(serialNumber: serialNumber, account: account)" not in r142_svm_code
          and "?? originalSecret.certificateSerialNumber" in r142_svm_code,
          "R142③: 撤销清理的本机证书认定必须喂三级取源 ✗ —— 只认记录序列号时切过证书"
          "撤销 selected 那张会漏清绑定、留悬空（与已安装区同源）")

    # ── R143：2026-10-22 anisette 全灭归因 SEAL-ANI-116（0.1.52 第 6 项）──
    #
    # AnisetteClient 全灭终局旧形态抛裸 URLError、无来源标记，下游只有
    # isNetworkError 一条判据：本机断网（17 台候选全 -1004）必然被吞成
    # SEAL-NET-102「与 Apple 开发者服务的请求没有完成」，归因指错方向
    # （log-46 20:06:48 实证）。新码 SEAL-ANI-116 只讲网络视角。
    r143_anisette_code = strip_comments(
        load("Seal/Infrastructure/Accounts/AnisetteClient.swift"))
    r143_policy_code = strip_comments(
        load("Seal/Core/Accounts/AppleServiceFailurePolicy.swift"))
    r143_classifier_code = strip_comments(
        load("Seal/Core/Import/FailureClassifier.swift"))
    r143_portal_code = strip_comments(
        load("Seal/Infrastructure/Signing/ApplePortalSigningService.swift"))
    r143_account_client_code = strip_comments(
        load("Seal/Infrastructure/Accounts/AppleAccountClient.swift"))
    r143_attr = "AppleServiceFailurePolicy.transportAttribution(for: error) == .anisetteServersUnreachable"

    check("AnisetteAllServersNetworkFailure(lastURLErrorCode: urlError.code.rawValue)" in r143_anisette_code
          and r143_anisette_code.count("throw Self.allServersFailure(lastError: lastError)") == 2
          and "static func transportAttribution(for error: Error) -> TransportFailureAttribution" in r143_policy_code
          and 'code: "SEAL-ANI-116"' in r143_policy_code,
          "R143①: anisette 全灭必须打来源标记并有独立归因码 ✗ —— 全灭终局抛裸 URLError 时"
          "下游无法区分 anisette 链与 Apple 门户链，本机断网必然误报 Apple 服务失败")

    check(r143_attr in r143_classifier_code
          and r143_classifier_code.find(r143_attr) < r143_classifier_code.find('code: "SEAL-NET-102"')
          and r143_attr in r143_portal_code
          and r143_portal_code.find(r143_attr) < r143_portal_code.find('code: "SEAL-NET-102"')
          and r143_account_client_code.count(r143_attr) == 3
          and r143_account_client_code.find(r143_attr) < r143_account_client_code.find("AppleServiceFailurePolicy.networkFailure(")
          and r142_svm_code.count(r143_attr) == 1
          and r142_svm_code.find(r143_attr) < r142_svm_code.find("isNetworkError(error)", r142_svm_code.find(r143_attr)),
          "R143②: 全部归类入口必须在 NET-101/102 之前先判 anisette 标记 ✗ —— 任一入口漏接"
          "或顺序被换回去，该链路的断网失败又会指错方向（分类器/签名链/登录链/设置页兜底都算）")

    # ── R144：2026-10-22 凭据改键＋双写自愈＋永不自动删（0.1.52 第 7 项）──
    #
    # secret 旧形态以随机 UUID（记录 id）为钥匙串查找键，记录重建/迁移即
    # 悬空；删记录连带真删 secret，缺失以错误级 SEAL-INVENTORY-100b 成对
    # 刷屏且无自愈。本项：查找键改登录 ID 归一化、Keychain 主存＋App
    # Support AES-GCM 保险库双写自愈、删记录只 detach、缺失标「待恢复」。
    r144_vault_code = strip_comments(
        load("Seal/Infrastructure/Security/KeychainVault.swift"))
    r144_credvault_code = strip_comments(
        load("Seal/Infrastructure/Security/CredentialVault.swift"))
    r144_secret_code = strip_comments(
        load("Seal/Core/Accounts/AccountSecret.swift"))

    check(r144_vault_code.count("LoginIDNormalizer.vaultKey(forLoginID: secret.email)") == 2
          and 'code: "SEAL-KEYCHAIN-004"' in r144_vault_code
          and "func loadAllSecrets() throws -> [AccountSecret]" in r144_vault_code,
          "R144①: secret 必须以归一化登录 ID 为键、写后验证必须有专码 ✗ —— "
          "回到随机 UUID 键时记录重建即悬空、凭据无声丢失（INVENTORY-100b 的根）；"
          "loadAllSecrets 同步签名是 R125 两消费方的既有契约，不得悄悄改 async")

    check(r144_credvault_code.count("AES.GCM.seal") == 1
          and "AES.GCM.open" in r144_credvault_code
          and "credentialFingerprint" in r144_secret_code,
          "R144②: 保险库必须是设备钥匙的 AES-GCM 加密文件 ✗ —— 明文落盘"
          "等于把全部 Apple ID 凭据裸放在沙盒里")

    check("try await keychain.detach(accountID: account.id)" in r142_svm_code
          and r142_svm_code.count("CredentialRecoveryPolicy.shouldSkipInventorySync(account)") == 3
          and 'code: "SEAL-KEYCHAIN-005"' in r142_svm_code
          and "keychain.delete(accountID" not in r142_svm_code
          and 'code: "SEAL-INVENTORY-100' not in r142_svm_code
          and "try await detach(accountID: accountID)" in r144_vault_code,
          "R144③: 删记录只许 detach、凭据缺失只许标待恢复 ✗ —— 真删 secret 或恢复 100b"
          "错误级抛法，删号重加就永久丢凭据、库存还会成对刷屏")

    # ── R145：2026-10-22 日志去重合并＋留存 3000（0.1.52 第 8 项）──
    #
    # 重复来自「单点转发、全量放大」入口（log-46/47 里 AltSign relay 占
    # 63.6%/89.7%、anisette trace 23.7%/4.4%），产生点逐个压不住；环形
    # 1000 条一天实丢 7066 条，签名全程的关键过程留不住。存储层按脱敏后
    # 原值同键窗口合并（×N 计数、零归一化），逐项结果类永不合并。
    r145_store_code = strip_comments(
        load("Seal/Infrastructure/Diagnostics/SealLogStore.swift"))
    r145_entry_code = strip_comments(
        load("Seal/Core/Diagnostics/SealLogEntry.swift"))

    check("LogDedupPolicy.merging(entry, into: buffer)" in r145_store_code
          and "repeatCount: entry.repeatCount" in r145_store_code
          and "static let window: TimeInterval = 120\n" in r145_entry_code
          and "entry.operationResult == nil && entry.operationSummary == nil" in r145_entry_code
          and "static let defaultMaximumEntries = 3000\n" in r145_entry_code,
          "R145①: 日志入店必须先过窗口合并、逐项结果永不合并、留存上限 3000 ✗ —— "
          "append 改回无条件入队时同内容同秒刷屏、1000 条环形一天丢数千条；"
          "合并丢 repeatCount 则导出 ×N 静默消失")

    # ── R146：2026-10-23 已登录 ID 不许人为失效（规格第 14 条）＋导出/导入删除（第 13 条）──
    #
    # MJ 立规：已登录 ID 只许苹果官方失效或用户自己删除；覆盖更新/重签/记录
    # 重建等一切人为操作不许弄失效。log-48 实证：147 覆盖安装后两账号被报
    # KEYCHAIN-005 —— `load(accountID:)` 只有「UUID 键 → 保险库 accountID
    # 关联」两步兜底，secret 换键挂着（迁移补到归一化键/旧关联）即误判缺失。
    # 修法：load 带账号标识时全盘（钥匙串＋保险库）按 accountIdentifier 匹配
    # 自愈；各业务调用点必须把标识传下去。同批删除 MJ 拍板取消的口令
    # 导出/导入后端（「代码也不要」），防半成品死代码回潮。
    r146_vault_code = strip_comments(
        load("Seal/Infrastructure/Security/KeychainVault.swift"))
    r146_credvault_code = strip_comments(
        load("Seal/Infrastructure/Security/CredentialVault.swift"))
    r146_matcher_code = strip_comments(
        load("Seal/Core/Accounts/CredentialIdentityMatcher.swift"))
    r146_matcher_tests = load("SealTests/Security/CredentialIdentityMatcherTests.swift")
    r146_svm_code = strip_comments(
        load("Seal/Features/Settings/SettingsViewModel.swift"))
    r146_signing_code = strip_comments(
        load("Seal/Core/Signing/SigningCoordinator.swift"))

    check("func load(accountID: UUID, accountIdentifier: String? = nil)" in r146_vault_code
          and "CredentialIdentityMatcher.match(" in r146_vault_code
          and "accountIdentifier.isEmpty == false" in r146_matcher_code
          and "func findsOwnSecretAmongOthers()" in r146_matcher_tests
          and "func prefersMostCompleteSigningMaterial()" in r146_matcher_tests,
          "R146①: 按账号读凭据必须有全兜底（全盘按 accountIdentifier 匹配＋空标识 fail closed）✗ —— "
          "退回两步兜底时 secret 换键挂着即被误判「凭据待恢复」、用户被迫重新登录，"
          "违反「已登录 ID 不许人为失效」")

    check(r146_svm_code.count("accountIdentifier: account.accountIdentifier") >= 16
          and r146_signing_code.count("accountIdentifier: account.accountIdentifier") >= 7,
          "R146②: 业务调用点必须把账号标识传给 load ✗ —— "
          "调用点退回只传 UUID 时全兜底形同虚设，库存同步/签名链路照样误判失效")

    check("exportVaultData" not in r146_vault_code
          and "importVaultData" not in r146_vault_code
          and "makeExportFile" not in r146_credvault_code
          and "HKDF<SHA256>.deriveKey" not in r146_credvault_code,
          "R146③: 口令导出/导入后端必须保持删除（MJ 2026-10-23 拍板取消）✗ —— "
          "半成品死代码回潮：无入口、无恢复登录语义，留着只会被误当已交付功能")

    # ── R147：2026-10-23 抽屉仲裁全域统一＋图标交接去硬等＋接管不降级＋残留结算 ──
    #
    # MJ「抽屉、灵动岛、更新后台、进度条相关问题都修」：
    # ① 仲裁域从应用页提升到 RootTabView：更新抽屉与外观抽屉加入同一
    #    仲裁器（R120 的呈现行锚点随之迁移到门禁绑定 updateNoticeItem，
    #    「原生大抽屉覆盖标签栏」不变量不变），更新到达时强清外观抽屉的
    #    旧补丁删除；批量结果在场时根层抽屉只排队、不替用户消费结果。
    # ② 签名页/导入页图标子抽屉的两份 220ms 硬等删除，改 onDismiss 事件交接。
    # ③ 更新下载接管：attemptKind/alreadyRetriedFresh 随进行中记录持久化，
    #    进程被杀后接管不再降级 .fresh。
    # ④ 待更新残留链接：只剩待更新记录且与运行包同版本同构建时自注册直接
    #    结算（旧形态永远挂待安装列表）；保护分支命中写 SEAL-SELF-120 留痕。
    r147_root_code = strip_comments(load("Seal/App/RootTabView.swift"))
    r147_apps_code = strip_comments(
        load("Seal/Features/Apps/AppsRootView.swift"))
    r147_signing_sheet_code = strip_comments(
        load("Seal/Features/Apps/AppSigningSheet.swift"))
    r147_import_code = strip_comments(
        load("Seal/Features/Import/ImportConfirmationView.swift"))
    r147_downloader_code = strip_comments(
        load("Seal/Infrastructure/UpdateIPADownloader.swift"))
    r147_registrar_code = strip_comments(
        load("Seal/Core/Renewal/SelfAppRegistrar.swift"))
    r147_arbiter_tests = load("SealTests/Renewal/SheetArbitrationTests.swift")
    r147_registrar_tests = load(
        "SealTests/Renewal/SelfAppRegistrarPendingUpdateProtectionTests.swift")

    check("case appUpdate" in r141_arb_code
          and "case appearance" in r141_arb_code
          and "@State private var sheetArbiter = SheetArbiter()" in r147_root_code
          and "sheetArbiter: $sheetArbiter" in r147_root_code
          and "@Binding var sheetArbiter: SheetArbiter" in r147_apps_code
          and "private var updateNoticeItem: Binding<UpdateNotice?>" in r147_root_code
          and "sheetArbiter.allowsPresentation(of: .appUpdate)" in r147_root_code
          and "claimRootSheet(.appUpdate)" in r147_root_code
          and "pending == .appUpdate || pending == .appearance" in r147_apps_code
          and "func rootUpdateSheetHandoffIsSerial()" in r147_arbiter_tests,
          "R147①: 全局抽屉必须共用同一个 RootTabView 仲裁器 ✗ —— "
          "仲裁域退回应用页时更新抽屉与应用页抽屉各行其是，冷启动同窗口双呈复发；"
          "更新到达靠强清抢层会把用户正在看的外观抽屉直接掀掉")

    check("Task.sleep(for: .milliseconds(220))" not in r147_signing_sheet_code
          and "Task.sleep(for: .milliseconds(220))" not in r147_import_code
          and "onDismiss: performPendingIconAction" in r147_signing_sheet_code
          and "onDismiss: performPendingIconAction" in r147_import_code,
          "R147②: 图标子抽屉交接必须走 onDismiss 事件、不得硬等 220ms ✗ —— "
          "硬等既可能等不够（选择器撞上未关完的子抽屉被吞）也白慢一截")

    check("var attemptKind: UpdateDownloadAttemptKind?" in r147_downloader_code
          and "attemptKind: matchedRecord?.attemptKind ?? .fresh" in r147_downloader_code
          and "attemptKind: record?.attemptKind ?? .fresh" in r147_downloader_code,
          "R147③: 进程被杀后接管的下载任务必须按持久化记录恢复尝试种类 ✗ —— "
          "一律降级 .fresh 会让续传任务按全新下载的语义决策、回退预算被重置")

    check(r147_registrar_code.count("installed.replacesInstalledAppID = nil") >= 2
          and "已按待更新保护跳过覆盖" in r147_registrar_code
          and "func registrationSettlesResidualPendingRecordMatchingRunningVersion()" in r147_registrar_tests,
          "R147④: 待更新残留链接必须在自注册结算、保护命中必须留痕 ✗ —— "
          "不结算时已装上的更新永远挂在待安装列表；不留痕时下次复现又无从定案")

    # ── R148：2026-10-23 更新包在抽屉转交窗口不许丢失（MJ 真机追问）──
    #
    # 下载完成到抽屉自动转交进待安装列表之间约一秒：过去这段时间里
    # ① 进程被杀 ⇒ 包是随机文件名、无任何记录指向，下次只能重新下载；
    # ② 抽屉被关 / 任务被取消 ⇒ 取消清理把已下载并校验通过的包直接删掉。
    # 改法：下载器在校验通过后写「完成登记」（源 URL＋文件名），下次
    # download() 对同一源 URL 先查登记复用；抽屉侧下完之后的取消路径
    # 一律不删已登记的包，只有判无效（版本对不上 / 解析失败）才连文件
    # 带登记丢弃；转交成功清登记。
    r148_notice_code = strip_comments(load("Seal/Features/UpdateNoticeView.swift"))
    r148_tests = load("SealTests/Update/UpdateDownloadPolicyTests.swift")
    check("UpdateDownloadCompletedStore.save(" in r147_downloader_code
          and "UpdateDownloadCompletedStore.load(in: downloadsDirectory)" in r147_downloader_code
          and "completed.sourceURL == url.absoluteString" in r147_downloader_code
          and "func clearCompletedDownload(for fileURL: URL)" in r147_downloader_code
          and "func discardCompletedDownload(at fileURL: URL)" in r147_downloader_code
          and "UpdateDownloadCompletedStore.clear(in: downloadsDirectory)" in r147_downloader_code,
          "R148①: 已校验的更新包必须落完成登记、同源下载必须先复用登记 ✗ —— "
          "没有登记时转交窗口里进程被杀就只能整包重下；复用是找回的唯一路径")
    check("deleteDownloadedFile(" not in r148_notice_code
          and "removeItem(" not in r148_notice_code
          and "await appsViewModel.importSelfUpdateFile(url)" in r147_root_code
          and "func completedDownloadRecordRoundTripsAndClears()" in r148_tests,
          "R148②: 更新抽屉必须保留用户选取的原始 IPA，并通过 Seal 自更新导入事务交接")

    # ── R113：2026-10-03 导入按钮真液态玻璃 ──
    #
    # 来源：用户真机截图（iOS 27）—— 右上角 `+` 按钮是个白圈描边，玻璃根本没渲染。
    # 根因：在自定义 ButtonStyle 里手贴 `.glassEffect(.regular, in: .circle)`，
    # 系统在 ButtonStyle 上下文里渲染不出液态玻璃 ⇒ 看着和 iOS 26 以下的实色回退
    # 一模一样（"假玻璃"）。iOS 26+ 的正确姿势是系统 `.glass` 按钮样式。
    r113_root_code = strip_comments(load("Seal/Features/Apps/AppsRootView.swift"))

    check("struct ImportButtonGlassModifier: ViewModifier" in r113_root_code
          and ".buttonStyle(.glass)" in r113_root_code
          and ".buttonBorderShape(.circle)" in r113_root_code
          and "struct ImportFallbackButtonStyle: ButtonStyle" in r113_root_code,
          "R113①: 导入按钮在 iOS 26+ 必须用系统 `.glass` 按钮样式 ✗ —— "
          "手贴 `.glassEffect` 在 ButtonStyle 里渲染不出玻璃（真机白圈描边）；"
          "iOS 26 以下保留实色回退 `ImportFallbackButtonStyle`，不改变导入行为")

    check("struct ImportGlassButtonStyle" not in r113_root_code,
          "R113②: 手贴 glassEffect 的旧 `ImportGlassButtonStyle` 必须删除 ✗ —— "
          "留着它等于留着「假玻璃」的模板，下次有人 copy-paste 又中招")

    # R113③：label 段（plus 图标到玻璃 modifier 之间）不得有 44x44 frame。
    r113_plus_section = r113_root_code.split('Image(systemName: "plus")')
    r113_plus_section = r113_plus_section[1].split(".modifier(ImportButtonGlassModifier())")[0] \
        if len(r113_plus_section) > 1 else ""
    check(".frame(width: 44, height: 44)" not in r113_plus_section,
          "R113③: 导入按钮的 label 不得带 44x44 frame ✗ —— "
          "frame 加在 label 上会把玻璃撑到 44pt（用户反馈太大）；"
          "玻璃按内容自适应系统规范尺寸，44x44 只加在 Button 上保证触控目标")

    # ── R115：profile-only 设备调用超时与污染自愈 ──
    # 旧的 363 前置枚举已移除：它只写诊断，超时后底层 FFI 仍运行，会和注入读回竞争。
    r115_installer_code = strip_comments(load("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift"))

    # ── R117：2026-10-04 并行续签 ──
    #
    # 用户要求快捷指令与 App 内一样快。串行时 2 个 App 要 16-20 秒，
    # 大头是 Apple Portal 网络 I/O。改法：
    # ① `RenewalCoordinator.process()` 里按**预测路径**分区并行 ——
    #    profile-only 项（2026-10-04 起含预测为 profile-only 的 Seal）用 task group 并行，
    #    预测 fullResign 的 Seal 串行殿后（自替换会杀进程，不能并行）；
    # ② `ProfileOnlyProvisioningProfileInstaller.installAndVerify` 改排队
    #    （替代 351 抛错），拿锁后自愈污染（替代 350 抛错）；
    # ③ 路径信号按 appID 隔离（替代单变量 + 每项重置，并行下是竞态）。
    r117_renewal = strip_comments(load("Seal/Core/Renewal/RenewalCoordinator.swift"))
    check("withThrowingTaskGroup(of: (Int, ProcessItemOutcome, RenewalRoundItem).self)" in r117_renewal
          and "private func processItem(" in r117_renewal
          and "serialLastItems" in r117_renewal
          and "parallelItems" in r117_renewal
          and "predictsProfileOnlyForSeal" in r117_renewal,
          "R117①: 批量续签必须并行（按预测路径分区，fullResign 的 Seal 串行殿后）✗ —— "
          "串行时 2 个 App 要 16-20 秒，用户要求快捷指令与 App 内一样快；"
          "预测 fullResign 的 Seal 绝不能进并行组：自替换会杀掉进程")
    check("private var renewalExecutionPaths: [UUID: RenewalExecutionPath]" in r117_renewal
          and "currentRenewalExecutionPath" not in r117_renewal,
          "R117②: 路径信号必须按 appID 隔离 ✗ —— "
          "旧的单变量 + 每项重置在并行下是竞态，上一项的 `.profileOnly` 会泄漏到下一项，"
          "Seal 那一项会被误记成成功而它其实换了进程")
    check("while isBusy {" in r115_installer_code
          and "try Task.checkCancellation()" in r115_installer_code
          and "isBusy = true" in r115_installer_code
          and "SEAL-PROFILE-351" not in r115_installer_code,
          "R117③: 设备注入必须排队而非抛 351 ✗ —— "
          "并行后多项会同时到达注入，直接抛错等于让第二项白白失败；"
          "`misagent` 仍是同一时间只有一项在写（排队保证）")

    # R117④: Seal 路径预测必须保守（2026-10-04）——
    # 预测 profile-only 但实际 fullResign ⇒ 进程在并行中被杀（灾难）；
    # 预测 fullResign 但实际 profile-only ⇒ 只是多等一轮（无害）。
    # 因此：非 Seal 直接 false；必须查 policy 判 eligible；证书缺失也 false。
    r117_signing = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))
    r117_predictor = section_or_empty(
        r117_signing,
        "    func predictsProfileOnlyForSeal(app: AppRecord, accountID: UUID?) async -> Bool {",
        "\n    func signAndInstall("
    )
    check("func predictsProfileOnlyForSeal(app: AppRecord) async -> Bool" in r117_signing
          and "guard app.isSeal else { return false }" in r117_signing
          and "case .eligible = predicted else { return false }" in r117_signing
          and "SelfSigningBootstrapPolicy.requiresFullResign(" in r117_predictor
          and "hasLocalPrivateKey(" in r117_predictor,
          "R117④: Seal 路径预测必须保守 ✗ —— "
          "误判 profile-only 会让自替换杀掉并行中的进程；"
          "任何不确定都必须返回 false 走串行殿后")


    # 同一个 misagent 原生调用仍在运行时，后继 profile 写入等它返回；
    # 该队列只保护同一个服务，不得把安装清单、签名或无关业务串成全局锁。
    profile_wait = section(
        r115_installer_code,
        "func installAndVerify(",
        "private func inject("
    )
    check("while isBusy {" in profile_wait
          and "try Task.checkCancellation()" in profile_wait
          and 'code: "SEAL-PROFILE-357"' not in profile_wait,
          "R127: only an active call to the same misagent service may queue a profile write")
    profile_log_index = load("docs/qa/log-code-index.md")
    check("SEAL-PROFILE-357" in profile_log_index
          and '"code": "SEAL-PROFILE-357"' in load("docs/error-catalog/profile.json"),
          "R127: preserve help text for legacy logs even though current profile writes no longer emit this code")

    device_verifier = strip_comments(load("Seal/Features/Apps/InstalledAppDeviceVerifier.swift"))
    probe_body = section(
        device_verifier,
        "static func isInstalled(\n",
        "private static func unavailableError"
    )
    probe_gate = load("Seal/Core/Apps/InstalledAppRefreshProbePolicy.swift")
    check("BlockingCall.bounded(" in probe_body
          and "cancelsWorkOnTimeout: false" in probe_body
          and re.search(
              r"onLateCompletion:\s*\{\s*_\s*in\s+"
              r"await InstalledAppRefreshProbeGate\.inventory\.finish\(probeID: probeID\)\s+"
              r"await InstalledAppInventoryOperationLease\.end\(operationLease, using: operationCoordinator\)",
              probe_body
          ) is not None
          and "onWorkNeverStarted:" in probe_body
          and "onWorkNeverStarted: {\n                await InstalledAppRefreshProbeGate.inventory.finish(probeID: probeID)" in probe_body
          and "InstalledAppInventoryOperationLease.end(operationLease, using: operationCoordinator)" in probe_body
          and "withTaskCancellationHandler" not in probe_body
          and "guard activeProbeID == probeID else { return }" in probe_gate,
          "R126: a cancelled device probe must retain its gate until native completion and ignore stale completions")
    device_probe_tests = load("SealTests/InstalledApps/InstalledAppRefreshProbeGateTests.swift")
    check("timedOutWaiterKeepsGateUntilNativeCallActuallyReturns" in device_probe_tests
          and "staleCompletionCannotReleaseANewerProbe" in device_probe_tests,
          "R126: device probe cancellation and stale completion behavior need regression coverage")

    # ── R92：后台触发的**设备通道时序** ＋ 通道瞬时错误重试 ＋ 未预期错误可观测 ──────
    # 来源：2026-09-26 构建 53 真机（用户导出 `Seal-log`）。
    #   21:10:37 `SEAL-BACKGROUND-006`（快捷指令触发）＋ 同秒 `-001`（保活）
    #            ⇒ **触发链路是通的**；
    #   21:10:43 `SEAL-PROFILE-363` 的 `fallbackReason` =「设备端描述文件枚举**不可用**
    #            （通道未就绪或解析失败）」⇒ **点火那一刻通道确实不可用**；
    #   21:11:05 / 21:11:35 两项均以 `Minimuxer.MinimuxerError 1`（`NoConnection`）失败；
    #   同一构建、几分钟前（21:09:34 / 21:09:43）前台续签 **2/2 成功**。
    #   ⇒ 三条判据：① 点火前必须用**强判据**等通道；② 通道瞬时错误必须可重试；
    #     ③ 未预期错误必须带 `[域 码]`（否则下一次还是查不出根因）。
    r92_view_model = load("Seal/Features/Apps/AppsViewModel.swift")
    r92_view_model_code = strip_comments(r92_view_model)
    # ⚠️ `section_or_empty` 的结束锚点是**一行注释** ⇒ 必须先切段、再剥注释
    #（反过来锚点会被剥掉，切出空串 ⇒ 所有断言在空区间里失败）。
    r92_trigger = strip_comments(section_or_empty(
        r92_view_model,
        "    func refreshAllFromBackgroundTrigger(activityID:",
        "    private var hasActiveSigningWork:"
    ))
    r92_wait = strip_comments(section_or_empty(
        r92_view_model,
        "    private func awaitDeviceChannelBeforeBackgroundRenewal() async {",
        "\n    /// 「重试失败项」"
    ))
    r92_signing = strip_comments(load("Seal/Core/Signing/SigningCoordinator.swift"))
    r92_renewal = strip_comments(load("Seal/Core/Renewal/RenewalCoordinator.swift"))
    r92_policy = strip_comments(load("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift"))
    r92_index = load("docs/qa/log-code-index.md")
    r92_policy_tests = load("SealTests/Renewal/DeviceChannelTransientPolicyTests.swift")
    r92_minimuxer_cases = re.findall(
        r"^    case ([A-Za-z_][A-Za-z0-9_]*)\s*$",
        strip_comments(load("Vendor/Minimuxer/Sources/MinimuxerError.swift")),
        re.M
    )
    r92_await_call = "await self.awaitDeviceChannelBeforeBackgroundRenewal()"

    check(r92_await_call in r92_trigger
          and "self.refreshAll(activityID: activityID)" in r92_trigger
          and r92_trigger.index(r92_await_call) < r92_trigger.index("self.refreshAll(activityID: activityID)"),
          "R92①: 后台触发必须**先等设备通道就绪、再点火**（等待调用要排在 `refreshAll()` 之前）✗ —— "
          "快捷指令走的是**冷启动的新进程**（`SEAL-BACKGROUND-001` 与 `-006` 同秒出现），"
          "点火那一刻通道还在起步；构建 53 真机那一轮两项都以 `MinimuxerError 1` 失败")

    check("await installChannel.verifiedDeviceIdentifier() == nil" in r92_wait
          and "_ = try await installChannel.start()" in r92_wait
          and "isReady()" not in r92_wait
          and "clearFailureCooldown()" not in r92_wait,
          "R92②: 等通道必须用**强判据** `installChannel.start()`（走完 reset + RSD 握手 + 轮询）✗ —— "
          "不得退化成 `isReady()`（`Minimuxer.ready()` 只是一次裸 TCP 可达性探测，"
          "隧道端口一通就放行 —— 构建 53 真机正是「闸门放行、紧接着枚举失败」这个组合）；"
          "也不得调 `clearFailureCooldown()`（那是「用户主动刷新」的语义，"
          "会让每次后台触发都白等一轮 75 秒诊断）")

    # ⚠️ 判据串必须带**上下文**（`code: "…"` / 反引号），不能写裸码：
    #   变异形态是「把码改名」（`-008` → `-008x`），而 `SEAL-BACKGROUND-008x`
    #   **仍然包含** `SEAL-BACKGROUND-008` ⇒ 裸码断言在变异后照样成立 ⇒ 变异没有判别力
    #   （2026-09-26 用 check-mutation-power.py 抓到，两条 R92③ 都是这个形态）。
    check('code: "SEAL-BACKGROUND-007"' in r92_view_model_code
          and 'code: "SEAL-BACKGROUND-008"' in r92_view_model_code
          and 'code: "SEAL-BACKGROUND-009"' in r92_view_model_code
          and "`SEAL-BACKGROUND-007`" in r92_index
          and "`SEAL-BACKGROUND-008`" in r92_index
          and "`SEAL-BACKGROUND-009`" in r92_index,
          "R92③: 等待通道的三个码（`-007` 开始等 / `-008` 已就绪 / `-009` 未就绪仍点火）"
          "必须都留痕**并登记进 `docs/qa/log-code-index.md`** ✗ —— "
          "这条链路在后台跑、界面上什么都没有，用户发来日志时第一件事就是查码表")

    # 操作仲裁（2026-09-27）：手动与后台相遇时**不许静默丢弃**。
    #   · `SEAL-BACKGROUND-014`：后台触发发现已有操作在跑 ⇒ **让位**并留痕（不重复点火）；
    #   · `SEAL-OP-002`：用户手动点的请求被未完成的操作挡住 ⇒ 明确说出**被谁挡住**。
    # 两个码都必须登记进码表 —— 否则用户报「点了没反应」时，日志里那两条码无从判读。
    check('code: "SEAL-BACKGROUND-014"' in r92_view_model_code
          and 'code: "SEAL-OP-002"' in r92_view_model_code
          and "`SEAL-BACKGROUND-014`" in r92_index
          and "`SEAL-OP-002`" in r92_index,
          "R92⑪: 后台触发「让位」与「已有操作在进行」两个码必须留痕**并登记进 "
          "`docs/qa/log-code-index.md`** ✗ —— "
          "这两条正是「手动续签被快捷指令挡住 / 点了没反应」在日志上的唯一证据；"
          "不登记的话用户发来日志也判读不出来")

    check(r92_wait.count("return") == 1
          and "if let failureDetail {" in r92_wait,
          "R92④: 等不到通道也必须**照常点火**（不得 early return）✗ —— "
          "把这条链路改成「通道不成就什么都不做」等于把功能关掉（技能 §7.18）；"
          "兜底交给 R92⑥ 的通道瞬时错误重试。`return` 恰好 1 处 = 顶部那个 "
          "`guard let installChannel else { return }`")

    check(r92_minimuxer_cases[:3] == ["NoDevice", "NoConnection", "PairingFile"]
          and 'minimuxerErrorDomain = "Minimuxer.MinimuxerError"' in r92_policy
          and "transientChannelErrorCodes: Set<Int> = [0, 1]" in r92_policy
          and "static func isTransientChannelFailure(_ error: Error) -> Bool {" in r92_policy,
          "R92⑤: 通道瞬时判据的「域 + 序号」必须与 `MinimuxerError` 的声明顺序一致 ✗ —— "
          "判据是**结构化**的（domain ＋ case 序号），而序号是「声明顺序」的隐式契约："
          "一旦有人在 `NoDevice` 前面插 case 或换序，判据就**静默失效**"
          "（只在真机上表现为「本该重试却没有重试」，日志里看不出任何异常）；"
          "另外 `Error` 重载必须保留 —— 调用点只拿得到 `Error`，而判据本体必须是"
          "「可构造输入的纯函数」（测试 target 看不到 `MinimuxerError`）")

    check("if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }"
          in r92_renewal
          and r92_renewal.index(
              "if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }"
          ) < r92_renewal.index("return AppleServiceFailurePolicy.isNetworkError(error)"),
          "R92⑥: 通道瞬时判定必须排在网络错误判定**之前** ✗ —— "
          "通道错误的 `NSError` 域是 `Minimuxer.MinimuxerError`，"
          "`AppleServiceFailurePolicy.isNetworkError` 认不出来 ⇒ 排到后面等于没加")

    check("DeviceChannelTransientPolicy.retryDelayNanoseconds(forAttempt: attempt)" in r92_signing
          and "channelRetryDelayNanoseconds: UInt64 = 8_000_000_000" in r92_policy,
          "R92⑦: 路由恢复须使用有界的复探窗口")
    check('reason: "签名失败了，遇到了未知错误。\\(ImportFailure.sendLogToAuthor)。"'
          in r92_view_model_code
          and 'reason: "安装失败了，遇到了未知错误。\\(ImportFailure.sendLogToAuthor)。"'
          in r92_signing
          and 'reason: "Seal 更新失败了，请重试。"'
          in r92_signing
          and "[\\(nsError.domain) \\(nsError.code)]" not in r92_view_model_code
          and "[\\(nsError.domain) \\(nsError.code)]" not in r92_signing
          and "SEAL-SIGN-500 底层诊断" in r92_view_model_code
          and "SEAL-INSTALL-500 底层诊断" in r92_signing
          and "SEAL-SELF-109 底层诊断" in r92_signing
          and "安装诊断（" in r92_signing
          and "技术信息已写入脱敏日志" not in r92_view_model_code
          and "技术信息已写入脱敏日志" not in r92_signing,
          "R92⑧: 四处「未预期错误」用户文案去术语、诊断改走日志 ✗ —— "
          "用户文案不得带 `[域 码]`（MJ 2026-10-04 要求）；"
          "但 `SEAL-SIGN-500/INSTALL-500/SELF-109 底层诊断` 日志行必须存在，"
          "否则真机失败时根因在导出的日志里不存在（2026-09-26 构建 53 教训）")

    check("func deviceAbsentAndConnectionLostAreTransient()" in r92_policy_tests
          and "func pairingFileIsDeliberatelyNotTransient()" in r92_policy_tests
          and "func channelRetryDelayIsLongerThanNetworkRetryBase()" in r92_policy_tests
          and "func renewalCoordinatorTreatsChannelFailuresAsRetryable()" in r92_policy_tests,
          "R92⑨: 通道瞬时判据必须有单测 ✗ —— "
          "它的错法只在真机上表现为「本该重试却没有重试」，不崩、不报错、日志里也看不出来")

    # 🔴 通道瞬时判据的**第二种形态**：安装链路归类出的 `ImportFailure` 码（2026-09-27）。
    #   R92⑤ 只钉了「域 ＋ 序号」—— 那是**裸 `MinimuxerError`** 的形态；而安装链路
    #   （`start()` / `connectionFailure` / `discoveryFailure`）是**归类成带码的
    #   `ImportFailure` 之后才抛给续签侧**的 ⇒ 只认「域 ＋ 序号」时这些码会落空，
    #   通道抖动又被当成终态错误（构建 53 那个错法换一层包装复现）。
    r92_import_block = section_or_empty(
        r92_policy,
        "static let transientChannelFailureCodes: Set<String> = [",
        "static func isTransientChannelFailure(_ failure: ImportFailure)"
    )
    r92_import_codes = re.findall(r'"(SEAL-[A-Za-z0-9\-]+)"', r92_import_block)
    check(r92_import_codes == [
        "SEAL-INSTALL-701", "SEAL-INSTALL-705", "SEAL-INSTALL-706b",
        "SEAL-INSTALL-706t", "SEAL-INSTALL-708", "SEAL-INSTALL-709",
        "SEAL-INSTALL-710", "SEAL-VPN-001", "SEAL-PROFILE-356",
    ],
          "R92⑩: 「安装提交之前」的通道失败码必须**逐条显式列出**（且不得混入安装阶段 / "
          "确定性拒绝 / 配对类码）✗ —— 这张表是「词表同源」的落点：安装链路归类出的通道码"
          "必须能被续签重试侧认出来，否则整轮白做；而收进 `702` / `702d`（安装阶段，"
          "底下那次安装可能还在跑）或 `702t`（超时 ≠ 失败）会在同一 Bundle ID 上造出并发 installd")

    r92_error_overload = section_or_empty(
        r92_policy,
        "static func isTransientChannelFailure(_ error: Error) -> Bool {",
        "static let channelRetryDelayNanoseconds"
    )
    check("if let failure = error as? ImportFailure {" in r92_error_overload
          and "return isTransientChannelFailure(failure)" in r92_error_overload,
          "R92⑩b: `Error` 重载必须**优先按 `ImportFailure` 的码判** ✗ —— "
          "`error as NSError` 对 Swift 结构体错误只给出 `Seal.ImportFailure` 这种非 Minimuxer 域，"
          "不先判它，安装链路那些通道码会静默落空")

    r92_channel_check = "if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }"
    r92_net_branch = "if let failure = error as? ImportFailure {"
    check(r92_channel_check in r92_renewal
          and r92_net_branch in r92_renewal
          and r92_renewal.index(r92_channel_check) < r92_renewal.index(r92_net_branch),
          "R92⑩c: 通道判定必须排在 `ImportFailure` 的 `SEAL-NET-` 判定**之前** ✗ —— "
          "安装链路把通道错误归类成带码的 `ImportFailure` 才抛上来，"
          "排到 `SEAL-NET-` 分支后面等于没加")

    check("func channelFamilyImportFailuresAreTransient()" in r92_policy_tests
          and "func installationStageAndTerminalCodesAreNotTransient()" in r92_policy_tests,
          "R92⑩d: `ImportFailure` 通道码判据必须有单测（该重试的收全、不该重试的别收）✗ —— "
          "它的错法只在真机上表现为「本该重试却没有重试 / 白等一轮又失败」")

    # ── R93：profile-only 续签的「超时污染」必须能自愈（2026-09-27 真机）──────────
    #
    # 现象：`SEAL-PROFILE-363` 开场 → `installProvisioningProfile` 超时（`-352`）
    #   → 置「污染」标记 → 之后**每一项** profile-only 续签都被 `-350` 挡下 ⇒ 成片失败。
    # 根因：标记是**永久**闸门、没有解除路径；而保活让进程**跨轮存活** ⇒ 一次通道抖动
    #   毒掉本进程后续全部续签，直到用户重启 Seal（正是用户报的「续签有问题」）。
    # 判据：① 污染标记必须是**可一次性消费**的纯状态机（actor 私有 `Bool` 测不到）；
    #   ② 「消费 + 重置 + 注入」必须在**同一串行临界区**里原子完成；
    #   ③ 三个超时码必须纳入续签重试（同一项才能自愈），并与「安装提交前」那批**分开**。
    #
    # ⚠️ 2026-10-04 并行续签把 ② 从 `SigningCoordinator.renewProfilesOnly` 搬进
    #   `ProfileOnlyProvisioningProfileInstaller.installAndVerify`：
    #   调用方先 consume 再等串行权，另一项可能在等待期间 reset ⇒ 把正在用的通道拆掉。
    #   现在拿锁后先消费，为真则 reset + start 再注入，三者原子。
    r93_installer = strip_comments(load(
        "Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift"))
    r93_gate = section_or_empty(
        r93_installer,
        "struct ProfileOnlyTaintGate {",
        "actor ProfileOnlyProvisioningProfileInstaller {"
    )
    r93_policy_set = section_or_empty(
        r92_policy,
        "static let profileOperationTimeoutCodes: Set<String> = [",
        "static func isTransientChannelFailure(_ error: Error) -> Bool {"
    )
    r93_gate_tests = load("SealTests/Renewal/ProfileOnlyTaintGateTests.swift")

    check("private(set) var isTainted = false" in r93_gate
          and "mutating func markTainted() {" in r93_gate
          and "mutating func consume() -> Bool {" in r93_gate
          and "let wasTainted = isTainted" in r93_gate
          and "isTainted = false" in r93_gate
          and "return wasTainted" in r93_gate,
          "R93①: 污染标记必须是**可一次性消费**的纯状态机（`consume()` 要「读取 + 清除」）✗ —— "
          "它原来是 actor 的私有 `Bool`：测试 target 看不到 Minimuxer ⇒ 判定测不到；"
          "而「没清标记」的错法不崩、不报错，只让**每一项**续签都白重置一次设备通道")

    # R93②（2026-10-04 并行续签）：「消费 + 重置 + 注入」在 actor 串行临界区原子完成。
    # 直接匹配代码块整体，不依赖 section 提取（section 边界在重构时易漂移）。
    # 2026-10-24：自愈块内新增子状态上报（`healingTaint`），仍在同一原子区内；
    # 顺序（消费→上报→重置→重建→留痕）与「注入前」位置不变。
    r93_heal_block = (
        "if taint.consume() {\n"
        "            await onProgress(.healingTaint)\n"
        "            profileServiceWarmUntilUptime = nil\n"
        "            await channel.reset()\n"
        "            _ = try await channel.start()\n"
        "            await onTaintHealed()\n"
        "        }"
    )
    # 2026-10-24：注入循环改为 enumerated 形态（上报第 i/N 份），锚点跟随。
    check(r93_heal_block in r93_installer
          and r93_installer.index(r93_heal_block)
              < r93_installer.index("for (index, material) in materials.enumerated() {")
          and "Minimuxer.reset()" not in r93_installer,
          "R93②: 「消费 + 重置 + 注入」必须在 actor 串行临界区里原子完成 ✗ —— "
          "消费漏了 ⇒ 一次超时毒掉后续全部续签；"
          "重置写在调用方 ⇒ 并行时另一项的 reset 会拆掉正在注入的通道（2026-10-04 真机竞态）；"
          "重置若写成裸 `Minimuxer.reset()` ⇒ 只拆 Rust 会话、留着通道的 Swift 缓存，"
          "下一次 `start()` 仍会还回那个已作废的 UDID；"
          "**reset 之后漏了 `start()`** ⇒ `Muxer.isrppairing` 已被归零 ⇒ "
          "下一次注入会选 **Lockdown** 传输（走 usbmuxd），而本环境是 RemotePairing ⇒ "
          "自愈反而造出一次「重置后第一次操作必失败」")

    r93_codes = re.findall(r'"(SEAL-[A-Za-z0-9\-]+)"', r93_policy_set)
    check(r93_codes == ["SEAL-PROFILE-355t", "SEAL-PROFILE-352", "SEAL-PROFILE-353"]
          and "transientChannelFailureCodes.contains(failure.code)\n"
              "            || profileOperationTimeoutCodes.contains(failure.code)" in r92_policy,
          "R93③: 三个描述文件超时码必须纳入续签重试、且与「安装提交前」那批**分开** ✗ —— "
          "不纳入 ⇒ 同一项不会自愈（只靠下一项救场）；"
          "混进 `transientChannelFailureCodes` ⇒ 丢掉「重试前要不要先重置传输」这条区别"
          "（那批不需要重置，这三个**必须**重置）—— 那正是 R05「超时 ≠ 失败」的落点")

    check('code: "SEAL-PROFILE-355"' in r92_signing
          and "`SEAL-PROFILE-355`" in r92_index,
          "R93④: 自愈动作必须留痕 `SEAL-PROFILE-355` 并登记进 "
          "`docs/qa/log-code-index.md` ✗ —— 这条链路在批量 / 后台跑，"
          "没有它时「一次超时毒掉后续全部续签」在日志上完全看不出来")

    check("struct ProfileOnlyTaintGateTests" in r93_gate_tests
          and "func consumeIsOneShot()" in r93_gate_tests
          and "func profileTimeoutCodesAreRetryable()" in r93_gate_tests,
          "R93⑤: 污染标记与三个超时码必须有单测 ✗ —— "
          "它们的错法只在真机上表现为「白重置一次通道」或「本该自愈却没有」，"
          "不崩、不报错、日志里也看不出来")

    # ── R94：通道「不就绪原因」必须能判读 + 掉线必须自愈（2026-09-27 真机）────────
    #
    # 现象：续签 / 安装失败时用户只看到「设备连接失败（超时 / 网络不可达 / 无设备）」，
    #   分不清「LocalDevVPN 没开」与「设备没响应」—— 那是两种完全不同的下一步动作；
    #   而且「重试三次都撞同一个死会话」（缓存会话已掉线、却仍在 900 秒窗口内被复用）。
    # 判据：① vendor 的 `MinimuxerReadyIssue` 与 Seal 侧 `ChannelReadinessPolicy` 的字符串
    #   映射必须一一对应（`rawValue` 是跨模块契约，测试 target 看不到 Minimuxer）；
    #   ② 安装入口必须走**带原因**的门禁；③ 分类只允许一份（禁止在通道里再抄一张表）；
    #   ④ `Minimuxer.reset()` 之后必须连 Swift 侧会话缓存一起作废；
    #   ⑤ 掉线判定必须接线并留痕；⑥ 两条纯函数必须有单测。
    r94_vendor = strip_comments(load("Vendor/Minimuxer/Sources/Minimuxer.swift"))
    r94_readiness = strip_comments(load("Seal/Core/Renewal/ChannelReadinessPolicy.swift"))
    r94_channel = strip_comments(load(
        "Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift"))
    r94_ready_tests = load("SealTests/Renewal/ChannelReadinessPolicyTests.swift")
    r94_drop_tests = load("SealTests/Renewal/DeviceChannelVPNDropPolicyTests.swift")
    r94_index = load("docs/qa/log-code-index.md")

    r94_issue_raws = [
        "noVPNInterface", "tunnelUnreachable", "notStarted",
        "usbmuxdNotReady", "heartbeatStale", "noDevice"
    ]

    check("public enum MinimuxerReadyIssue: String" in r94_vendor
          and "public static func readyVerdict() -> MinimuxerReadyVerdict {" in r94_vendor
          # ⚠️ `ready()` 是单表达式函数（隐式返回），源码里**没有** `return` ——
          #    锚点按代码写（AGENTS.md：冲突时以代码为准）。
          and "readyVerdict().isReady" in r94_vendor
          # ⚠️ 两个类型都**嵌套**在 `public struct Minimuxer` 里 ⇒ Seal 侧必须写限定名。
          #    2026-09-27 CI 实测：裸名 `MinimuxerReadyVerdict` 直接
          #    `cannot find type in scope`，`swift-regression` 整档红。
          and "-> Minimuxer.MinimuxerReadyVerdict?" in r94_channel
          and all(("case " + raw) in r94_vendor for raw in r94_issue_raws)
          and all(('"' + raw + '"') in r94_readiness for raw in r94_issue_raws),
          "R94①: vendor 的 `MinimuxerReadyIssue` 与 Seal 侧 `ChannelReadinessPolicy` "
          "必须一一对应、且嵌套类型必须写限定名 ✗ —— `rawValue` 是跨模块契约"
          "（测试 target 看不到 Minimuxer，只能吃字符串）：改 vendor 的 case 名而不同步映射 ⇒ "
          "该原因静默落进 `unknown`；写裸名 `MinimuxerReadyVerdict` ⇒ 编译不过")

    check("func requireReady() async throws" in r94_channel
          and "try await requireReady()" in r94_channel
          and "Self.readinessFailure(for: verdict.issue?.rawValue)" in r94_channel
          and "guard await isReady() else { throw Self.channelNotReadyFailure }"
              not in r94_channel,
          "R94②: 安装入口必须走**带原因**的就绪门禁 ✗ —— "
          "退回裸 `isReady()` ⇒ 判定仍等价，但失败原因丢失："
          "「LocalDevVPN 没开」会被显示成「设备没响应」"
          "（用户去重启 iPhone，而该做的是打开 LocalDevVPN）")

    check("enum ChannelReadinessPolicy {" in r94_readiness
          and "static func cause(fromIssueRawValue" in r94_readiness
          and "switch ChannelReadinessPolicy.cause(fromIssueRawValue: issueRawValue) {"
              in r94_channel
          and r94_channel.count("switch ChannelReadinessPolicy.cause(fromIssueRawValue") == 1,
          "R94③: 原因分类只允许**一份**（`ChannelReadinessPolicy`）✗ —— "
          "在通道里再抄一张 `switch` ⇒ 两张表迟早漂移，"
          "「改了一处、漏了另一处」正是本仓反复踩的坑")

    # ⚠️ 邻近判定只看**代码行**（去掉注释与空行）—— 在 `reset()` 与作废缓存之间
    #    插一段说明是正常的（本仓注释密度高），不该把不变量判成红；
    #    但两者之间**隔着真正的代码**（比如先 `waitForNetworkRefresh` 再作废）就不行。
    r94_code_lines = [r94_ln for r94_ln in r94_channel.split("\n") if r94_ln.strip()]
    r94_reset_calls = sum(1 for r94_ln in r94_code_lines if "Minimuxer.reset()" in r94_ln)
    r94_reset_pairs = 0
    for r94_i, r94_line in enumerate(r94_code_lines):
        if "Minimuxer.reset()" in r94_line:
            if any("invalidateCachedSession()" in r94_ln
                   for r94_ln in r94_code_lines[r94_i + 1:r94_i + 7]):
                r94_reset_pairs += 1
    check(r94_reset_calls > 0 and r94_reset_pairs == r94_reset_calls,
          "R94④: `Minimuxer.reset()` 之后必须连 Swift 侧会话缓存一起作废 ✗ —— "
          "`Minimuxer.reset()` 拆的是 Rust 会话，而 `start()` 复用的是本 actor 的 "
          "`cachedDeviceIdentifier` / `lastSuccessfulStart` ⇒ 不清缓存时，"
          "下一次 `start()` 会在 900 秒窗口内直接还回那个已作废的 UDID"
          "（真机形态：重试三次都撞同一个死会话）")

    check("DeviceChannelVPNDropPolicy.isVPNDrop(error)" in r94_channel
          and "await noteVPNDropIfNeeded(error)" in r94_channel
          and 'code: "SEAL-VPN-003"' in r94_channel
          and "`SEAL-VPN-003`" in r94_index,
          "R94⑤: 隧道掉线必须被识别、作废缓存并留痕 ✗ —— "
          "识别漏了 ⇒ 掉线后的重试继续复用死会话；"
          "不留痕 ⇒ 这条链路在批量 / 后台跑，日志上看不出「为什么这轮又失败」")

    check("struct ChannelReadinessPolicyTests" in r94_ready_tests
          and "func mapsEveryVendorIssueRawValue()" in r94_ready_tests
          and "struct DeviceChannelVPNDropPolicyTests" in r94_drop_tests
          and "func detectsTunnelDropMarkers()" in r94_drop_tests
          and "func deterministicRejectionsAreNotDrops()" in r94_drop_tests,
          "R94⑥: 两条纯函数必须有单测 ✗ —— "
          "它们的错法只在真机上表现为「给错下一步动作」或「重试撞死会话」，"
          "不崩、不报错、编译也过")

    # ── R95：RemotePairing 端口必须能自愈（2026-09-27：隧道通、端口不可达）────────
    #
    # 现象：LocalDevVPN 通、隧道也通，但续签 / 安装始终「连不上设备」，重试也只撞同一个死端口。
    # 根因：iOS **不保证** `_remotepairing._tcp` 挂在固定端口，而 Seal 把它硬编码成 49152
    #   （`MuxerConstants.rsdPort`）⇒ 设备侧守护进程换端口之后，就变成「隧道通、这个端口不通」。
    # 判据（对齐上游 SideStore `MinimuxerWrapper` 的「失败后经 Bonjour 重查端口、变了就换」）：
    #   ① `NSBonjourServices` 必须声明 `RemotePairingPortPolicy.serviceTypes` 的**每一个**
    #      服务类型（漏一个 ⇒ 那个类型的 `NWBrowser` 静默无结果）；
    #   ② 触发重查的失败码必须是**显式集合**（禁止数字区间）；
    #   ③ 两处调用点都必须接线，且换端口必须发生在 `reset()` **之前**；
    #   ④ 采纳必须走 `Minimuxer.setRemotePairingPort` 并留痕 `SEAL-VPN-004`；
    #   ⑤ Rust 侧换端口必须写入状态、经 FFI 暴露、并让连接用动态端口；
    #   ⑥ 判据必须有单测（含「相邻码 / 设备语义错误不触发」）。
    r95_policy = strip_comments(load("Seal/Core/Renewal/RemotePairingPortPolicy.swift"))
    r95_discovery = strip_comments(load(
        "Seal/Infrastructure/Installation/RemotePairingPortDiscovery.swift"))
    r95_channel = strip_comments(load(
        "Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift"))
    r95_ffi_swift = strip_comments(load(
        "Vendor/Minimuxer/RustBridge/MinimuxerBridgeIdevice.swift"))
    r95_rust = strip_comments(load("Vendor/Minimuxer/RustBridge/src/idevice_support/rsd.rs"))
    r95_rust_bridge = strip_comments(load("Vendor/Minimuxer/RustBridge/src/bridge_idevice.rs"))
    r95_yml = load("project.yml")
    r95_index = load("docs/qa/log-code-index.md")
    r95_tests = load("SealTests/Renewal/RemotePairingPortPolicyTests.swift")

    r95_service_types = [
        "_remotepairing._tcp",
        "_remotepairing-pairable-host._tcp",
        "_remotepairing-manual-pairing._tcp",
    ]
    r95_bonjour = section_or_empty(
        r95_yml, "NSBonjourServices:", "NSPhotoLibraryAddUsageDescription")
    check(all(("- " + st) in r95_bonjour for st in r95_service_types)
          and all(('"' + st + '"') in r95_policy for st in r95_service_types)
          and 'ofType: "_remotepairing._tcp"' in r95_discovery
          and all(st not in r95_discovery for st in r95_service_types[1:])
          and "RemotePairingPortPolicy.serviceTypes" not in r95_discovery,
          "R95①: `NSBonjourServices` 必须保留三个配对服务声明，"
          "已配对设备的端口重查只浏览 `_remotepairing._tcp`")

    check("static let reprobeFailureCodes: Set<String>" in r95_policy
          and '"SEAL-INSTALL-710"' in r95_policy
          and "hasPrefix" not in r95_policy
          and "reprobeFailureCodes.contains(failureCode)" in r95_policy,
          "R95②: 触发端口重查的失败码必须是**显式集合** ✗ —— "
          "写成 `hasPrefix(\"SEAL-INSTALL-71\")` 会把 `709`（安全握手未完成）"
          "也算成「端口不对」，每次失败白跑一轮 Bonjour 浏览 "
          "（AGENTS.md 第 3 节：错误码 → 动作必须用显式码集合）")

    r95_lines = r95_channel.split("\n")

    def r95_first_index(token, start=0):
        for r95_i in range(start, len(r95_lines)):
            if token in r95_lines[r95_i]:
                return r95_i
        return -1

    def r95_reset_follows(start, window=4):
        """`start` 之后 window 行内必须出现 reset（换端口要赶在重建连接之前）。

        只看「重查端口」**之后**的那一个 reset —— 文件里 `reset()` 方法内部也有一个
        `Minimuxer.reset()`（在 `reset()` 定义处，位置远早于安装重试循环），
        取「全文件第一次出现」会拿到它、把顺序判据判成红。
        """
        if start < 0:
            return False
        return any(("Minimuxer.reset()" in r95_lines[r95_j]
                    or "await reset()" in r95_lines[r95_j])
                   for r95_j in range(start + 1, min(start + 1 + window, len(r95_lines))))

    r95_start_reprobe = r95_first_index("await reprobeRemotePairingPortIfNeeded(")
    r95_install_reprobe = r95_first_index(
        'adoptDiscoveredRemotePairingPort(reason: "安装失败后")')
    # ⚠️ 只数**调用点**（带 `await`）—— 方法定义行也含 `adoptDiscoveredRemotePairingPort(reason:`，
    #    按裸串数会数成 3，把「两处都接线」判成红。
    check(r95_channel.count("await adoptDiscoveredRemotePairingPort(reason:") == 2
          and r95_start_reprobe >= 0 and r95_install_reprobe >= 0
          and r95_reset_follows(r95_start_reprobe)
          and r95_reset_follows(r95_install_reprobe),
          "R95③: 端口自愈必须在**两处**接线（诊断失败后 / 安装失败后），"
          "且换端口必须赶在 `reset()` **之前** ✗ —— 反过来（先 reset 再换端口）"
          "会让重建后的那一轮仍然撞旧端口，等于白跑一轮")

    check("Minimuxer.setRemotePairingPort(newPort)" in r95_channel
          and "Minimuxer.remotePairingPort" in r95_channel
          and 'code: "SEAL-VPN-004"' in r95_channel
          and "`SEAL-VPN-004`" in r95_index,
          "R95④: 采纳新端口必须走 `Minimuxer.setRemotePairingPort` 并留痕 ✗ —— "
          "只改本地变量、不同步给 Rust 侧 ⇒ 连接仍用旧端口；"
          "不留痕 ⇒ 「隧道明明通、就是连不上」在日志上看不出来")

    check("pub fn set_remote_pairing_port(port: u16)" in r95_rust
          and "state.port = port;" in r95_rust
          and "SocketAddrV4::new(Ipv4Addr::new(10, 7, 0, 1), port)" in r95_rust
          and "rust_bridge_idevice_set_remote_pairing_port" in r95_rust_bridge
          and "rust_bridge_idevice_set_remote_pairing_port" in r95_ffi_swift,
          "R95⑤: Rust 侧换端口必须写入状态、经 FFI 暴露、并让连接用动态端口 ✗ —— "
          "换端口不写入 ⇒ 连接仍连 49152；不暴露 FFI ⇒ Swift 侧改了没用；"
          "连接不用 `port` ⇒ 换了个寂寞")

    check("struct RemotePairingPortPolicyTests" in r95_tests
          and "func siblingCodesDoNotTriggerReprobe()" in r95_tests
          and "func deviceSemanticRejectionsDoNotTriggerReprobe()" in r95_tests
          and "func adoptsOnlyChangedPort()" in r95_tests,
          "R95⑥: 端口自愈判据必须有单测（含「相邻码 / 设备语义错误不触发」）✗ —— "
          "错法只在真机上表现为「隧道通、就是连不上」或「每次失败白跑一轮浏览」，"
          "不崩、不报错、编译也过")

    # ── R96：单应用续签必须接入**通道瞬时重试**（2026-09-27 真机）──────────────
    #
    # 现象：Seal 自替换后 3 秒自动续签自己，`SEAL-PROFILE-363`（设备端描述文件枚举
    #   不可用）开场，约 24 秒后以 `Minimuxer.MinimuxerError 1`（`NoConnection`）
    #   硬失败成 `SEAL-SIGN-500`（用户导出日志实证）。
    # 根因：**批量 / 后台**续签早就通过 `RenewalCoordinator` + `DeviceChannelTransientPolicy`
    #   对通道瞬时失败退避重试；而**单应用**路径（`AppsViewModel.startSigning`
    #   → `runSigning`）没有重试 ⇒ 同一个通道抖动，批量能自愈、单签整轮白做。
    # 判据：① 单签和批量共用可恢复错误分类与本轮执行条件；
    #   ② 重试前必须拆掉可能已死的会话（通道类 `reset()`；描述文件超时类交给污染闸门）；
    #   ③ 兜不住时必须给**带码、可引导**的 `SEAL-SIGN-504`（而不是笼统的 `SEAL-SIGN-500`），
    #      并登记码表 + 路由到 LocalDevVPN 页；
    #   ④ 判据必须是**纯函数**（`nonisolated`）且必须有单测。
    r96_vm = strip_comments(load("Seal/Features/Apps/AppsViewModel.swift"))
    r96_policy = strip_comments(load("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift"))
    r96_route = strip_comments(load("Seal/Features/Settings/InstallFailureSettingsRoute.swift"))
    r96_index = load("docs/qa/log-code-index.md")
    r96_tests = load("SealTests/Renewal/DeviceChannelTransientPolicyTests.swift")
    r96_retry = section_or_empty(
        load("Seal/Features/Apps/AppsViewModel.swift"),
        "    private func signWithChannelRetry(",
        "\n    private func latestStoredApp(for fallback: AppRecord) async -> AppRecord {"
    )
    r96_retry = strip_comments(r96_retry)

    check("static let singleAppMaxAttempts = 3" in r96_policy
          and "static func shouldRetry(afterAttempt attempt: Int, maxAttempts: Int, error: Error) -> Bool"
              in r96_policy
          and "DeviceChannelTransientPolicy.singleAppMaxAttempts" in r96_retry
          and "RenewalCoordinator.isRetryable(error)" in r96_retry
          and "SigningCoordinator.canContinueCurrentRound()" in r96_retry
          and "signWithChannelRetry(" in r96_vm,
          "R96①: 单签和批量共用可恢复错误分类与本轮执行条件，单次通道恢复保留探测预算")

    recovery_call = "try await signingCoordinator.recoverInstallChannel("
    check(recovery_call in r96_retry
          and r96_retry.find(recovery_call) < r96_retry.find("try await Task.sleep"),
          "R96②: 单应用续签先尝试共享通道恢复，恢复失败或上游网络中断时再退避")

    recovery = section_or_empty(r92_signing, "    func recoverInstallChannel(", "\n    func ensureChannelReadyForBatch(")
    profile_installer = load("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift")
    recovery_gate = section_or_empty(profile_installer, "    func recoverChannel(", "\n    func prewarmMisagentService(")
    check("DeviceChannelTransientPolicy.requiresChannelResetBeforeRetry(error)" in recovery
          and "channelRecoveryGeneration" in recovery
          and "HardTimeout.run" in recovery
          and "while isBusy" in recovery_gate
          and "await channel.reset()" in recovery_gate
          and "await channel.clearFailureCooldown()" in recovery_gate,
          "R96②b: 通道恢复必须合并并发请求，且在描述文件设备闸门内限时恢复")

    r96_classifier = strip_comments(load("Seal/Core/Import/FailureClassifier.swift"))
    check('code: "SEAL-SIGN-504"' in r96_classifier
          and "DeviceChannelTransientPolicy.isTransientChannelFailure(error)" in r96_classifier
          and "FailureClassifier.classify(error, operation: operation, origin: .signing)" in r96_vm
          and 'code: "SEAL-SIGN-503"' in r96_vm
          and "`SEAL-SIGN-504`" in r96_index
          and "`SEAL-SIGN-503`" in r96_index
          and '"SEAL-SIGN-504"' in r96_route
          and "LocalDevVPN" in r96_vm,
          "R96③: 通道失败必须归一成**带码、可引导**的 `SEAL-SIGN-504`（重试留痕 `-503`），"
          "并登记码表 + 路由到 LocalDevVPN 页 ✗ —— "
          "一律 `SEAL-SIGN-500`「签名流程遇到未预期错误」既没有下一步动作、"
          "也看不出这是通道问题（用户导出日志实证）；不登记码表 ⇒ 用户发来日志也判读不出")

    check(re.search(r"nonisolated\s+static\s+func\s+signingFailure\s*\(", r96_vm)
          and "struct DeviceChannelTransientPolicyTests" in r96_tests
          and "func singleAppRetryBudgetMatchesBatch()" in r96_tests
          and "func shouldRetryRespectsBudgetAndChannelJudgement()" in r96_tests
          and "func shouldRetryNeverRetriesCancellation()" in r96_tests
          and "func requiresChannelResetOnlyForChannelFailures()" in r96_tests
          and "func singleAppFailureClassificationRoutesChannelFailures()" in r96_tests,
          "R96④: 单签重试与失败归类的判据必须是**纯函数**（`nonisolated`，测试 target 可调）"
          "且必须有单测 ✗ —— 它的错法只在真机上表现为「本该重试却没有重试」或"
          "「通道失败被说成未预期错误」，不崩、不报错、日志里也看不出来")

    # R97: 批量、快捷指令与单项共用恢复。网络退避不应触碰设备通道。
    check("if isChannelFailure {" in r92_renewal
          and recovery_call in r92_renewal
          and "guard recoveredDevice == batchDeviceIdentifier" in r92_renewal,
          "R97①: 批量续签重试必须恢复同一台设备")
    check(recovery_call in r96_retry and recovery_call in r92_renewal,
          "R97②: 单签与批量的通道恢复必须走同一个函数")

    check('code: "SEAL-RENEW-503"' in r92_renewal
          and "`SEAL-RENEW-503`" in r92_index,
          "R97③: 批量重试必须留痕 `SEAL-RENEW-503` 并登记进 "
          "`docs/qa/log-code-index.md` ✗ —— 这条链路在后台跑、界面上什么都没有，"
          "没有它时「重试了没有 / 重试了几次」在日志上完全看不出来（正是本次难定位的原因）")

    # ── R98：安装失败的**取词**必须与终端判定同源（2026-09-28）────────────────────
    #
    # 现象：设备端确定性拒绝（`No space left` 等）被归类成泛化的 `SEAL-INSTALL-702`
    #   「安装失败」，而 `isTerminalInstallError` 明明认得它 ⇒ 两张表对**同一个**
    #   `ImportFailure` 看到不同文本。
    # 根因：`installationFailure` 用 `diagnostic` 取词，而 `diagnostic` 对 `ImportFailure`
    #   只会经 `NSError` 桥接拿到 `title`（如「安装失败」），原始设备错误其实在 `reason` 里。
    # 判据：两处**都**走 `errorDetail`（`ImportFailure` ⇒ `reason`、其余 ⇒ `diagnostic`）。
    r98_raw = load("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift")
    r98_failure = squash(strip_comments(section_or_empty(
        r98_raw,
        "    private static func installationFailure(_ error: Error) -> ImportFailure {",
        "\n    #endif"
    )))
    r98_error_detail = squash(strip_comments(section_or_empty(
        r98_raw,
        "    static func errorDetail(_ error: Error) -> String {",
        "\n    /// 确定性安装拒绝"
    )))
    check("let detail = errorDetail(error)" in r98_failure
          and "let detail = diagnostic(error)" not in r98_failure
          and "if let failure = error as? ImportFailure { return failure.reason }" in r98_error_detail,
          "R98①: `installationFailure` 必须与 `isTerminalInstallError` **同源取词**"
          "（`errorDetail`）✗ —— 用 `diagnostic` 时对 `ImportFailure` 只拿到 `title`，"
          "终端拒绝（`No space left` / `ApplicationVerificationFailed`）会被归入泛化 `702`，"
          "用户看到的是「安装失败」而不是「设备存储空间不足」这类**可操作**的原因")

    # ── R99：清理的 dump 目录枚举失败必须 fail closed、不得退化成空清单（2026-09-28）──
    #
    # 现象（AGENTS.md §4 明文）：列目录失败被 `(try? ...) ?? []` 退化成空清单 ⇒
    #   「设备上确实没有 profile」与「枚举失败」同形：清理静默不生效、profile 继续堆积，
    #   而日志里看不出任何原因。
    r99_raw = load("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift")
    r99_enumerate = squash(strip_comments(section_or_empty(
        r99_raw,
        "        let dumpURL = URL(fileURLWithPath: dump.path)",
        "        // ── 阶段 A：本地判定"
    )))
    check("try fileManager.contentsOfDirectory(" in r99_enumerate
          and "catch {" in r99_enumerate
          and 'summary.stage = "enumerate"' in r99_enumerate
          and "summary.firstError" in r99_enumerate
          and "(try? fileManager.contentsOfDirectory(" not in r99_enumerate,
          "R99①: dump 目录枚举失败必须**与「设备上确实没有 profile」区分开** ✗ —— "
          "退化成空清单（`(try? ...) ?? []`）⇒ 清理静默不生效、profile 继续在设备上堆积，"
          "而摘要里与「本来就没有」一模一样；fail closed 才是对的：拿不到清单就整轮不回收，"
          "并把真实原因置进 `stage` / `firstError` 供对账")

    # ── R100：日志**导出**也必须过脱敏（2026-09-28）───────────────────────────────
    #
    # 现象（AGENTS.md §4 明文）：`exportText()` = 镜像到 Documents 的 `Seal-log.txt`，
    #   升级前遗留的未脱敏 JSON 会被原样读进 `buffer` 后**原样导出**（公开仓库即泄露开发者账号）。
    r100_log = squash(strip_comments(load("Seal/Infrastructure/Diagnostics/SealLogStore.swift")))
    check("buffer.map(Self.redacted).reversed()" in r100_log
          and "buffer.reversed()" not in r100_log,
          "R100①: `exportText()`（= 镜像到 Documents 的 `Seal-log.txt`）也必须过脱敏 ✗ —— "
          "`append` 只保证**新写入**的那份已脱敏；升级前遗留的未脱敏 JSON 会被原样读进 "
          "`buffer`，导出时若直接交给格式化器就会把它们原样导出（公开仓库即泄露开发者账号）；"
          "`entries()` 早就做了这层重脱敏，导出必须与它同源")

    # ── R101：剩余天数必须**四舍五入**（刚签完显示 7 天，2026-09-28 用户反馈）────────
    #
    # 现象：免费账号 profile 恰好 7 天，刚签完读到的剩余是 6.99 天，旧实现
    #   `Int(interval / 86_400)` 向下取整 ⇒ 列表显示「6天」，用户以为签名只有 6 天。
    # 判据：两处（已安装列表 / 签名历史）**同源**四舍五入。
    #   ⚠️ 刻意不用 `ceil`：那会让「1天」只在恰好 24 小时那一瞬出现（25 小时 → 「2天」、
    #   23 小时 → 走「小时」分支），把一天的刻度抹掉。
    r101_app = strip_comments(load("Seal/Features/Apps/AppPresentation.swift"))
    r101_history = strip_comments(load("Seal/Core/SigningHistory/SigningHistoryRecord.swift"))
    check("Int((interval / 86_400).rounded())" in r101_app
          and "Int((interval / 86_400).rounded())" in r101_history
          and "Int(interval / 86_400)" not in r101_app
          and "Int(interval / 86_400)" not in r101_history
          and "func freshlySignedProfileShowsSevenDays()"
              in load("SealTests/Apps/AppPresentationTests.swift"),
          "R101①: 剩余天数必须**四舍五入**（已安装列表与签名历史同源），且有单测 ✗ —— "
          "向下取整 ⇒ 刚签完（6.99 天）显示「6天」，用户以为签名只有 6 天；"
          "两处不同源 ⇒ 同一个 App 在列表与历史里显示不同的天数")

    # ② 颜色必须与**显示的数字**同源：`days <= 3` 而不是「真实剩余时间 < 4 天」。
    #   后者会在剩余 3.5–4.0 天造出「显示 4 天却着橙色告警」的半天窗口 —— 自相矛盾的一行。
    check("let isUrgent = days <= 3" in r101_app
          and "interval < 4 * 86_400" not in r101_app
          and "func justUnderFourDaysShowsFourNeutralDays()"
              in load("SealTests/Apps/AppPresentationTests.swift"),
          "R101②: 剩余天数的**颜色**必须与**显示的数字**同源（`days <= 3`）✗ —— "
          "按真实剩余时间判会造出「显示 4 天却着橙色告警」的半天窗口（3.5–4.0 天），"
          "数字与颜色自相矛盾；这一条与「数字取整」是两件事，各自要有单测钉住")

    # ── R118：ARMv8.1 LSE 指令集基线（2026-10-08 A10 秒退事故）─────────────────
    #   事故：iPad 第 7 代（A10，iPadOS 18.7.10）「登录 Apple ID → 点添加 → 秒退」，
    #     `EXC_BAD_INSTRUCTION / Illegal instruction: 4`，出错指令 `casal x9, x22, [x10]`，
    #     例外子码 `0xC8E9FD56` 与该指令字**逐位一致**。
    #   根因：A10 是 Apple **唯一**对外标示 ARMv8.1-A、实测**未实现 LSE** 的芯片；
    #     而上游 Unicorn 预编译件按 iOS 26 部署目标编译 ⇒ clang 选 `apple-a12`（带 FEAT_LSE）
    #     ⇒ 执行到 `_cpu_exec_aarch64` 的 `casal` 就是 SIGILL。**不是设备太老**。
    #   下面四条钉住整条修复链，缺任何一环都会被悄悄回退（这一条比崩溃本身更重要：
    #   回退之后本地/模拟器上**完全看不出问题**，只有 A10/A10X 真机会秒退）。
    r118_fast = load(".github/workflows/ios-fast.yml")
    r118_release = load(".github/workflows/ios-release.yml")
    r118_ios = load(".github/workflows/ios.yml")
    r118_recipe = load("Scripts/ensure-unicorn.sh")
    # ⚠️ 必须先去注释再判「不得出现远程包」：本文件注释里**故意**写了事故经过
    # （含 `2.1.4-multiarch` 字样），不 strip 会自己把自己判红（见 PITFALLS 第 6 条）。
    r118_package = strip_comments(load("Vendor/AnisetteKit/Package.swift"))
    r118_step = "Ensure Unicorn matches vendored xcframework (no ARMv8.1 LSE)"
    r118_run = "bash Scripts/ensure-unicorn.sh"

    check(r118_step in r118_fast and r118_run in r118_fast
          and r118_step in r118_release and r118_run in r118_release,
          "R118①: 两条出包通路（`ios-fast.yml` / `ios-release.yml`）都必须跑 "
          "`ensure-unicorn.sh` ✗ —— 漏跑则仓库内 vendored 的 `Unicorn.xcframework` "
          "无人校验，缺件时 SPM 直接失败、被替换成带 LSE 的件时**毫无提示** ⇒ "
          "A10/A10X（iPad 第 6/7 代）继续在 `_cpu_exec_aarch64` 的 `casal` 上秒退")

    # `ios.yml` 有两个 job 都依赖该 xcframework，所以按 job 切片各查一次，
    # 而不是只查「整个文件里出现过」——后者在一个 job 被删掉步骤时仍会假通过。
    r118_bp = section_or_empty(r118_ios, "\n  build-package:", "\n  swift-regression:")
    r118_sr = section_or_empty(r118_ios, "\n  swift-regression:", "\n  signer-tests:")
    check(r118_step in r118_bp and r118_run in r118_bp
          and r118_step in r118_sr and r118_run in r118_sr,
          "R118②: `ios.yml` 的 **build-package 与 swift-regression 两个 job 都要**跑 "
          "`ensure-unicorn.sh` ✗ —— 两者都在 Apple Silicon 上解析 `Vendor/AnisetteKit`，"
          "缺件即 SPM 失败；且 swift-regression 要跑 iOS 模拟器，"
          "而该 xcframework 只出 arm64 切片（Intel 宿主跑不了）")

    check('path: "Unicorn.xcframework"' in r118_package
          and "2.1.4-multiarch" not in r118_package
          and "4f61907db6aafc56fb3e336b524d742342312f498bb40739f1da55fb4a24614a"
              not in r118_package,
          "R118③: `Vendor/AnisetteKit/Package.swift` 的 Unicorn 必须指向**仓库内 vendored** 的 "
          "`Unicorn.xcframework`（本地 path），不得回退到上游远程二进制包 ✗ —— "
          "上游 `2.1.4-multiarch` 与 `2.1.4-xcf-a53ddc9` **两个官方包都含 93 条 LSE**，"
          "换版本解决不了；把 checksum 写死在 `Package.swift` 会让人误以为「已经钉住了」")

    r118_recipe_squashed = squash(r118_recipe)
    check('UNICORN_TARGET_CPU="${UNICORN_TARGET_CPU:-apple-a10}"' in r118_recipe
          and 'cflags="-mcpu=$target_cpu"' in r118_recipe
          and 'build_slice ios-arm64 iphoneos arm64 "$UNICORN_TARGET_CPU"' in r118_recipe_squashed
          and 'build_slice ios-arm64-simulator iphonesimulator arm64 "$UNICORN_TARGET_CPU"' in r118_recipe_squashed
          and "--max-ios-version \"$IPHONEOS_DEPLOYMENT_TARGET\"" in r118_recipe
          and r118_recipe.rfind('--max-ios-version "$IPHONEOS_DEPLOYMENT_TARGET"')
              < r118_recipe.find('printf \'%s\\n\' "$current" > "$FINGERPRINT_FILE"'),
          "R118④: `Scripts/ensure-unicorn.sh` 必须把目标 CPU 钉成 `apple-a10`（`-mcpu=`）"
          "**并在写指纹前**量产物的 LSE 与 minOS ✗ —— 只声明 "
          "`CMAKE_OSX_DEPLOYMENT_TARGET` 不够，必须验**产物机器码**；"
          "否则「声明了 17.4、却编出带 LSE 的库」这类事故会原样重演")

    # ── R149：2026-12-17 微信/QQ 液态玻璃（指定名单定死）──
    # 范围只认微信/QQ（含 Seal 签多开）：名单、版本门槛、长按入口、
    # URL scheme 探测声明、错误码与 GPL 署名缺一不可，防悄悄扩围或漏登记。
    r149_policy = strip_comments(load("Seal/Features/Glass/SealGlassPolicy.swift"))
    r149_service = strip_comments(load("Seal/Features/Glass/SealGlassService.swift"))
    r149_apps = strip_comments(load("Seal/Features/Apps/AppsRootView.swift"))
    r149_project = load("project.yml")
    r149_catalog = load("docs/error-catalog/glass.json")
    check('case .weChat: "com.tencent.xin"' in r149_policy
          and 'case .qq: "com.tencent.mqq"' in r149_policy
          and 'case .weChat: "8.0.81"' in r149_policy
          and 'case .qq: "9.3.95"' in r149_policy
          and "static let minimumSystemMajorVersion = 27" in r149_policy
          and "SealGlassCore.isProcessRunning(target.kind.processName)" in r149_service,
          "R149①: 液态玻璃指定名单必须写死微信/QQ、版本门槛 8.0.81/9.3.95/iOS 27，"
          "且写入前必须按进程名拦运行中目标 ✗ —— 扩围到其他应用或漏拦运行中都会写坏目标数据")
    check("Button(glassMenuTitle(for: glassTarget))" in r149_apps
          and "SealGlassPolicy.target(forRecord: app)" in r149_apps
          and "glassAppStoreRow(target)" in r149_apps
          and "LSApplicationQueriesSchemes" in r149_project
          and "- weixin" in r149_project
          and "- mqq" in r149_project,
          "R149②: 已安装列表必须有微信/QQ 长按液态玻璃入口与 App Store 版行，"
          "且 project.yml 必须声明 weixin/mqq 探测 scheme ✗ —— 缺声明 canOpenURL 恒假、"
          "App Store 版行永远不出现")
    check(all(f'"code": "SEAL-GLASS-00{index}"' in r149_catalog for index in range(1, 9))
          and all(f'"SEAL-GLASS-00{index}"' in r149_policy for index in range(1, 9))
          and "huami1314/WCLab" in load("Seal/Features/Settings/OpenSourceLicensesView.swift")
          and "lostfnm/hotd0g" in load("Seal/Features/Settings/OpenSourceLicensesView.swift")
          and "VincentGan260/GlassForSlabs" in load("Seal/Resources/ThirdPartyNotices.txt"),
          "R149③: SEAL-GLASS-001~008 必须在判据层与错误目录双登记，"
          "且 WCLab/hotd0g/GlassForSlabs GPL 署名必须齐全 ✗ —— 漏登记错误码会让"
          "弹窗无据可查，漏署名违反 GPL")

    handoff_failures = HANDOFF_GUARD["violations"](load)
    checks += 6
    failures.extend(handoff_failures)
    return checks, failures

def main():
    if (ROOT / "docs/box/TEST_IPA_BUILD").exists():
        print("SKIP: test IPA build marker present, guard checks skipped for fast packaging.")
        return 0
    # 基准内容缓存：见下面变异循环处的说明。整轮里源文件不会变，只有被替换的那个
    # 走闭包里的 `changed`，所以这个缓存不会让变异检查读到陈旧文本。
    base_cache = {}

    def base_read(path):
        if path not in base_cache:
            base_cache[path] = read(path)
        return base_cache[path]

    count, failures = violations(base_read)
    # Mutation checks prove the key deletion guards actually reject their old patterns.
    mutations = [
        ("Vendor/Minimuxer/RustBridge/src/idevice_support/install.rs",
         "    let candidates = install_candidates(bundle_id, file_name);",
         "    let _ = inst_client.uninstall(bundle_id, None).await;\n    let candidates = install_candidates(bundle_id, file_name);",
         "R01:"),
        ("Seal/Core/Signing/SigningCoordinator.swift", "        var updated = app\n",
         "        var updated = app\n        // InstalledAppDeviceVerifier.isInstalled\n", "R02:"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            try await persistRevokedSigningMaterial(updatedSecret, [candidate.serialNumber])\n            // 加入 dismissal",
         "            // revoked state persistence removed\n            // 加入 dismissal", "R03:"),
        (".github/workflows/ios.yml",
         "if: github.event_name == 'workflow_dispatch' && inputs.publish_release == true",
         "if: github.event_name == 'push' || (github.event_name == 'workflow_dispatch' && inputs.publish_release == true)",
         "ios.yml: publish must remain manually gated; push runs CI only"),
        (".github/workflows/ios.yml",
         "needs: [build-package, signer-tests, swift-regression]",
         "needs: [build-package, signer-tests]",
         "ios.yml: publish must wait"),
        (".github/workflows/ios.yml",
         "run: bash Scripts/ensure-rustbridge.sh",
         "run: echo skipped",
         "ios.yml: build-package must run ensure-rustbridge"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "return try await HardTimeout.run(seconds: TimeInterval(seconds), operation)",
         "return try await withThrowingTaskGroup(of: T.self) { group in try await group.next()! }",
         "R04: withAppleTimeout must use HardTimeout"),
        ("Seal/Infrastructure/Signing/ApplePortalInventoryService.swift",
         "callback.resume(returning: LegacyBox(teams))",
         "continuation.resume(returning: LegacyBox(teams))",
         "R04: Portal callbacks must go through ContinuationBox"),
        ("Seal/Infrastructure/Signing/ApplePortalInventoryService.swift",
         "let callback = ContinuationBox(continuation)",
         "let callback = (continuation)",
         "R04: every continuation in"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "guard Self.isTimeoutError(error) else { throw error }",
         "guard false else { throw error }",
         "R04: certificate creation timeout"),
        ("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift",
         "redacted = redactPEMBlocks(in: redacted)",
         "",
         "Log: PEM private key blocks"),
        ("Seal/Core/Renewal/RefreshPlanner.swift",
         "                        requiresActionReason: Self.reason(for: resolution, app: app)",
         "                        requiresActionReason: nil",
         "G: apps without an account must enter the queue"),
        ("Seal/Infrastructure/Renewal/RefreshQueueStore.swift",
         "items[index].state = .unknown",
         "items[index].state = .completed",
         "G: launch recovery must downgrade"),
        ("Seal/Core/Signing/PreInstallValidation.swift",
         "guard target.profileExpirationDate > now else",
         "guard true else",
         "F: pre-install validation must check every target"),
        ("Seal/Core/Signing/PreInstallValidation.swift",
         "Set(target.certificateSerialNumbers.map(",
         "Set(target.certificateSerialNumbers",
         "F: certificate serial comparison"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "if case .rejected = PreInstallValidation.validate(",
         "if false {",
         "F: both install entries"),
        ("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
         'recovery: "请在「我的」中重新同步证书状态后重试"',
         'recovery: "在「我的」页面撤销一个旧签名证书后重试"',
         "Copy: recovery must not instruct manual certificate revocation"),
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "guard gate.shouldAbort(token) == false else",
         "guard true else",
         "C: the sweep must re-check the lease"),
        ("Seal/Infrastructure/Storage/AppFileStore.swift",
         "liveTransactionIDs.contains(transactionID)",
         "false",
         "C: in-flight import transaction directories"),
        ("Seal/Infrastructure/Storage/AppFileStore.swift",
         "now.timeIntervalSince(modifiedAt) < minimumAge",
         "false",
         "C: freshly created directories need a grace period"),
        ("Seal/Features/Apps/AppsViewModel.swift",
         "let iconsAccepted = await MainActor.run {\n"
         "                    guard self.loadGeneration == generation else { return false }",
         "let iconsAccepted = await MainActor.run {\n"
         "                    guard true else { return false }",
         "C: background state writes must check the load generation atomically"),
        ("Seal/Features/Apps/AppsRootView.swift",
         "let initialListLoadTask = Task {\n"
         "                        await viewModel.load(force: true)\n"
         "                    }",
         "let initialListLoadTask = Task { }",
         "C: show local records first, then recover"),
        ("Seal/Core/Renewal/SelfAppMetadata.swift",
         "let profileDetails = (try? Data(contentsOf: profileURL, options: .mappedIfSafe))\n"
         "                .flatMap { try? ProvisioningProfileReader().details(from: $0) }",
         "let profileDetails = (try? Data(contentsOf: profileURL, options: .mappedIfSafe))\n"
         "                .flatMap { try? ProvisioningProfileReader().summary(from: $0) }",
         "D: the running bundle must expose its provisioning profile identity"),
        ("Seal/Core/Renewal/SelfAppRegistrar.swift",
         "// 后者是 R07：同版本续签会换掉 profile 但版本号不变，只比版本就会漏掉结算。\n            try await reconcileSealRecordFromRunningBundleIfNeeded(",
         "// 后者是 R07\n            try await cleanupDuplicateSealRecords(",
         "D: the same-version branch must reconcile"),
        ("Seal/Core/Renewal/SelfAppRegistrar.swift",
         "if let uuid = metadata.provisioningProfileUUID,",
         "if let uuid = existing.provisioningProfileUUID,",
         "D: settlement must compare profile identity and expiry"),
        ("Seal/Features/Apps/AppsViewModel.swift",
         "let result = PendingBatchResultPayload.restoredResult(from: payload)",
         "let result = BatchRefreshResult(total: 0, succeeded: 0, failed: 0, needsAction: 0, awaitingConfirmation: 0)",
         "G: the restored BatchRefreshResult must come from the shared payload summary"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "app.pendingSignedSnapshot = PendingSignedSnapshot(",
         "app.pendingSignedSnapshot = nil //",
         "E: top-level profile fields must not advance"),
        ("Seal/Core/Signing/SignedArtifactSnapshot.swift",
         "return isSeal ? .installed : .awaitingVerification",
         "return .installed",
         "E: signed artifact and installed snapshot must be separated"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            SignedArtifactSnapshot.advanceInstalled(\n"
         "                of: &updated,\n",
         "            // SignedArtifactSnapshot.advanceInstalled(\n"
         "                of: &updated,\n",
         "E: the install-verified path must advance the snapshot"),
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "if Self.isTimeoutInstallError(error) {",
         "if false {",
         "B: the single install retry loop must treat timeout as terminal"),
        # 去掉「被闸门拒绝 = 终态」：重试会 reset 掉可能仍在跑的安装连接，
        # 把第一笔安装彻底弄坏（比不重试更糟）。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if Self.isSelfReplacementBusyError(error) {\n                    throw error\n                }\n",
         "",
         "B: both retry paths must treat a refused self-replacement as terminal"),
        ("Vendor/Minimuxer/RustBridge/src/idevice_support/rsd.rs",
         "ensure_cached_rsd_connection().await?;",
         "create_rppairing_rsd_connection().await?;",
         "B: RSD creation must happen in exactly one place"),
        ("Seal/Infrastructure/UpdateChecker.swift",
         "guard candidates.count == 1 else { return nil }",
         "guard candidates.isEmpty == false else { return nil }",
         "Update: an ambiguous set of IPA assets"),
        ("Seal/Infrastructure/UpdateChecker.swift",
         "Version.compareIfValid(advertised, ipaVersion) == .orderedSame",
         "true",
         "Update: the installed IPA version must be cross-checked"),
        ("Seal/Core/Notifications/NotificationPreferences.swift",
         "return stored > 0 ? stored : Self.fixedLeadHours",
         "return Self.fixedLeadHours",
         "Notify: lead time must read what was written"),
        ("Seal/Infrastructure/Storage/AppFileStore.swift",
         "candidate.resolvingSymlinksInPath().standardizedFileURL.path",
         "candidate.standardizedFileURL.path",
         "Storage: descendant checks must resolve symlinks"),
        ("Seal/Core/Signing/CertificateRevocationImpact.swift",
         "return app.signingTargets.contains { signingTarget in",
         "return false // extension association removed",
         "Certificates: association lookup must include extension targets"),
        ("Seal/Features/Settings/SigningCertificateSettingsView.swift",
         "        let localCertificateApps = CertificateRevocationImpact.installedAppsAssociated(\n"
         "            serialNumber: effectiveSerial,\n"
         "            apps: relatedApps,\n"
         "            installedBundleIdentifiers: locallyInstalledBundleIdentifiers\n"
         "        )",
         "        let localCertificateApps = CertificateRevocationImpact.installedAppsAssociatedUnused(\n"
         "            serialNumber: effectiveSerial,\n"
         "            apps: relatedApps,\n"
         "            installedBundleIdentifiers: locallyInstalledBundleIdentifiers\n"
         "        )",
         "Certificates: UI must show full identity and associated apps"),
        ("Seal/Core/Signing/CertificateRevocationImpact.swift",
         "    static func installedAppsAssociated(\n"
         "        serialNumber: String,\n"
         "        apps: [AppRecord],\n"
         "        installedBundleIdentifiers: Set<String>\n"
         "    ) -> [AppRecord] {\n"
         "        associatedApps(serialNumber: serialNumber, apps: apps)",
         "    static func installedAppsAssociated(\n"
         "        serialNumber: String,\n"
         "        apps: [AppRecord],\n"
         "        installedBundleIdentifiers: Set<String>\n"
         "    ) -> [AppRecord] {\n"
         "        apps.filter { _ in false }",
         "Certificates: the installed-app list must reuse the association rule"),
        # 2026-09-19：改成「先创建、撞 3022 才撤销」后，变异锚点移到 **3022 兜底**上 ✓
        #（关掉它 ⇒ 账号满时不再轮换 ⇒ 断言必须红 ✓）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '} catch let failure as ImportFailure where failure.code == "SEAL-CERT-204b" {',
         "} catch let failure as ImportFailure where false {",
         "Certificates: unusable/stale bindings must rotate after exact 3022 (create first, revoke only on 3022)"),
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "let expirationDate = portalPresence == .invalid",
         "let expirationDate = false",
         "Certificates: revoked remote certificates must not show stale local expiry"),
        ("Seal/Features/Settings/SigningCertificateSettingsView.swift",
         "CertificateRevocationImpact.isLocalCertificate(",
         "true // ",
         "Copy: manual revoke must exclude the local in-use certificate"),
        ("Seal/Core/Accounts/AccountSecret.swift",
         "certificateP12BySerial[oldKey] = oldP12",
         "certificateP12BySerial.removeValue(forKey: oldKey)",
         "Certificates: creating a new certificate must not discard older local P12 material"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "for remote in certificates {\n            guard let local = SigningCertificateMaterialPolicy.availableCertificate(secret: secret, serialNumber: remote.serialNumber),\n                  Self.certificateReusable(local) else { continue }",
         "if false {",
         "Certificates: signing must reuse any stored P12 whose remote certificate is still active"),
        (".github/workflows/ios.yml",
         "uses: actions/cache@caa296126883cff596d87d8935842f9db880ef25 # v5",
         "uses: actions/cache@v5",
         "Supply chain: GitHub Actions must be pinned"),
        ("Seal/Core/Signing/CertificateCleanupPolicy.swift",
         "if normalizedLocalUsable.contains(serial)",
         "if localUsableSerials.contains(serial) // ",
         "Cleanup: keyful check must use normalized serial set"),
        ("Seal/Infrastructure/Installation/DeviceProfileInspector.swift",
         "return parsed > 0 ? serials : nil",
         "return serials",
         "Cleanup: unparseable dump"),
        ("Seal/Infrastructure/Installation/DeviceProfileInspector.swift",
         "        let outcome = await DeviceProfileNativeCall.perform(\n"
         "            operationCoordinator: operationCoordinator,\n"
         "            seconds: BlockingCall.queryTimeoutSeconds,\n"
         "            waitForAvailability: waitForAvailability\n"
         "        ) {\n"
         "            return try Self.readReferencedCertificateSerials(in: workingDir)",
         "        let outcome = await BlockingCall.bounded(\n"
         "            seconds: BlockingCall.queryTimeoutSeconds\n"
         "        ) {\n"
         "            return try Self.readReferencedCertificateSerials(in: workingDir)",
         "Cleanup: device profile reference scan must use the shared bounded native-call gate"),
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "cancelsWorkOnTimeout: false",
         "cancelsWorkOnTimeout: true",
         "Cleanup: shared device native-call gate must retain its lease until non-cancellable FFI returns"),
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "let targets = freshPlan.revocable.filter {",
         "let targets = plan.revocable.filter {",
         "Cleanup: revoke must re-verify"),
        ("Seal/Infrastructure/Signing/ApplePortalInventoryService.swift",
         "hasLocalPrivateKey: localP12SerialNumbers.contains(",
         "hasLocalPrivateKey: false // ",
         "Cleanup: hasLocalPrivateKey"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "let deviceReferenced = await DeviceProfileInspector.referencedCertificateSerials(\n"
         "            using: operationCoordinator,\n"
         "            waitForAvailability: true\n"
         "        )",
         "let deviceReferenced: Set<String>? = nil // ",
         "Auto-cleanup: must consult device profile inspector"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                    selectedCertificateSerialNumber: nil,\n                    persistSigningMaterial:",
         "                    selectedCertificateSerialNumber: effectiveCertificateSerialNumber,\n                    persistSigningMaterial:",
         "Auto-cleanup: retry must drop the revoked binding"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "if case .blockedByInUseKeylessCerts(let appNames, let deviceOnlyCount) = cleanupOutcome {",
         "if false { // blocked in-use keyless certs no longer surface 204e ",
         "204e must surface when keyless certificates are still in use"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "try await certificateRecoveryJournal.record(",
         "try await certificateRecoveryJournal.write(",
         "Sacrifice: persisted revocations must resume affected-app recovery after retry installation"),
    ]
    mutations += [
        ("Seal/Infrastructure/Pairing/PairingStore.swift",
         '"HostCertificate", "HostPrivateKey", "RootCertificate", "RootPrivateKey"',
         '"HostCertificate", "RootCertificate"',
         "R62①:"),
        ("Vendor/Minimuxer/Sources/Muxer.swift",
         "                retargetUsbmuxdAddr()\n                Thread.detachNewThread { listenLoop(generation: startGeneration) }",
         "                Thread.detachNewThread { listenLoop(generation: startGeneration) }",
         "R62②:"),
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "    case .lockdown:\n        try Minimuxer.yeetAppAfc(bundleId: bundleID, ipaBytes: ipaData)\n        progress(1.0)\n        try Minimuxer.installIpa(bundleId: bundleID)",
         "    case .lockdown:\n        try Minimuxer.stageAndInstall(bundleId: bundleID, ipaBytes: ipaData, progress: progress)",
         "R62③:"),
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "        let wasRemotePairing = Muxer.isrppairing\n        Muxer.reset()",
         "        Muxer.reset()\n        let wasRemotePairing = Muxer.isrppairing",
         "R63:"),
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "        if wasRemotePairing {",
         "        if Muxer.isrppairing {",
         "R63:"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "CertificateRequestFailurePolicy.requestFailure", "LegacyCertificateFailure.requestFailure",
         "both certificate creation paths must use the shared error policy"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "selfReplacement.prepare(", "selfReplacement.skippedPrepare(",
         "a self replacement transaction must persist"),
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "preservingSigningMaterial(from:", "discardingSigningMaterial(from:",
         "reauthentication must retain historical P12 material"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "    await AppleRequestThrottle.shared.wait()\n", "",
         "R05: every Apple request must pass through the throttle"),
        # ⚠️ 2026-09-18 更新到新形状：判据已挪进 `let retryable = …`，
        # 旧的 `guard Self.isSessionExpiredError(error) else` 锚点已不存在。
        # 改成「用裸错误码替代共用判据」——同样能证明断言会红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                let retryable = Self.isSessionExpiredError(error)\n"
         "                    || (retriesOnTimeout && Self.isTimeoutError(error))",
         "                let retryable = (error as NSError).code == 1100\n"
         "                    || (retriesOnTimeout && Self.isTimeoutError(error))",
         "R05: 1100 must back off and retry"),
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if presentsSheet { await self.installChannel?.clearFailureCooldown() }\n            await self.runBatchRefresh(appIDs: appIDs, activityID: activityID)",
         "            guard await self.refreshSigningChannel() else { return }\n            await self.runBatchRefresh(appIDs: appIDs, activityID: activityID)",
         "R06: batch renewal must not block"),
        ("Seal/Core/Installation/InstallChannel.swift",
         "    func clearFailureCooldown() async\n",
         "",
         "R06: clearFailureCooldown must be a protocol requirement"),
        ("Seal/Features/Apps/SigningProgressView.swift",
         "        UIControl().sendAction(selector, to: app, for: nil)\n    }",
         "        return UIControl().sendAction(selector, to: app, for: nil)\n    }",
         "R07: UIControl.sendAction returns Void"),
        ("Seal/Infrastructure/Installation/SignedArtifactProfileReader.swift",
         "for entry in archive where isInstalledAppProvision(entry.path) {",
         "for entry in archive where isMainProvision(entry.path) {",
         "R08: cleanup must know every installed profile"),
        ("Seal/Infrastructure/Installation/SignedArtifactProfileReader.swift",
         'return container.hasSuffix(".app") || container.hasSuffix(".appex")',
         'return container.hasSuffix(".app")',
         "R08: extensions are .appex"),
        # 把 keep-map 命中改成「恒真 + keeping 为空」⇒ 每个 profile 的 UUID 都 ≠ ""，
        # 于是**全部**被当成旧份删掉，包括正在用的那一份（App 立刻起不来）。
        # 2026-09-17 重构成两段式后锚点跟着改：原来那行 `guard let keepingUUID = ...` 已不存在。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "            if let keepingUUID = keepingByBundleID[loweredBundleID] {",
         "            let keepingUUID = keepingByBundleID[loweredBundleID] ?? \"\"\n            if true {",
         "R08: a profile may only be deleted after its managed bundle-id lookup succeeded"),
        # 把 dump 重试次数改回 1：撞上瞬时 NoDevice 就整轮白丢 —— 原样重演 2026-09-16 真机
        # 的 `扫描 0，匹配 0，删除 0，中断于 dump`，而 profile 在此期间继续累积。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "    private static let dumpAttemptLimit = 3",
         "    private static let dumpAttemptLimit = 1",
         "R08: a transient NoDevice must not throw away the whole cleanup round"),
        # 重试前不重置 provider：三条重试全走同一条已经断开的 RSD 连接，等于没重试
        #（循环还在、次数还在，约束已经失效）。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "                Minimuxer.invalidateRemotePairingConnection()\n"
         "                try? await Task.sleep(nanoseconds: dumpRetryDelayNanoseconds)",
         "                try? await Task.sleep(nanoseconds: dumpRetryDelayNanoseconds)",
         "R08: retrying the dump must invalidate the cached RSD connection before retrying"),
        # 绕过带重试的包装、直接调 FFI：重试形同虚设，函数与单测都还在。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "dump = try await dumpProfiles(\n"
         "                docsPath: workingDir.path,\n",
         "dump = (path: try Provision.dumpProfiles(docsPath: workingDir.path), attempts: 1)",
         "R08: the sweep must go through the retrying dump wrapper"),
        # `.skipped` 退回「只有一句 break」：用户看到 profile 一直在堆，
        # 却查不出「这一轮到底跑没跑」—— 真机排查直接断线。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            try? await logStore?.append(\n"
         "                category: .system,\n"
         '                message: "维护作业本轮跳过：有前台操作正在进行（下次启动或空闲时再试）",\n'
         '                code: "SEAL-STORAGE-009"\n'
         "            )\n"
         "        case .completed",
         "            break\n"
         "        case .completed",
         "R08: every non-.completed maintenance outcome must leave a trace"),
        # `.failed` 退回「只弹窗不写日志」：用户划掉弹窗后日志里什么都没留下，
        # 事后完全查不出是哪一步失败。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            try? await logStore?.append(\n"
         "                category: .system,\n"
         "                level: .warning,\n"
         '                message: "维护作业失败：\\(failure.title)（\\(failure.code)）",\n'
         '                code: "SEAL-STORAGE-010"\n'
         "            )\n"
         "            alertFailure = failure",
         "            alertFailure = failure",
         "R08: every non-.completed maintenance outcome must leave a trace"),
        # 自替换结算清理退回「只写事务审计、不写日志」：排障时拿到的日志里永远看不到
        # Seal 自己的旧 profile 有没有被回收，16 份堆积看起来像清理逻辑根本不存在。
        ("Seal/Core/Renewal/SelfAppRegistrar.swift",
         "            try? await logStore?.append(\n"
         "                category: .installation,\n"
         '                message: "自替换结算清理：\\(cleanup.logMessage)",\n'
         '                code: "SEAL-PROFILE-322"\n'
         "            )\n"
         "            try await selfReplacement.finishCleanup(cleanup)",
         "            try await selfReplacement.finishCleanup(cleanup)",
         "R08: the self-replacement cleanup must log before closing the transaction"),
        # 把单测里的关键判定改宽（`hasPrefix("自")` 什么都通过）：
        # 「单测文件里有这几行」这类断言必须真的会红，否则测试被改宽后守卫照样绿。
        ("SealTests/Renewal/SelfAppPendingHandoffTests.swift",
         '$0.message.hasPrefix("自替换结算清理：")',
         '$0.message.hasPrefix("自")',
         "R08: the self-replacement cleanup log needs a real unit test"),
        # 把重试次数的单测改回「只试一次」：断言「单测覆盖了重试」的那条必须真的会红。
        ("SealTests/Installation/DeviceProfileCleanerTests.swift",
         "dumpAttempts: 3",
         "dumpAttempts: 1",
         "R08: the retry count must stay covered by a real unit test"),
        # 导出时不透传构建标识：表头还在，但「这份日志来自哪个构建」重新变成靠猜 ——
        # 正是 2026-09-17 那轮白跑的成因。
        ("Seal/Infrastructure/Diagnostics/SealLogStore.swift",
         "            notice: notice,\n"
         "            buildLabel: SealLogTextFormatter.currentBuildLabel\n"
         "        )",
         "            notice: notice\n"
         "        )",
         "R08: the store must pass the build label through"),
        # 表头不再渲染构建号（字段还在、属性还在，只是没进文本）。
        ("Seal/Core/Diagnostics/SealLogEntry.swift",
         '"构建 \\(buildLabel)',
         '"构建"',
         "R08: the build label must actually be rendered into the export header"),
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "guard let uuid = record.provisioningProfileUUID,",
         "let uuid = record.provisioningProfileUUID ?? \"\",",
         "R08: records without a profile UUID must be skipped"),
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "guard record.signedArtifactStatus == .installed else { continue }",
         "guard true else { continue }",
         "R08: extension profile ids are optimistic"),
        # ── R11: 旧 Team 变体回收的安全边界 ──────────────────────────────────
        # 把「查询失败」当成「没装」：这是最危险的一条 —— 隧道抖动时**所有**候选
        # 都被读成「没装」，于是删掉正在用的 profile，对应 App 立刻无法启动。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "            return .abortPass\n        case .installed:",
         "            return .notInstalled\n        case .installed:",
         "R11: a failed probe must abort the pass"),
        # 去掉阳性对照：`.reclaim` 变成只要「答未安装」就给，
        # 而「答未安装」恰恰是通道不可信时最容易出现的答案。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "return positiveControlPassed ? .reclaim : .abortPass",
         "return .reclaim",
         "R11: .reclaim must require a passed positive control"),
        # 用 `lookupApp` 替掉会抛错的 `isAppInstalled`：把「没装」与「查询失败」
        # 折叠成同一个 `nil`，正是上面那条灾难的入口。
        # ⚠️ 缩进跟着实现走：`probeInstalled` 现在把它包在 `BlockingCall.bounded` 的闭包里（12 空格）。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "            try Minimuxer.isAppInstalled(bundleId: bundleID)",
         "            Minimuxer.lookupApp(bundleId: bundleID) != nil",
         "R11: the reclaim path must use the throwing isAppInstalled"),
        # 让阳性对照永远通过：对照形同虚设，通道不可信时照样全删。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "let positiveControlPassed = firstControlProbe.probe == .installed",
         "let positiveControlPassed = true",
         "R11: the positive control must be an actual probe of a definitely-installed app"),
        # 中止改成「只记原因、继续往下删」：后面的候选（以及已经问过的那几条）
        # 继续被一条已经不可信的通道判定并删除 —— 但代码看起来仍然「有中止逻辑」，
        # 是最容易漏掉的一种退化。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "        guard reclaimAbortReason == nil else {\n"
         "            summary.reclaimAborted = reclaimAbortReason\n"
         "            return summary\n"
         "        }",
         "        if reclaimAbortReason != nil {\n"
         "            summary.reclaimAborted = reclaimAbortReason\n"
         "        }",
         "R11: .abortPass must record why and stop the whole pass"),
        # 中止不落日志：`回收 0` 会被读成「形态没匹配上」，而实际是通道不可信 ——
        # 两者的后续动作完全不同（前者要查判据，后者要查设备连接）。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "        if let reclaimAborted {\n",
         "        if false, let reclaimAborted {\n",
         "R11: an aborted reclaim must be visible"),
        # 把 keep-map 命中判断退回「精确查表」：key 大小写不一致时会把「正在用的那个」
        # 判成可回收 ⇒ 删掉活着的 profile。（2026-09-17 真的这样挂过一次 CI。）
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "guard keepingByBundleID.keys.contains(where: { normalized($0) == lowered }) == false else {",
         "guard keepingByBundleID[lowered] == nil else {",
         "R11: the keep-map membership test must be case-insensitive"),
        # 删掉宽松受保护集合那一句：扩展 ID 重新变成候选，而设备端核验对扩展恒答「没装」
        # ⇒ 已装 App 的扩展 profile 被删（2026-09-17 真机事故）。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "guard protectedBundleIDs.contains(where: { normalized($0) == lowered }) == false else {",
         "guard true else {",
         "R11: the candidate rule needs a separate protected set"),
        # 给宽松集合加回 `.installed` 门槛：与严格 keep-map 变成同一个集合，
        # 标记一陈旧扩展就掉出保护范围 —— 这正是事故的形态。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "            for extensionRecord in record.extensions {\n"
         "                if let extensionID = effectiveBundleID(",
         "            guard record.signedArtifactStatus == .installed else { continue }\n"
         "            for extensionRecord in record.extensions {\n"
         "                if let extensionID = effectiveBundleID(",
         "R11: the protected set must collect extensions unconditionally"),
        # 调用点漏传受保护集合（传空集）：判据本身没被改，但保护等于没有。
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "protectedBundleIDs: ProfileReclaimPolicy.protectedBundleIDs(records: records),",
         "protectedBundleIDs: [],",
         "R11: idle maintenance must pass a record-derived protected set"),
        # 结算路径漏传：它的 keep-map 只有 Seal 自己，别的 App 的扩展全靠这个集合。
        ("Seal/Core/Renewal/SelfAppRegistrar.swift",
         "protectedBundleIDs: ProfileReclaimPolicy.protectedBundleIDs(records: allRecords)",
         "protectedBundleIDs: []",
         "R11: self-replacement settle must pass a record-derived protected set"),
        # 去掉 fail closed：保护范围未知时照样按「现有信息尽量删」办。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "let reclaimEnabled = reclaimSealOrphans && protectedBundleIDs.isEmpty == false",
         "let reclaimEnabled = reclaimSealOrphans",
         "R11: an empty protected set must disable reclaim entirely"),
        # 把那条「混合大小写 key」的单测改成小写：源码断言（实现里写了 lowercased() 比较）
        # 仍然全绿，但测试已经守不住这个行为了。
        ("SealTests/Maintenance/ProfileReclaimPolicyTests.swift",
         "    func currentBundleIdentifierIsNeverACandidate() {\n"
         '        let keep = ["com.kdt.livecontainer.seal.TEAM000009": "LIVE-UUID"]',
         "    func currentBundleIdentifierIsNeverACandidate() {\n"
         '        let keep = ["com.kdt.livecontainer.seal.kyrjv2u7ws": "LIVE-UUID"]',
         "R11: the keep-map case-insensitivity needs a real unit test with a mixed-case key"),
        # 把决策分支的单测删掉：源码断言证明不了「每个分支真的被测过」。
        ("SealTests/Maintenance/ProfileReclaimPolicyTests.swift",
         "    func unavailableNeverReclaims() {",
         "    func unavailableNeverReclaimsRenamed() {",
         "R11: every branch of the reclaim decision needs a real unit test"),
        # 维护作业不再开启孤儿回收：编译不失败、别的单测也不红，
        # 只是「换 Apple ID 后旧 Team 后缀的 profile」永远清不掉 —— 正是用户报的现象。
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "reclaimSealOrphans: true",
         "reclaimSealOrphans: false",
         "R11: idle maintenance must opt in explicitly"),
        # 把「调用方真的开了回收」这条单测改名：证明「单测文件里有这几个字」的断言真的会红。
        ("SealTests/Maintenance/AppMaintenanceJobTests.swift",
         "    func maintenanceSweepEnablesSealOrphanReclaim() async throws {",
         "    func maintenanceSweepEnablesSealOrphanReclaimRenamed() async throws {",
         "R11: the opt-in flag must stay covered by a real unit test"),
        # ── R12：批量续签的逐项成功日志（2026-09-17 真机反馈）──
        # 删掉逐项成功日志：批量路径重新变成「日志里没有结论」，
        # 用户无法判断「某个 App 到底成没成、描述文件是不是新申请的」。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         '                code: "SEAL-RENEW-020"',
         '                    code: "SEAL-RENEW-020-REMOVED"',
         "R12: the batch renewal path must log a per-item success line"),
        # 日志还在，但不再带描述文件身份：看起来「有留痕」，
        # 实际回答不了那个真正的问题（换的是新申请的那份，还是旧的那份）。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "描述文件 \\(Self.describeProfile(updated))",
         "描述文件已更新",
         "R12: the batch renewal path must log a per-item success line"),
        # 描述文件身份里丢掉到期时间：UUID 与创建时间都在，唯独少了「还能用多久」。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "let expires = record.provisioningProfileExpirationDate",
         "let expires: Date? = nil",
         "R12: the per-item success line must carry the profile identity"),
        # 让创建时间不再走统一的北京时间 ISO8601 格式化器：日志会重新混用时区。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "SealLogTextFormatter.diagnosticTimestamp($0)",
         "String(describing: $0)",
         "R12: the per-item success line must carry the profile identity"),
        # 构造点漏传日志库：编译不失败，只是这条日志重新变空白。
        ("Seal/Application/AppContainer.swift",
         "                logStore: logStore\n            )\n            let appRecordRecovery = AppRecordRecovery(",
         "                logStore: nil\n            )\n            let appRecordRecovery = AppRecordRecovery(",
         "R12: the batch coordinator must be given a log store"),
        # 但测试已经守不住「时间真的是 ISO8601」了（单字符会同时匹配 Character 重载）。
        # ── R12：轮询日志降噪（2026-09-17 真机日志量化：30% 是噪音）──
        # 把「有待恢复数据才留痕」改回无条件留痕：`load()` 每 9 秒一次，
        # 立刻回到「三成日志是噪音、真实信号被挤出环形缓冲」的状态。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if pendingPayload != nil, hasRestoredPendingBatchResult == false {\n",
         "            if true {\n",
         "R12: the restore poll path must stay silent on the normal path"),
        # 去掉「已经恢复进会话」这个条件：载荷要等抽屉关闭才清，于是每次 `load()` 轮询
        # 都会重复报同一条「被跳过」警告 —— 真警报被自己的重复埋掉。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if pendingPayload != nil, hasRestoredPendingBatchResult == false {\n",
         "            if pendingPayload != nil {\n",
         "R12: the restore poll path must stay silent on the normal path"),
        # 重新引入临时脚手架：证明「[BatchDebug] 已清干净」这条 not-in 断言真的会红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        let pendingPayload = loadPendingBatchResultPayload()",
         "        let pendingPayload = loadPendingBatchResultPayload()\n        Task { try? await logStore?.append(category: .renewal, level: .info, message: \"[BatchDebug] restore poll\", code: \"SEAL-BATCH-DEBUG-9\") }",
         "R12: the temporary [BatchDebug] scaffolding must stay removed"),
        # ── R13：「Apple 要求双重认证」的专门分类与提示（2026-09-17 真机取证）──
        # 换掉错误码：Apple 只会用它这个稳定的数字，描述文案会随语言与措辞变。
        ("Seal/Infrastructure/Accounts/AppleAuthenticationDiagnosis.swift",
         "static let twoFactorRequiredCode = 3018",
         "static let twoFactorRequiredCode = 9999",
         "R13: the two-factor error code must stay 3018"),
        # 只按描述判断：文案一改就再也认不出来，而「认不出来」的后果是把用户
        # 引去「核对 Apple ID 与密码」——一个完全正确的密码。
        ("Seal/Infrastructure/Accounts/AppleAuthenticationDiagnosis.swift",
         "if nsError.code == twoFactorRequiredCode { return true }",
         "if false { return true }",
         "R13: the code check must come first"),
        # 只在其中一条链路上做分类（这里删的是 `validate` 那条）：
        # 编译不失败、其它单测也不红，只是那条路径重新给出错误引导。
        ("Seal/Infrastructure/Accounts/AppleAccountClient.swift",
         "            if AppleAuthenticationDiagnosis.isTwoFactorRequired(error) {\n"
         "                throw AppleAuthenticationDiagnosis.twoFactorFailure(for: error)\n"
         "            }\n",
         "",
         "R13: every error-mapping entry point must route"),
        # 分支还在、顺序被换到限流之后：同一个错误在两条路径上给出不同提示。
        # 这是「顺序也是设计」那条断言唯一能抓到它的地方。
        ("Seal/Infrastructure/Accounts/AppleAccountClient.swift",
         "            if AppleAuthenticationDiagnosis.isTwoFactorRequired(error) {\n"
         "                throw AppleAuthenticationDiagnosis.twoFactorFailure(for: error)\n"
         "            }\n",
         "",
         "R13: AppleAccountClient.validate must check two-factor before"),
        # 分支留着、但自己手写一份泛化提示（`make` 那条）：
        # 看起来「有分支」，实际又回到了「核对 Apple ID 与密码」。
        ("Seal/Infrastructure/Accounts/AppleAccountClient.swift",
         "        if AppleAuthenticationDiagnosis.isTwoFactorRequired(error) {\n"
         "            return AppleAuthenticationDiagnosis.twoFactorFailure(for: error)\n"
         "        }\n",
         '        if AppleAuthenticationDiagnosis.isTwoFactorRequired(error) {\n'
         '            return ImportFailure(title: "无法添加账号", reason: "Apple ID 验证失败。", recovery: "重试；如持续失败请核对 Apple ID 与密码", code: "SEAL-AUTH-107a")\n'
         "        }\n",
         "R13: every entry point must use the shared factory"),
        # 把那条「绝不能叫用户去核对密码」的单测改名：
        # 证明「单测文件里有这几个字」的断言真的会红，而不是永远绿着。
        ("SealTests/Accounts/AppleAuthenticationDiagnosisTests.swift",
         "    func twoFactorFailureNeverTellsTheUserToCheckThePassword() {",
         "    func twoFactorFailureNeverTellsTheUserToCheckThePasswordRenamed() {",
         "R13: the 'never send the user to check the password' rule"),
        # ── R14：安装心跳双路径 + 扩展随父保留（2026-09-17 真机，构建 97）──
        # 只给自替换路径留心跳、普通路径退回静默：真机上普通安装卡住时日志重新一片空白，
        # 「在装」与「死了」再次分不开。这是本轮最直接的成因。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         '                    let heartbeat = beginInstallHeartbeat("安装", budget: mergedTimeout)',
         "                    // heartbeat removed",
         "R14: BOTH install paths must use the shared heartbeat"),
        # 前缀不在点边界上收口：同一 Team 下的兄弟变体会互相「保护」，回收功能整体失效。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         'if lowered.hasPrefix(parent + ".") { return true }',
         "if lowered.hasPrefix(parent) { return true }",
         "R14: the parent prefix must end on a DOT boundary"),
        # 调用还在、但传空集合：代码看起来「有父 App 判定」，实际一份都不保护 ——
        # 正是真机上丢掉三个扩展 profile 的那条路径。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "                    ofAnyOf: installedCandidates",
         "                    ofAnyOf: []",
         "R14: the pass must consult the parent rule with the real candidate set"),
        # 受保护集合规模不进日志：下次再看到「候选很多」又只能靠推断。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         '            text += "，受保护 \\(protectedCount)"',
         "            // protected count removed",
         "R14: the protected-set size must be in the log"),
        # 把新计数的单测改名：证明「单测文件里有这几个字」的断言真的会红。
        ("SealTests/Installation/DeviceProfileCleanerTests.swift",
         "    func protectedSetSizeIsReported() {",
         "    func protectedSetSizeIsReportedRenamed() {",
         "R14: the new attribution counters need real unit tests"),
        # 而超时路径其实是原样抛出、不重试的（R05）。
        # ── R15：脱敏不得吃掉 ISO 时间戳（2026-09-17 真机日志发现）──
        # 退回原来的结尾断言：匹配又能停在日期中间，`2026-09` 被当成手机号吃掉。
        ("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift",
         '(?![A-Za-z0-9\\-:])',
         '(?![A-Za-z0-9])',
         "R15: the phone pattern must not stop inside a date"),
        # 日期形状判据留着但不调用：代码看着「有保护」，实际时间戳照样被毁。
        ("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift",
         "guard looksLikeDateFragment(match) == false else { return match }",
         "// date guard removed",
         "R15: the phone redactor must actually consult the date guard"),
        # UUID 形状判据留着但不调用：纯数字 UUID 又被手机号 mask 认领，
        # 脱敏后不同键、日志去重静默失效（与日期守卫同形的坑）。
        ("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift",
         "guard isUUIDShaped(match) == false else { return match }",
         "// uuid guard removed",
         "R15: the phone redactor must leave UUID-shaped matches to the UUID rule"),
        # 把日期形状判据放宽到只认「4 位数字-2 位数字」：`1234-56` 这类手机号会被放过去，
        # 脱敏出现口子（这是**放宽**的方向，比多脱敏危险）。
        ("Seal/Infrastructure/Diagnostics/LogPrivacyRedactor.swift",
         '^(?:19|20)\\d{2}-(?:0[1-9]|1[0-2])(?:-(?:0[1-9]|[12]\\d|3[01]))?$',
         '^\\d{4}-\\d{2}$',
         "R15: a date-shaped match must be left alone"),
        # 把「时间戳原样保留」那条单测改名：证明「单测文件里有这几个字」的断言真的会红。
        ("SealTests/Diagnostics/LogPrivacyRedactorTests.swift",
         "    func keepsISOTimestampsIntact() {",
         "    func keepsISOTimestampsIntactRenamed() {",
         "R15: keeping ISO timestamps intact needs a real unit test"),
        # ── R16：缓存设备会话的活性探测（2026-09-17 加）──
        # 去掉调用点：探测留着但从不执行，代码看着「有保护」。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if attempt == 1 { await probeCachedSessionIfStale() }",
         "                // probe removed",
         "R16: the probe must run before the FIRST attempt"),
        # 把探测的上限放到 600 秒：它自己就变成了那个「会卡住的东西」。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "private static let cachedSessionProbeTimeoutSeconds: Double = 5",
         "private static let cachedSessionProbeTimeoutSeconds: Double = 600",
         "R16: the probe must be bounded"),
        # 把探测换成标志位检查：正是「分不出死活」的那个判据。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "            try Minimuxer.fetchUDIDDetailed()",
         "            Minimuxer.ready()",
         "R16: the probe must use a real round-trip that throws"),
        # 在探测里顺手重建连接（最像「好心」的改法）：会拆掉可能仍在跑的上一笔安装
        # 连接（R05），而我们连「会话是不是死的」都还不知道。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        guard let lastStart = lastSuccessfulStart,\n"
         "              Date().timeIntervalSince(lastStart) > Self.cachedSessionProbeThresholdSeconds else {\n"
         "            return\n"
         "        }",
         "        Minimuxer.reset()\n"
         "        guard let lastStart = lastSuccessfulStart,\n"
         "              Date().timeIntervalSince(lastStart) > Self.cachedSessionProbeThresholdSeconds else {\n"
         "            return\n"
         "        }",
         "R16: the probe must stay observation-only"),
        # ── R17：批量续签被自己替换中断，不许自相矛盾（2026-09-17 真机，构建 102）──
        # 退回「一律降级为 unknown」：同一个批次会同时说「成功 2/2」和「1 个结果未知」。
        ("Seal/Infrastructure/Renewal/RefreshQueueStore.swift",
         "            if let known = settled[items[index].appID] {",
         "            if false {",
         "R17: an interrupted item with a known result must be SETTLED, not downgraded"),
        # **顺序反了**（本修复的核心）：先结算队列、再恢复载荷 ⇒ 那个 running 项在载荷被读
        # 之前就变成了 unknown，假警报与幽灵条目原样回来。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        restorePendingBatchResultIfNeeded(replacingRestoredSession: true)\n"
         "        let settled = settledQueueStates(from: loadPendingBatchResultPayload())",
         "        let settled = settledQueueStates(from: loadPendingBatchResultPayload())\n"
         "        restorePendingBatchResultIfNeeded(replacingRestoredSession: true)",
         "R17: the payload must be restored and read BEFORE the queue is settled"),
        # 忘了先恢复载荷：`settled` 永远是空的，等于这条修复不存在。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        restorePendingBatchResultIfNeeded(replacingRestoredSession: true)\n"
         "        let settled = settledQueueStates(from: loadPendingBatchResultPayload())",
         "        let settled: [UUID: RefreshQueueItem.State] = [:]",
         "R17: the payload must be restored and read BEFORE the queue is settled"),
        # 把 `running` 也映射成已定论：等于替那个**正在被杀死**的项宣布结果。
        ("Seal/Core/Renewal/BatchRefreshSession.swift",
         "        case .completed: return .completed",
         "        case .completed, .running: return .completed",
         "R17: only settled states may be mapped"),
        # 把这组映射收回成 file 级：读取侧与单测在别的文件里 ⇒ 云构建直接编译不过
        # （2026-09-17 真实踩到一次）。
        ("Seal/Core/Renewal/BatchRefreshSession.swift",
         "extension BatchRefreshSession.Item.State {",
         "private extension BatchRefreshSession.Item.State {",
         "R17: the payload mapping must be internal and live with the type"),
        # ── R18：安装等待「明显超常」的记录（2026-09-17 加）──
        # 把阈值退回写死 120 秒：**大包会报假警报**（抖音 779 MB 的上限是 2400 秒，
        # 等两分钟完全正常）—— 假警报会把真信号埋掉。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "    private static func abnormalInstallWaitSeconds(budget: Double) -> Double {\n"
         "        max(120.0, budget / 4.0)\n"
         "    }",
         "    private static func abnormalInstallWaitSeconds(budget: Double) -> Double {\n"
         "        120.0\n"
         "    }",
         "R18: 阈值必须**按本次等待上限**算"),
        # 去掉「只写一次」的门：13 分钟的等待会写出 6 条一模一样的警告，
        # 把真实信号埋掉（本仓已有一次「脚手架占 30% 日志」的教训）。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if didReportAbnormal == false, Double(waited) >= threshold {",
         "                if Double(waited) >= threshold {",
         "R18: the abnormal record must fire exactly ONCE"),
        # 其中一条链路漏传自己的预算：它会用另一条链路的阈值（892 vs 804 不是同一个数）。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         '        let heartbeat = beginInstallHeartbeat("自替换安装", budget: budget)',
         '        let heartbeat = beginInstallHeartbeat("自替换安装", budget: 804)',
         "R18: both install paths must pass their OWN budget to the heartbeat"),
        # 把心跳改成「看门狗」（顺手重建连接）：真正的慢安装会被提前判死，
        # 而上限本来就是按包大小算的。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        return Task.detached(priority: .utility) { [weak self] in\n"
         "            var didReportAbnormal = false",
         "        return Task.detached(priority: .utility) { [weak self] in\n"
         "            await self?.reset()\n"
         "            var didReportAbnormal = false",
         "R18: the heartbeat must stay observation-only"),
        # ── R19：Seal 早期的裸 Bundle ID 也要能回收（2026-09-17 加）──
        # 去掉那条分支：那份陈旧的「Seal」profile 又变成永远清不掉。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "        if lowered == SelfManagedSealMigrationPolicy.canonicalBundleIdentifier { return true }",
         "        // bare id removed",
         "R19: Seal 早期的裸 Bundle ID 也必须能回收"),
        # 把精确相等改成前缀匹配：`com.mjorb.sealX` 这类无关 ID 也会被当成候选。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "        if lowered == SelfManagedSealMigrationPolicy.canonicalBundleIdentifier { return true }",
         "        if lowered.hasPrefix(SelfManagedSealMigrationPolicy.canonicalBundleIdentifier) { return true }",
         "R19: 裸 ID 必须精确相等"),
        # **顺序反了**（本修复最危险的方向）：裸 ID 分支插到两条守卫**之前**，
        # 「正在用的那一份」就会被判成候选 ⇒ 删掉 Seal 自己。
        # ⚠️ 锚点带上函数签名：`let lowered = normalized(...)` + 那句 guard 在
        # `isExtensionBundleID` 里也有一份（同文件两处），只写这两行不唯一。
        ("Seal/Core/Maintenance/ProfileReclaimPolicy.swift",
         "        protectedBundleIDs: Set<String>\n"
         "    ) -> Bool {\n"
         "        let lowered = normalized(bundleID)\n"
         "        guard lowered.isEmpty == false else { return false }",
         "        protectedBundleIDs: Set<String>\n"
         "    ) -> Bool {\n"
         "        let lowered = normalized(bundleID)\n"
         "        if lowered == SelfManagedSealMigrationPolicy.canonicalBundleIdentifier { return true }\n"
         "        guard lowered.isEmpty == false else { return false }",
         "R19: the bare-ID branch must come AFTER both guards"),
        # 把单测改名：证明「单测文件里有这几个字」的断言真的会红。
        ("SealTests/Maintenance/ProfileReclaimPolicyTests.swift",
         "    func sealCanonicalBareIdentifierIsACandidate() {",
         "    func sealCanonicalBareIdentifierIsACandidateRenamed() {",
         "R19: 三个方向都要有单测"),
        # ── R20：把 anisette 准备这段静默括起来（2026-09-17 加）──
        # 去掉「开始」那条：那段静默又变成无法归因的空白。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '            await diagnostic("签名：正在准备设备环境（anisette）")\n',
         "",
         "R20: the anisette step must be bracketed"),
        # **顺序反了**：留痕放到 `fetch()` 之后 ⇒ 「正在准备」在慢步骤结束时才写，
        # 时间线上看不出它是从哪一刻开始的。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '            await diagnostic("签名：正在准备设备环境（anisette）")\n'
         "            let anisette = try await anisetteProvider.fetch()",
         "            let anisette = try await anisetteProvider.fetch()\n"
         '            await diagnostic("签名：正在准备设备环境（anisette）")',
         "R20: the anisette step must be bracketed"),
        # 去掉耗时：无法判断「是不是这步慢」。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '                "签名：设备环境已就绪，耗时 \\(Int(Date().timeIntervalSince(anisetteStartedAt))) 秒"',
         '                "签名：设备环境已就绪"',
         "R20: 完成那条必须带耗时"),
        # ── R21：「证书轮换失败」必须说清后果（2026-09-17 加）──
        # 去掉「后果」那句：用户只会看到「App 莫名启动不了」。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '            reason: "已释放 \\(revokedSerials.count) 张不可用证书，但 Apple 仍未允许创建新的本机签名身份。\\n"\n'
         '                + "用这些证书签名的 App 现在无法启动 —— 需要先让这个 Apple ID 恢复可用，"\n'
         '                + "再把那些 App 重新签一次才能恢复。",',
         '            reason: "已释放 \\(revokedSerials.count) 张不可用证书，但 Apple 仍未允许创建新的本机签名身份。",',
         "R21: 「证书轮换失败」必须写明后果"),
        # ── R22：日志码索引必须与源码一致（2026-09-17 加）──
        # 往主表塞一个源码里没有的码：正是「文档漂移」的样子，会误导排查。
        ("docs/qa/log-code-index.md",
         "| `SEAL-VPN-001` | 签名完成后仍无法连接设备完成安装 | `SigningCoordinator.swift` |",
         "| `SEAL-VPN-001` | 签名完成后仍无法连接设备完成安装 | `SigningCoordinator.swift` |\n"
         "| `SEAL-GHOST-999` | 这条码源码里并不存在 | 无 |",
         "R22: 索引里这些码在源码里已不存在"),
        # 把「已移除」表里的一行换成**仍然存在**的码：两侧断言都要能发现。
        ("docs/qa/log-code-index.md",
         "| `SEAL-CERT-224` | 源码里已不存在（历史码） |",
         "| `SEAL-VPN-001` | 源码里已不存在（历史码） |",
         "R22: 「已移除」表里的码又回到源码里了"),
        # 去掉「已从源码移除」这一节：旧日志里的历史码就没有归处了。
        ("docs/qa/log-code-index.md",
         "## 已从源码移除（旧日志里还会看到，**别当成现在还在报**）",
         "## 历史码",
         "R22: 日志码索引必须有「已从源码移除」一节"),
        # ── R24：三个 portal 变更都要过退避重试（2026-09-17 补）──
        # 把证书创建退回「直接请求」：它是流程里第一个真正落到 Apple 侧的变更，
        # 最容易撞上限流，而漏掉它会让限流被误报成「账号需要重新验证」。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '            let created = try await withSessionRecovery("创建证书") {\n'
         '                try await addCertificate(\n'
         '                    team: team,\n'
         '                    session: session,\n'
         '                    deviceName: deviceName\n'
         '                )\n'
         '            }',
         '            let created = try await addCertificate(\n'
         '                team: team,\n'
         '                session: session,\n'
         '                deviceName: deviceName\n'
         '            )',
         # ⚠️ 期望文案必须与**真实断言文案前缀一致**。R24 的检查已改成「按操作逐个点名 + 理由」，
         # 所以这里也要跟着改 —— 不同步的话会报成 `Guard failed mutation check`，
         # 看着像「变异没被抓到」，其实是断言已触发、只是消息对不上。
         "R24: 创建证书 —— 它是整条流程里第一个真正落到 Apple 侧的变更"),
        # 把 updateFeatures 退回「直接请求」：它是 Phase 1 里每个 bundle ID 的**第二次**写请求，
        # 与 addAppID 同等密集。主 App 撞 1100 会直接让整个签名失败、扩展撞 1100 会被静默清空 entitlements。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                    appID = try await withSessionRecovery(\"更新应用能力 \\(mappedBundleID)\") {\n"
         "                        try await updateFeatures(\n"
         "                            appID: appID,\n"
         "                            application: application,\n"
         "                            cachedEntitlements: cachedEntitlements,\n"
         "                            team: team,\n"
         "                            session: session\n"
         "                        )\n"
         "                    }",
         "                    appID = try await updateFeatures(\n"
         "                        appID: appID,\n"
         "                        application: application,\n"
         "                        cachedEntitlements: cachedEntitlements,\n"
         "                        team: team,\n"
         "                        session: session\n"
         "                    )",
         "R24: 更新应用能力（updateFeatures）"),
        # 把 Phase 1 的 applications 查询退回 original ID：键错位会让 entitlements 恒空、
        # 签出的包不带任何能力（2026-09-18 真机日志「远端 ["TEAM000011"] vs 本次 []」实锤）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                guard let application = applications[mappedBundleID],",
         "                guard let application = applications[originalBundleID],",
         "R24b: Phase 1 的 applications 查询必须用 mapped ID"),
        # 把 App Group 分配退回「直接请求」（去掉 withSessionRecovery 包裹）或重新加回免费闸门；
        # 降级跳过（`if updated.downgradedToEmptyEntitlements == false`）也必须保留，
        # 否则 3001 降级（feature 未启用）后再调 assign 端点会被 Apple 1200 拒。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                    try await withSessionRecovery(\"分配 App Group \\(mappedBundleID)\") {\n"
         "                        try await assignAppGroups(\n"
         "                            appID: appID,\n"
         "                            application: application,\n"
         "                            cachedEntitlements: cachedEntitlements,\n"
         "                            team: team,\n"
         "                            session: session\n"
         "                        )\n"
         "                    }",
         "                    try await assignAppGroups(\n"
         "                        appID: appID,\n"
         "                        application: application,\n"
         "                        cachedEntitlements: cachedEntitlements,\n"
         "                        team: team,\n"
         "                        session: session\n"
         "                    )",
         "R24: 分配 App Group（免费付费都走"),
        # App Group 标识映射前必须以可重试读取取得本团队现有组，避免 Apple 1100 让整轮签名失败。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         '            let availableAppGroups = try await withSessionRecovery("读取 App Groups") {\n'
         '                try await fetchAppGroups(team: team, session: session)\n'
         '            }',
         '            let availableAppGroups = try await fetchAppGroups(\n'
         '                team: team,\n'
         '                session: session\n'
         '            )',
         "R24: 读取 App Groups（签名前读取本团队已有组"),
        # 把 filteredAppIDEntitlements 退回「不过滤 ALTFeature」：increased-memory-limit 等
        # 非 feature 能力会残留在期望授权集，描述文件不授予它们，签后必报 SEAL-ENTITLEMENT-401。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            guard ALTFeature(entitlement: entitlement) != nil else { continue }",
         "            guard ALTFeature(entitlement: entitlement) == nil else { continue }",
         "R65⑲"),
        # App Group 标识是 IPA 声明的真实值；若重新套用 Seal 自定义映射，签名请求将与 IPA 权限不符。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                filtered[entitlement] = AppGroupOrderingPolicy.canonicalize(groups)",
         "                filtered[entitlement] = groups.map { signingWorkspace.bundleIDMapper.appGroupID($0) }",
         "R65⑲"),
        # ── R25：同步阻塞 FFI 的每一处等待都要有界（2026-09-17 审计）──
        # 把设备核验退回「只 Task.detached、无超时」：死会话上它会永久阻塞。
        #
        # ⚠️ 锚点**刻意只取那一行有界调用**（2026-09-25 收窄）。原来锚的是整段
        # `withTaskCancellationHandler { … } onCancel: { … }`，而本轮 P1 把闭包里的
        # 注释与那句无效的 provider 重置删掉之后整段文本就变了 ⇒ 变异锚点失效，
        # 守卫报的是「Mutation anchor missing」而**不是**预期的断言失败
        #（2026-09-25 实际踩到：两遍守卫各白跑一轮）。锚点越短越不容易被无关编辑带坏，
        # 只要「有界调用消失 ＋ 出现 Task.detached」这条断言仍会报红就够。
        ("Seal/Features/Apps/InstalledAppDeviceVerifier.swift",
         "        let outcome = await BlockingCall.bounded(\n",
         "        let outcome = await Task.detached(\n",
         "R25: 设备核验的同步 FFI 必须有界"),
        # 把维护期探测退回「只 Task.detached、无超时」：一次无界阻塞会让整轮维护永远完不成。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "        let outcome = await DeviceProfileNativeCall.perform(\n"
         "            operationCoordinator: operationCoordinator,\n"
         "            seconds: BlockingCall.queryTimeoutSeconds\n"
         "        ) {",
         "        let outcome = await Task.detached(priority: .utility) {",
         "R25: 维护期的设备探测必须有界"),
        # 让通道不再委托：又变成两份实现，迟早漂移。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        await BlockingCall.bounded(\n"
         "            seconds: seconds,\n"
         "            cancelsWorkOnTimeout: cancelsWorkOnTimeout,\n"
         "            onLateCompletion: onLateCompletion,\n"
         "            work\n"
         "        )",
         "        return Result { try await work() }",
         "R25: 安装通道的 offThread 必须委托给共用实现"),
        # 安装后验证退回无界查询 + 折叠 nil 的旧写法：
        # 死会话上会在 8 次循环里一直卡住，而且「查询失败」会被读成「没装」。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        let outcome = await DeviceProfileNativeCall.perform(\n"
         "            operationCoordinator: operationCoordinator,\n"
         "            seconds: BlockingCall.queryTimeoutSeconds,\n"
         "            waitForAvailability: true\n"
         "        ) {\n"
         "            try Minimuxer.isAppInstalled(bundleId: bundleID)\n"
         "        }",
         "        let outcome: Result<Bool, Error>? = .some(.success(Minimuxer.lookupApp(bundleId: bundleID) != nil))",
         "R25: 安装后验证的设备查询必须有界，且必须用会抛错的 `isAppInstalled`"),
        # ── R26：创建 App ID 的顺序 —— 主 App 必须优先（2026-09-17）──
        # 让「主 App 优先」失效：退回纯字母序 ⇒ 扩展先吃掉共享名额，主 App 反而签不上。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                if lhsIsMain != rhsIsMain { return lhsIsMain }",
         "                if lhsIsMain && rhsIsMain { return lhsIsMain }",
         "R26: preparationOrder 必须真的把主 App 排到最前"),
        # 把稳定排序反过来：同一份输入的顺序会抖，真机现象与日志对不上。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                return lhs.original < rhs.original",
         "                return lhs.original > rhs.original",
         "R26: 主 App 之外的条目仍要按原序稳定排序"),
        # 退回字母序调用（同时丢掉 preparationOrder 的调用点）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "        for (originalBundleID, mappedBundleID) in ApplePortalAppIDResolver.preparationOrder(\n"
         "            mappings: portalMappings,\n"
         "            mappedMainBundleID: mappedMainBundleID\n"
         "        ) {",
         "        for (originalBundleID, mappedBundleID) in mappings.sorted(by: { $0.key < $1.key }) {",
         "R26: 不能退回「按 Bundle ID 字母序创建 App ID」"),
        # 去掉名额诊断：两种成因在日志里又变得无法区分。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         r'            "App ID 名额：本次需 \(portalMappings.count) 个（主 App 1 + 扩展 \(extensionAppIDCount)），"',
         r'            "本次需要注册 \(portalMappings.count) 个 App ID",',
         "R26: 必须无条件写一条「App ID 名额」诊断"),
        # 把单测改宽：只断言「非空」，主 App 是否在最前就不管了。
        ("SealTests/Signing/ApplePortalSigningFailureTests.swift",
         "        #expect(order.first?.mapped == main)",
         "        #expect(order.isEmpty == false)",
         "R26: 主 App 优先的顺序必须由单测钉住"),
        # 把 tapStage 退回裸 tap：切 tab 的抖动又会回来（只在 CI 上间歇性暴露）。
        ("SealUITests/ImportFlowUITests.swift",
         "        tapStage(app.buttons[\"已安装，0 个\"])",
         "        app.buttons[\"已安装，0 个\"].tap()",
         "R28: 切 tab 的 UI 测试必须用 tapStage"),
        # 把断言退回「目标页文字出现」：依赖 TabView 翻页，CI 会间歇性红（2026-09-18 实测）。
        ("SealUITests/ImportFlowUITests.swift",
         "        XCTAssertTrue(\n            button.isSelected,",
         "        XCTAssertTrue(\n            app.staticTexts[\"已安装应用\"].waitForExistence(timeout: 5),",
         "R28: 切 tab 的断言必须落在**确定性的选中态**"),
        # 把滑动退回裸手势：滑动的抖动又会回来（只在 CI 上间歇性暴露，2026-09-18 构建 131 实测）。
        ("SealUITests/ImportFlowUITests.swift",
         "        swipeStage(pager, to: .left, expecting: app.buttons[\"已安装，0 个\"])",
         "        pager.swipeLeft()",
         "R28b: 滑动路径也必须走 swipeStage"),
        # 把滑动断言退回「目标页文字出现」：依赖 TabView 翻页，CI 会间歇性红。
        ("SealUITests/ImportFlowUITests.swift",
         "        XCTAssertTrue(\n            selected.isSelected,",
         "        XCTAssertTrue(\n            app.staticTexts[\"已安装应用\"].waitForExistence(timeout: 5),",
         "R28b: 滑动路径的断言必须落在**确定性的选中态**"),
        # ── R29：证书轮换路径的「创建证书」也要过退避重试（2026-09-17）──
        # 退回「直接请求」：它前面刚 revoke 过，创建失败会让账号变成 0 张证书
        # ⇒ 用它签过的所有 App 立刻打不开。
        ("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
         "            requested = try await withSessionRecovery(\"创建证书（证书轮换）\") {\n"
         "                try await addCertificate(\n"
         "                    team: context.team,\n"
         "                    session: context.session,\n"
         "                    deviceName: deviceName\n"
         "                )\n"
         "            }",
         "            requested = try await addCertificate(\n"
         "                team: context.team,\n"
         "                session: context.session,\n"
         "                deviceName: deviceName\n"
         "            )",
         "R29: 证书轮换路径的「创建证书」也必须过退避重试"),
        # 在新链路里抄一份自己的判据：两边迟早漂移。
        ("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
         "                guard ApplePortalSigningService.isSessionExpiredError(error) else { throw error }",
         "                guard (error as NSError).code == 1100 else { throw error }",
         "R29: 退避重试的判据与间隔必须共用 ApplePortalSigningService 那一份"),
        # ── R31：2026-09-18 真机（构建 118）的三处修复 ──
        # 把 catch 退回「无差别替换」：`appIDFailure` 的正确文案又被覆盖，用户重回死循环。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                title: failure.title,",
         "                title: \"Apple ID 会话已过期\",",
         "R31: `sign()` 不能把 SEAL-AUTH-107 无差别替换成「去重新验证」"),
        # 去掉 Phase 1 的入口留痕：`fetchAppIDs` 一失败，日志里就看不出走到哪一步。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         'App ID 阶段开始：',
         "",
         "R31: Phase 1 的入口必须先留痕"),
        # 去掉证书列表失败的原因与耗时：又只剩「暂不可用」，查不出是限流还是超时。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                await diagnostic(\"证书列表拉取失败：耗时 \\(fetchSeconds) 秒；\\(fetchReason)\")",
         "                _ = fetchReason",
         "R31: 证书列表拉取失败必须记下**原因与耗时**"),
        # ── R32：2026-09-18 真机 —— 进度文案撒谎（解压 780 MB 却说「正在验证 Apple ID」）──
        # 把新阶段的文案改回「正在验证 Apple ID」：用户又会以为是 Apple ID 卡住。
        ("Seal/Core/Signing/SigningStage.swift",
         "            return \"正在准备应用文件\"",
         "            return \"正在验证 Apple ID\"",
         "R32: `preparingBundle` 阶段必须存在，且文案不能是「正在验证 Apple ID」"),
        # ── R36：2026-09-18 用户反馈「进度条和底部 5 横杠跳着走」──
        # 破坏预算表的首尾相接：阶段切换时进度会跳一下 / 数字往回退。
        ("Seal/Core/Signing/SigningProgressBudget.swift",
         # ⚠️ 锚点**刻意不含 `timeConstant`**（2026-09-18）：那是**会随实测调整**的调参值，
         # 把它写进锚点 ⇒ 「按实测重标 τ」这种**正当改动**会让守卫误报 anchor missing ✗
         #（本轮实际踩到：τ 从 24 改到 45，守卫立刻报 anchor missing）。
         # 变异只改 `ceiling`，所以锚点覆盖到 `ceiling` 为止就够。
         # **规矩：变异锚点不要包含「本来就该被调参的值」**（τ / 超时阈值 / 上限…）。
         "floor: 14, ceiling: 38,",
         "floor: 14, ceiling: 30,",
         "R36: 阶段预算必须首尾相接"),
        # profile-only 的 App ID 阶段若不再接到描述文件阶段，五格轨道会在切换处跳动。
        ("Seal/Core/Signing/SigningProgressBudget.swift",
         "floor: 55, ceiling: 75,",
         "floor: 55, ceiling: 70,",
         "R36: profile-only 阶段预算必须首尾相接"),
        # 把某个阶段的 case 标签写歪（`switch` 会编译不过，但守卫是文本检查）：
        # 「每个阶段都必须有预算」这条就此失去约束力。
        ("Seal/Core/Signing/SigningProgressBudget.swift",
         "        case .preparingCertificate:\n"
         "            return Plan(\n",
         "        case .preparingCertificat:\n"
         "            return Plan(\n",
         "R36: 阶段 `preparingCertificate` 没有进度预算"),
        # 界面不再走预算表、自己算一个数：数值来源不再唯一，「跳着走」会回来。
         # ⚠️ 2026-09-19：锚点从 `overallProgress(`（估算，已被用户要求移除）
         # 改成 `confirmedProgress(` —— 意图不变：**界面不许自己写死一个进度数** ✓。
         ("Seal/Features/Apps/SigningProgressView.swift",
          "        let confirmed = SigningProgressBudget.confirmedProgress(",
          "        let confirmed = 0.93 + 0 * Double(",
          "R36: `SigningProgressView` 必须用 SigningProgressBudget.confirmedProgress("),
        # 把「已确认」悄悄换成「估算」：数字重新开始编（2026-09-19 用户明确否掉假预估）。
        # 这条是上面那条反向断言的自检 —— 删掉 `overallProgress(` 的禁令它必须报红。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "        let confirmed = SigningProgressBudget.confirmedProgress(",
         "        let confirmed = SigningProgressBudget.overallProgress(",
         "R36: 界面上的百分比只能来自 `confirmedProgress`"),
        # 界面里重新写死一个进度常数（死代码也一样算）：这是「跳着走」的原样重演。
        # ⚠️ 2026-09-26：原锚点是 `stageElapsed(...)`，它已随「进度卡片不再显示计时」删除
        # ⇒ 锚点改到同一文件里稳定的 `spinPhase` 函数签名上（**意图不变**：往视图里塞一个
        #   写死的进度常数，证明那条 `not in budget_view` 断言真的会红）。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "    private func spinPhase(_ now: Date) -> Double {",
         "    private func legacyHardcodedProgress(for stage: SigningStage) -> Double {\n"
         "        switch stage {\n"
         "        case .installing: return 0.93\n"
         "        default: return 0\n"
         "        }\n"
         "    }\n"
         "\n"
         "    private func spinPhase(_ now: Date) -> Double {",
         "R36: `SigningProgressView` 不许再写死进度"),
        # 把单测改宽：只断言「涨了」而不锁住「明显爬升」，约束就没了。
        ("SealTests/Signing/SigningProgressBudgetTests.swift",
         "        #expect(bundle > 30)",
         "        #expect(bundle > 0)",
         "R36: 单测必须断言「两个长阶段不再一动不动」"),
        # 把 `progress(.preparingBundle)` 撤掉：文案又变回「正在验证 Apple ID」。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            await progress(.preparingBundle)\n"
         "            let prepareStartedAt = Date()",
         "            let prepareStartedAt = Date()",
         "R32: 每一条 `SigningWorkspace.prepare` 路径都必须先发"),
        # 给 `AppState` 加 case：它 Codable 且持久化，会波及所有 switch 与旧数据。
        ("Seal/Core/Apps/AppState.swift",
         "enum AppState: String, Codable, CaseIterable, Equatable, Sendable {\n"
         "    case imported",
         "enum AppState: String, Codable, CaseIterable, Equatable, Sendable {\n"
         "    case preparingBundle\n"
         "    case imported",
         "R32: **不要**给 `AppState` 加 case"),
        # ── R33：读可重试超时、写绝不可（2026-09-18）──
        # 让「创建证书」也重试超时：会多占一个证书名额（addCertificate 的注释明确禁止）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "try await withSessionRecovery(\"创建证书\") {",
         "try await withSessionRecovery(\"创建证书\", retriesOnTimeout: true) {",
         "R33: **写操作绝不允许重试超时**"),
        # 让「读取 App ID 列表」不再重试超时：限流时的慢响应会直接失败。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "withSessionRecovery(\"读取 App ID 列表\", retriesOnTimeout: true)",
         "withSessionRecovery(\"读取 App ID 列表\")",
         "R33: 读操作必须允许重试超时"),
        # ── R34：features 取证点（2026-09-18）──
        # 删掉它：减请求优化就只能靠猜（盲改会静默丢掉 entitlements）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            \"App ID features 诊断：账号已有 \\(existing.count) 个 App ID，\"\n",
         "",
         "R34: 必须保留 `fetchAppIDs` 是否回填 `features` 的取证诊断"),
        # 把取证诊断退回「只说 features 非空」：判断不了能不能跳过 updateFeatures。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                + \"（一致的那些理论上可跳过 updateFeatures ⇒ 能省 \\(skipCandidates) 次请求）\"\n",
         "",
         "R34: 取证诊断必须把"),
        # 抽掉「值类型」那一段：判据就缺了最后一块（有列表值时不能跳过）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                + (typeSample.map { \"；本次要设置的能力与值类型 \\($0)\" } ?? \"\")\n",
         "",
         "R34: 取证诊断必须报出**值类型**"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "guard let application = applications[mapped],\n"
         "                  let cachedEntitlements = cachedEntitlementsByBundleID[mapped] else { return [] }",
         "guard let application = applications[original],\n"
         "                  let cachedEntitlements = cachedEntitlementsByBundleID[mapped] else { return [] }",
         "R34: desiredFeatureKeys 必须用 mapped ID 查 applications"),
        # ── R35：解压前按解压后体积判空间（2026-09-18）──
        # 删掉这次检查：高压缩比的包又会被低估，可能在签名中途写满磁盘。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "        try validateFreeSpace(\n"
         "            expandedBytes: expandedBytes,\n"
         "            ipaBytes: ipaBytes,\n"
         "            at: workspaceRoot\n"
         "        )\n",
         "",
         "R35: 解压前必须按解压后体积判空间"),
        # 把**前置**磁盘检查退回「压缩体积 × 4」的启发式：它会先拦住能签的机器（假警报）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            if let requiredBytes = try? signingWorkspace.requiredTemporarySpace(\n"
         "                forIPAAt: originalIPAURL\n"
         "            ) {",
         "            if let requiredBytes = ((try? FileManager.default.attributesOfItem(\n"
         "                atPath: originalIPAURL.path\n"
         "            ))?[.size] as? NSNumber).map({ UInt64($0.int64Value) * 4 + 200 * 1024 * 1024 }) {",
         "R35: 前置的磁盘检查必须用"),
        # 让 `validate` 不再返回解压总量：空间判断就拿不到真实数字了。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "    private func validate(_ entries: [Entry]) throws -> UInt64 {",
         "    private func validate(_ entries: [Entry]) throws {",
         "R35: `validate` 必须把解压后总量**返回出去**"),
        # ── R36：先读 4 字节判 magic（2026-09-18）──
        # 退回「先整体读入」：全树遍历会把 1.46 GB 读进内存，有 jetsam 风险。
        # ⚠️ **R37 的锚点是跨多行的块** ✗ —— 在它覆盖的行区间里插任何注释都会让它失配
        #（报成 `Mutation anchor missing`，看着像变异本身有问题 ✓）。
        # 2026-09-19 已经踩了 **三次** ✗ ⇒ 改这段代码时，**注释一律写在
        # `guard let handle = try? FileHandle(...)` 这一行之前** ✓。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "        guard let handle = try? FileHandle(forReadingFrom: machOURL) else { return }\n"
         "        defer { try? handle.close() }\n"
         "        guard let magicData = try? handle.read(upToCount: 4),\n"
         "              magicData.count == 4 else {\n"
         "            return\n"
         "        }\n"
         "        // MH_MAGIC_64 = 0xfeedfacf（strip arm64e 后全树 thin arm64）\n"
         "        let magic = magicData.withUnsafeBytes {\n"
         "            $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)\n"
         "        }\n"
         "        guard magic == 0xfeedfacf else { return }\n"
         "\n"
         "        let rpathNeedle = Data(" + chr(34) + "@executable_path/Frameworks" + chr(34) + ".utf8)\n"
         "        guard containsBytes(rpathNeedle, in: machOURL) else { return }\n"
         "\n"
         "        guard var data = try? Data(contentsOf: machOURL) else { return }\n"
         "        guard data.count >= 32 else { return }\n",
         "        guard var data = try? Data(contentsOf: machOURL, options: .mappedIfSafe) else { return }\n"
         "        guard data.count >= 32 else { return }\n"
         "        guard data.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) })\n"
         "            == 0xfeedfacf else { return }\n",
         "R37: 判 Mach-O magic 必须"),
        # ── R38：签名缓存（2026-09-18）──
        # ⚠️ **已随 `Vendor/rork-sign` 删除**（2026-09-19）✗ —— 断言与锚点的对象都是
        # `Seal/Infrastructure/Signing/RorkAppSigner.swift`，那个文件已删 ✓。
        # 🔴 **知识留档**：上游 `SideSign` / `CodeSignKit` **没有签名缓存** ✗
        # ⇒ Seal 现在每次续签都是**全量重签** ✗，大包的 CPU 预算压力因此更大 ✓。
        # ── R39：阶段进入落日志（2026-09-18）──
        # 删掉它：阶段切换在日志里又没了时间戳 ⇒ 「每阶段耗时」拿不到。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        if stage != currentStage {\n"
         "            let entered = stage\n"
         "            // 主体跟着信号走：子流程推进的是**另一个** App 的阶段，只有信号自带的\n"
         "            // 那个主体才是对的（见 `SigningStageUpdate`）；缺省时才是会话主体。\n"
         "            // 留在日志里的价值：真机上「谁在走这个阶段」原来只能靠上下文猜，\n"
         "            // 而构建 31 那次卡住的根因恰恰是「阶段属于谁」被搞错了。\n"
         "            let enteredBy = subject?.appName ?? signingSession?.app.displayName ?? \"未知应用\"\n"
         "            Task { [logStore] in\n"
         "                try? await logStore?.append(\n"
         "                    category: .signing,\n"
         "                    level: .info,\n"
         "                    message: \"阶段进入：\\(entered)（\\(enteredBy)）\",\n"
         "                    code: \"SEAL-STAGE-001\"\n"
         "                )\n"
         "            }\n"
         "        }\n",
         "",
         "R39: 阶段进入必须落日志"),
        # ── R66：子流程的阶段必须透传，主体必须跟着信号走（2026-09-24 构建 31 真机）──
        # ⚠️ `expected` 必须与 `check()` 的消息**前缀逐字符相同**（守卫用 `startswith`）。
        # 本轮踩到：消息里写了 Markdown 加粗 `**…**`、或在中间插了括号说明 ⇒ 前缀对不上，
        # 变异全绿但守卫会报 `Guard failed mutation check`。别「顺手美化」这些 expected。
        # 把主体里的 `isSeal` 写死：判据还在、编译还过，但「谁需要回主屏」永远为假。
        ("Seal/Core/Signing/SigningStageUpdate.swift",
         "        self.isSeal = app.isSeal",
         "        self.isSeal = false",
         "R66: 主体里的 `isSeal` 必须**取自被推进的那个 App**"),
        # 子流程改回空回调：抽屉重新停在父会话的最后一个阶段。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                    progress: progress,\n                    broadcastsInstallStage: true",
         "                    progress: { _ in },\n                    broadcastsInstallStage: true",
         "R66: 证书轮换子流程必须把父会话的 `progress` **原样透传**"),
        # 子流程不再补发 `.installing`：受影响列表里的 Seal 重新变成「等旧进程让位」。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                    progress: progress,\n                    broadcastsInstallStage: true",
         "                    progress: progress,\n                    broadcastsInstallStage: false",
         "R66: 子流程必须补发 `.installing`"),
        # 回主屏判据退回「会话主体」：在子流程里恒假。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "           (subject?.isSeal ?? signingSession?.app.isSeal) == true {",
         "           signingSession?.app.isSeal == true {",
         "R66: 回主屏的判据必须用**信号自带的主体**"),
        # 其中一处进度回调丢掉主体：那条入口重新变静默。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                    await self?.updateSigningStage(update.stage, subject: update.subject, detail: update.detail)",
         "                    await self?.updateSigningStage(update.stage, detail: update.detail)",
         "R66: 两处进度回调（签名 / 重新安装已签名包）都必须把信号主体一起交给状态层"),
        # 阶段日志丢掉主体名：真机上又看不出「这是谁的阶段」。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            let enteredBy = subject?.appName ?? signingSession?.app.displayName ?? \"未知应用\"",
         "            let enteredBy = signingSession?.app.displayName ?? \"未知应用\"",
         "R66: 阶段日志必须写出**信号主体**的名字"),
        # 「重新安装已签名包」那条入口不再补发 `.installing`。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                broadcastsInstallStage: true,\n                preloadedData: cachedData",
         "                broadcastsInstallStage: false,\n                preloadedData: cachedData",
         "R66: 「重新安装已签名包」这条入口也必须补发 `.installing`"),
        # ── R67：撤销之后必须有人负责（2026-09-24 构建 33 两轮真机）──
        # 把 `accountID` 过滤加回去：恢复在真机上**永远不触发**（本轮白跑一轮的根因）。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            guard candidate.id != excludingAppID,\n"
         "                  (candidate.state == .installed || candidate.isSeal),",
         "            guard candidate.id != excludingAppID,\n"
         "                  candidate.accountID == accountID,\n"
         "                  (candidate.state == .installed || candidate.isSeal),",
         "R67: 受影响应用的判据**不得**再按 `accountID` 过滤 —— 证书序列号本身就唯一，"),
        # 其中一个调用点不再接收「真正恢复了谁」：失败路径说不出「是谁没恢复」。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                recoveredAffectedAppIDs.formUnion(",
         "                _ = (",
         "R67: 恢复子流程必须回传**真正恢复成功的** appID，并由一个共用函数算出「谁还没恢复」"),
        # 撤销后的失败出口不再留痕：撤销已发生、App 已打不开，日志里却查不到。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         '                    code: "SEAL-CERT-240"\n'
         '                )\n'
         '            }\n'
         '            throw CancellationError()',
         '                    code: "SEAL-CERT-241"\n'
         '                )\n'
         '            }\n'
         '            throw CancellationError()',
         "R67: 撤销后取消签名必须留痕（SEAL-CERT-240）"),
        # 追加后果时把 code 换掉：按钮动作跟着变（`InstallFailureActionPolicy` 按 code 判定）。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            recovery: failure.recovery,\n            code: failure.code",
         "            recovery: failure.recovery,\n            code: \"SEAL-CERT-241\"",
         "R67: 追加后果时必须**保留原 code / recovery** —— `InstallFailureActionPolicy` "),
        # 批量续签逐项失败又变回「只推 UI 事件」。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         '            code: "SEAL-RENEW-030"',
         '            code: "SEAL-RENEW-031"',
         "R67: 批量续签的**逐项失败**必须写日志（原来只推 UI 事件 ⇒ 真机上"),
        # dump 失败又不带尝试次数（退回「直接抛底层错误」）。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "                    throw DumpProfilesFailure(attempts: attempt, underlying: error)",
         "                    throw error",
         "R67: `dumpProfiles` 重试耗尽时必须把**真实尝试次数**带回调用方、并写进摘要 —— "),
        # 把无效杠杆加回安装后验证：`Install.resetProvider()` 清不掉 Rust 的 RSD 会话缓存，
        # 却会造成「死连接场景已经处理过」的错觉，让人不再去查真因。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        for _ in 0..<8 {",
         "        Install.resetProvider()\n        for _ in 0..<8 {",
         "R67: 安装后验证里不得再出现折叠 `nil` 的 `lookupApp`（会把「查询失败」读成「没装」），"),
        # 去掉阳性对照：通道不可信会被写成「没装上」，用户去重装一个其实装好的 App。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        let positiveControl = await probeInstalled(\n"
         "            bundleID: Bundle.main.bundleIdentifier ?? \"\"\n"
         "        )",
         "        let positiveControl = ProfileReclaimPolicy.InstallProbe.installed",
         "R67: 8 轮都没查到时必须做**阳性对照**（拿 Seal 自己问）—— 没有对照，"),
        # `707b` 从 `acknowledgeCodes` 里拿掉：落回「重新安装」兜底，用户白重装一次。
        ("Seal/Core/Installation/InstallChannelDiagnostic.swift",
         '        "SEAL-INSTALL-707b",   // 安装后无法验证（通道不可信）：重装解决不了，先修通道\n',
         "",
         "R67: 「无法验证」必须是独立错误码（`707b`）并落进 `acknowledgeCodes` —— "),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            let freshSession = { (label: String) async -> ALTAppleAPISession? in\n",
         "",
         "R43: `prepare` 之后必须**重建会话**"),
        # ── R44：阳性对照的判别性诊断（2026-09-19）──
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "            for sample in [\"com.apple.Preferences\", \"com.apple.mobilesafari\"] {\n",
         "",
         "R44: 阳性对照失败时必须输出**判别性诊断**"),
        # ── R58：阳性对照失败的诊断必须带耗时（2026-09-20 真机）──
        # 去掉耗时：日志里「超时」与「抛错」又分不开了。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         'String(format: "(%.1fs)", seconds)',
         "",
         "R58: 阳性对照失败时必须输出**带耗时的**探测结果"),
        # ── R58b：TimedProbe 必须显式遵循 CustomStringConvertible（2026-09-20 真机）──
        # 去掉遵循：插值走合成的 memberwise 描述 ⇒ 日志里打出原始结构体并被截断 ✗。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "struct TimedProbe: CustomStringConvertible",
         "struct TimedProbe",
         "R58b: `TimedProbe` 必须显式遵循 `CustomStringConvertible`"),
        # ── R59：QQ 加群的两条路径（2026-09-20）──
        # 删掉短链兜底：没装 QQ 的用户点进去没有任何反应。
        ("Seal/Features/Settings/SealCommunityView.swift",
         "private let qqJoinURL",
         "private let qqFallbackRemoved",
         "R59: 「加入 QQ 群」必须保留**两条路径**"),
        # ── R60：发布正文只取当前版本一节（2026-09-20）──
        # 换回 `cat` 整个文件：更新弹窗会列出所有历史版本（含内部术语）。
        # ⚠️ 锚点是**两条 shell 行**（含续行反斜杠）✗ —— 在它区间里插东西会失配，
        #    改这段时把锚点一起更新 ✓。
        (".github/workflows/ios.yml",
         "          NOTES=\"$(awk '/^# /{ if (found) exit; found=1 } found' RELEASE_NOTES.md \\\n"
         "            | sed -e '/^---[[:space:]]*$/d' -e 's/[[:space:]]*$//' | cat -s)\"",
         '          NOTES="$(cat RELEASE_NOTES.md)"',
         "R60: 发布正文必须**只取第一个版本一节**"),
        # ── R60b：发布说明的第一个版本必须是最高的（2026-09-20）──
        # 把**第一个** `# ` 标题降级成 `## `：它就不再被 `^# (\d+)` 认作版本标题 ✗
        # ⇒ 解析出的「第一个版本」变成 1.1.16 ≠ 最高版本 ⇒ R60b 失败 ✓。
        #
        # ⚠️ 锚点**故意只写 `# `**（不带版本号、不带标题文案）✗ ——
        # 第一版我写成 `# 1.2.0：修好「签大包时 Seal 被系统杀掉」` ✗，
        # 结果**当天就把标题改了两次**（→「优化部分应用无法签名」→ 去掉全角冒号）✗✗
        # ⇒ CI 报 `Mutation anchor missing` ✗（本地那次 PASS 是在改标题**之前**跑的 ✗）。
        # ⇒ **发布说明的标题每次发版都会改** ✓ ⇒ 锚点绝不能依赖它 ✓。
        ("RELEASE_NOTES.md",
         "# ",
         "## ",
         "R60b: `RELEASE_NOTES.md` 的**第一节版本必须等于 `MARKETING_VERSION`**"),
        # ── R61：就绪探测必须用**短预算**、且**便宜判据在前**（2026-09-20 真机，构建 184）──
        # ① 把**就绪探测**改回默认的 15 秒预算（= 上游写法）⇒ 每轮白等 15 秒、
        #    36 轮 ≈ 9 分钟 ⇒ R61③ 失败 ✓。
        #    ⚠️ 锚点写**完整调用**（含 `try` 与参数）✓ —— 只写 `getFirstDevice(` 会先命中
        #    别处，且读起来不知道改的是哪个调用点 ✗。
        #    ⚠️ `replace(old, new, 1)` 只改**第一处** ✓ —— 文件里第一处正是 `ready()` ✓
        #    （`fetchUDIDDetailed()` 在它后面）⇒ ③ 会因 `ready_body` 里没有短预算而失败 ✓。
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "try Device.getFirstDevice(timeoutMs: MuxerConstants.probeDeviceFetchTimeoutMs)",
         "try Device.getFirstDevice()",
         "R61③: `ready()` / `fetchUDIDDetailed()` 必须显式传**短预算** ✗"),
        # ② **只把预算改短、没改顺序**（探测仍无条件跑在便宜判据之前）⇒
        #    ③ 照样绿（预算确实短了），但「隧道没通」这条最坏路径每轮仍要多付一轮探测 ⇒
        #    R61④ 失败 ✓。**这条专门证明 ④ 不是空转** ✓
        #    （否则「只查短预算」的写法能把上游顺序一起骗过去 ✗）。
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "        guard deviceConnection, Heartbeat.lastBeatSuccessful, "
         "Muxer.started, Muxer.usbmuxdReady else {",
         "        _ = try Device.getFirstDevice(timeoutMs: MuxerConstants.probeDeviceFetchTimeoutMs)\n"
         "        guard deviceConnection, Heartbeat.lastBeatSuccessful, "
         "Muxer.started, Muxer.usbmuxdReady else {",
         "R61④: `ready()` 里便宜判据必须在 `getFirstDevice()` **之前** ✗"),
        # ── R45：重签前的分界日志（2026-09-19）──
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "签名：开始重签（逐 Mach-O 串行）",
         "签名：重签开始（分界日志已删）",
         "R45: 重签前必须有「分界日志」"),
        # ── R46：签名器逐 bundle 诊断必须打开（2026-09-19）──
        # ⚠️ **已随 `Vendor/rork-sign` 删除**（2026-09-19）✗ —— 断言与锚点的对象都是
        # `Seal/Infrastructure/Signing/RorkAppSigner.swift`，那个文件已删 ✓。
        # 🔴 **知识留档**：换签名器后「死在哪个 bundle」**看不出来了** ✗ ——
        # 上游 `SideSign` 的 `verboseLog` 走 `print`（进不了 Seal 的导出日志 ✗），
        # `signApp(progress:)` 只有计数、没有回调 ✓ ⇒ 真机回归时靠「日志戛然而止」推断 ✓。
        # ── R47：Bundle ID 报错要说清是 Apple 的规定（2026-09-19）──
        ("Seal/Core/Signing/BundleIDPolicy.swift",
         "Apple 规定", 
         "Seal 规定", 
         "R47: Bundle ID 的报错必须说清「这是 Apple 的规定」"),
        # ── R48：签名器诊断必须过滤（2026-09-19）──
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "static func isUsefulSigningDiagnostic(",
         "static func isUsefulSigningDiagnosticREMOVED(", 
         "R48: 签名器诊断的**过滤规则**必须保留"),
        # ── R49：判 Mach-O 不许整块读入（2026-09-19）──
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "guard var data = try? Data(contentsOf: machOURL) else { return }",
         "guard var data = try? Data(contentsOf: machOURL, options: .mappedIfSafe) else { return }",
         "R49: `rewriteExecutablePathReferences` 会**原地改写**这份 Data"),
        # ── R50：会被**原地改写**的 Data 绝不许 mmap（2026-09-19 真机 SIGBUS）──
        # ⚠️ **已随 `Vendor/rork-sign` 删除**（2026-09-19）✗ ⇒ **判据改由 R57 承接** ✓
        #（同一条「mmap 读 + 复制后改」现在钉在上游 `CodeSignKit` 上 ✓）。
        #
        # ── R52：签名器 FairPlay 补丁（2026-09-19）──
        # ⚠️ **已随 `Vendor/rork-sign` 删除**（2026-09-19）✗ ——
        # 🔴 **但这是换签名器引入的「最高严重级」已知风险** ✗：
        #   `CodeSignKit/MachOParser.swift:555` 只有「读 cryptid」、**没有清零** ✓，
        #   `SideSign` / `SideStore` 也完全不处理 ✗ ⇒ **可能「装完启动崩」** ✗✗。
        # ⇒ 真机回归**必须专门验证「装完能不能启动」** ✓；
        #    若真的启动崩，把那个补丁移植到 `CodeSignKit` ✓
        #   （原型见 `Vendor/rork-sign` 的历史提交 `b548021` ✓）。
        #
        # ── R57：上游签名内核的内存策略（2026-09-19，承接 R50）──
        # 改成整块读 ⇒ 抖音签名的内存峰值回到 2.11 GB ⇒ jetsam 批量杀后台 ✗。
        ("Vendor/CodeSignKit/Sources/MachOParser.swift",
         "Data(contentsOf: execURL, options: .mappedIfSafe)",
         "Data(contentsOf: execURL)",
         "R57: 上游 `CodeSignKit/MachOParser` 必须**用 mmap 读**"),
        # ── R53：分块预扫描必须在整块读之前（2026-09-19）──
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "        guard containsBytes(rpathNeedle, in: machOURL) else { return }\n",
         "",
         "R53: `rewriteExecutablePathReferences` 必须先**分块预扫描**"),
        # ── R54：ios.yml 触发路径必须覆盖整个 Vendor（2026-09-19）──
        (".github/workflows/ios.yml",
         '      - "Vendor/**"',
         '      - "Vendor/Minimuxer/**"',
         "R54: `ios.yml` 的 push 触发路径必须覆盖整个 `Vendor/**`"),
        # ── R55：身份读取必须走 MachOParser（2026-09-19）──
        ("Seal/Infrastructure/Renewal/AppBundleSigningIdentityReader.swift",
         "try? MachOParser(url: executableURL)",
         "try? RorkSigner.checkMachOCodeSignatures(at: executableURL)",
         "R55: 签名身份读取必须走上游 `MachOParser`（mmap ✓）"),
        # ── R40：只允许明确的凭据拒绝码标失效（2026-10-21）──
        # 恢复宽泛 102 前缀：102c 限流/模糊状态、102e 设备握手都会被误判为密码错误。
        ("Seal/Core/Accounts/AppleServiceFailurePolicy.swift",
         "        if explicitCredentialRejectionCodes.contains(code) { return .credentialsRejected }\n",
         "        if code.hasPrefix(\"SEAL-AUTH-102\") { return .credentialsRejected }\n",
         "R40: 账号失效判定必须使用明确凭据拒绝码集合"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                condition: .authenticationHandshakeRejected,\n",
         "                condition: .credentialsRejected,\n",
         "R40: 102e 必须保留设备环境握手语义"),
        # ── R41：拆出各段耗时（2026-09-19）──
        # 把日志里「改写」那一段删掉：四段又只剩三段，定位能力退化。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "prepared.rewriteSeconds",
         "",
         "R41: `prepare` 的耗时必须**拆到每一段**"),
        # 去掉 1100 的专门文案：又落回「没有返回明确失败原因」，
        # 用户不知道账号可能已经被清空、需要立刻重新创建一张证书。
        ("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
         "            if ApplePortalSigningService.isSessionExpiredError(error) {\n"
         "                throw Self.failure(\n"
         "                    title: \"新证书没有创建成功\",",
         "            if false {\n"
         "                throw Self.failure(\n"
         "                    title: \"新证书没有创建成功\",",
         "R30: 证书创建遇 1100 的文案必须写明"),
        # 把结算单测改名：证明「单测文件里有这几个字」的断言真的会红。
        ("SealTests/Renewal/RefreshQueueStoreTests.swift",
         "    func recoverInterruptedSettlesItemsThatAlreadyHaveAResult() async throws {",
         "    func recoverInterruptedSettlesItemsThatAlreadyHaveAResultRenamed() async throws {",
         "R17: settling instead of downgrading needs real unit tests"),
        ("SealTests/Maintenance/AppMaintenanceJobTests.swift",
         "            ipaRelativePath: \"Apps/\\(appID.uuidString)/Original.ipa\",\n            signedArtifactStatus: signedArtifactStatus,",
         "            signedArtifactStatus: signedArtifactStatus,\n            ipaRelativePath: \"Apps/\\(appID.uuidString)/Original.ipa\",",
         "R09: AppRecord call-site labels must follow the declaration order"),
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "                    selectedCertificateSerialNumber: nil,\n                    forceResign: true,",
         "                    forceResign: true,\n                    selectedCertificateSerialNumber: nil,",
         "R09: signAndInstall call-site labels must follow the declaration order"),
        ("Seal/Core/Signing/InstallStageBridge.swift",
         "uploadProgress > uploadCompletionSentinel",
         "uploadProgress >= uploadCompletionSentinel",
         "R10: 1.0 means 'upload finished', not 'installing'"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                onProgress: bridgedInstallProgress(\n                    app: app,\n                    broadcastsInstallStage: broadcastsInstallStage,\n                    progress: progress,\n                    onInstallProgress: onInstallProgress\n                )",
         "                onProgress: onInstallProgress",
         "R10: the ordinary-app install path is the one that used to stall"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "                await progress(SigningStageUpdate(stage: .installing, subject: subject))\n            }\n            await onInstallProgress(installProgress)",
         "                _ = progress\n            }\n            await onInstallProgress(installProgress)",
         "R10: the bridge must actually emit .installing"),
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "                    onInstallProgress: { installProgress in",
         "                    onInstallProgressUnused: { installProgress in",
         "R10: batch renewal must subscribe to the upload percentage"),
        # 把新事件「收编」回旧事件：编译通过、事件流还在，但抽屉重新变成没有分母的黑盒。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "                            .appInstallProgress(\n                                index: offset + 1,\n                                total: total,\n                                app: latestApp,\n                                progress: installProgress\n                            )",
         "                            .appProgress(\n                                index: offset + 1,\n                                total: total,\n                                app: latestApp,\n                                stage: .pushing\n                            )",
         "R10: batch renewal must forward the real upload percentage"),
        ("Seal/Features/Apps/BatchRefreshView.swift",
         "        SealDrawer(title: drawerTitle, showsFooter: true) {",
         "        SealDrawer(title: drawerTitle, showsFooter: !isRunning) {",
         "R10: hiding the footer while running removes the only way out of a stuck run"),
        ("Seal/Features/Apps/SigningProgressView.swift",
         "        SealDrawer(title: title, showsFooter: true) {",
         "        SealDrawer(title: title, showsFooter: !isRunning) {",
         "R10: hiding the footer while running removes the only way out of a stuck run"),
        # 把 `.inactive` 改回「放弃」= 原样重演 2026-09-16 的「永久停在 93%」。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "        case .inactive:\n            return .waitForForeground",
         "        case .inactive:\n            return .standDown",
         "R10: .inactive is a transient blur"),
        # 把 `.background` 也接上转场：后台状态下 `suspend` 不一定生效（进程本来就不在前台），
        # 而 `.standDown` 这条路径承担的是「等用户回来、等不到就强杀」。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "        case .background:\n            return .standDown",
         "        case .background:\n            return .triggerTransition",
         "R10: only a real background transition means the user left"),
        # `.inactive` 等够 3 秒改成直接放弃等待：控制中心一遮挡就会走到 exit(0)，
        # 在用户还在前台时把进程杀掉，安装永远完不成。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "                inactiveRounds += 1\n"
         '                await log(logStore, "Seal 自替换：当前为瞬时失焦，等待回到前台")\n'
         "                try? await Task.sleep(nanoseconds: inactiveRetryNanoseconds)",
         "                return",
         "R10: .inactive must actually be waited out"),
        # 让 `.standDown` 恢复旧实现那套「立即放弃」：进程既不转场也不退出、永久占着前台，
        # iOS 永远等不到替换时机 —— 这正是 2026-09-16 真机两次自续签都停在 93% 的原因。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "            case .standDown:\n"
         "                guard outcome == .wait else {",
         "            case .standDown:\n"
         "                guard false else {",
         "R10: .standDown must wait for the user to come back, then force exit"),
        # `.standDown` 的等待改成无限：不再是「放弃」，却变成了另一种永久卡住。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "            return waited < backgroundWaitSeconds ? .wait : .act",
         "            return .wait",
         "R10: the background wait must be bounded"),
        # 把等待循环里 `poll` 的结果丢掉：函数还在、单测还在，约束已经失效。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "            let outcome = poll(\n"
         "                for: currentStep,\n"
         "                waited: Date().timeIntervalSince(startedAt),\n"
         "                rounds: inactiveRounds\n"
         "            )",
         "            let outcome = SelfInstallAutoBackground.PollOutcome.wait",
         "R10: the wait loop must route through the tested step/poll functions"),
        # 让「触发转场」的日志排在 `triggerHomeTransition` **之后**：`suspend` 生效即冻结
        # 进程，这行日志就永远出不来 —— 下次真机排查又只剩「一片空白」。
        ("Seal/Features/Apps/SigningProgressView.swift",
         '                await log(logStore, "Seal 自替换：触发回主屏转场（suspend）")\n'
         "                triggerHomeTransition(app)",
         "                triggerHomeTransition(app)\n"
         '                await log(logStore, "Seal 自替换：触发回主屏转场（suspend）")',
         "R10: the suspend log must be flushed before the process is frozen"),
        # 调用点传 nil = 「回主页」这条链路重新变回静默（只声明依赖不等于接上了）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: logStore)",
         "SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: nil)",
         "R10: both signing paths must trigger the return-home with a real log outlet"),
        # 去掉批量链路的 `.restart` 闸门：`.installing` 重复推送时会排出多个「回主页」任务，
        # 每个都写一遍日志，把真机排查要看的时序淹没。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                if stage == .installing, tick == .restart {",
         "                if stage == .installing {",
         "R10: a repeated .installing push must not spawn a second return-home"),
        # 让等待循环不再走被测过的 step()：函数还在，约束已经失效。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "            let currentStep = step(for: app.applicationState)",
         "            let currentStep = SelfInstallAutoBackground.ReturnHomeStep.triggerTransition",
         "R10: the wait loop must route through the tested step/poll functions"),
        # 重复推送也重置起点 = 「已等待」永远停在 0:0x，比不显示更像卡死。
        ("Seal/Core/Signing/InstallStageTimeline.swift",
         "        return currentStage == .installing ? .keep : .restart",
         "        return currentStage == .installing ? .restart : .restart",
         "R10: repeated .installing pushes must not reset the install clock"),
        # 让单签的「回主页」永不触发：Seal 的替换静默失败（旧版本继续跑）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if stage == .installing,\n               tick == .restart,\n               (subject?.isSeal ?? signingSession?.app.isSeal) == true {",
         "            if stage == .installing,\n               tick == .restart,\n               (subject?.isSeal ?? signingSession?.app.isSeal) == false {",
         "R10: single signing must trigger the return-home from the state layer"),
        # 界面又自己触发一次 = 双重「回主页」（两个转场 + 两个 exit(0) 兜底）。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "                withAnimation(.easeInOut(duration: 0.45)) {\n                    isReturningHome = true\n                }",
         "                withAnimation(.easeInOut(duration: 0.45)) {\n                    isReturningHome = true\n                }\n                SelfInstallAutoBackground.returnToHomeAfterSealUpload()",
         "R10: the view must not trigger the return-home"),
        # 批量链路自己再抄一份规则：漂移不会编译失败，只会让抽屉的计时变成假象。
        ("Seal/Core/Renewal/BatchRefreshSession.swift",
         "        let tick = InstallStageTimeline.tick(entering: stage, currentStage: currentStage)",
         "        let tick = stage == .installing ? InstallStageTimeline.Tick.restart : InstallStageTimeline.Tick.clear",
         "R10: Seal/Core/Renewal/BatchRefreshSession.swift must use the shared install-start rule"),
        # 自替换等待改用「超时就取消工作」：取消信号会传回 Rust 侧，
        # 可能撤销已经下发的 installation_proxy 命令 —— 把「可能还在装」变成「确定装不上」。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "            _ = try await HardTimeout.run(seconds: budget, cancelsWorkOnTimeout: false) {",
         "            _ = try await HardTimeout.run(seconds: budget, cancelsWorkOnTimeout: true) {",
         "R10: the self-replacement wait must stop waiting without cancelling the FFI"),
        # 在别处再裸等一遍 `installation.value` = 重新引入一条没有超时的等待路径。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                try await installation.value\n                return true\n            }",
         "                try await installation.value\n                return true\n            }\n            try await installation.value",
         "R10: installation.value may only be awaited inside the watchdog"),
        # 去掉单飞闸门：91 秒内两笔自替换安装会在同一 Bundle ID 上造出两个 installd。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        guard selfReplacementGate.acquire() else {",
         "        guard true else {",
         "R10: a second concurrent self-replacement install must be refused"),
        # 超时也解锁闸门：底层同步 FFI 很可能还在跑，第二笔就成了并发安装。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "            selfReplacementGate.release(timedOut: Self.mustKeepSelfReplacementGateLocked(error))",
         "            selfReplacementGate.release(timedOut: false)",
         "R10: a timeout must keep the self-replacement gate closed (the FFI is still running)"),
        # 取消不再算「必须保持置位」（退回只判超时）：用户一取消就解锁闸门，
        # 下一笔安装在同一 Bundle ID 上并发提交。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        isTimeoutInstallError(error) || error is CancellationError",
         "        isTimeoutInstallError(error)",
         "R10: a cancellation must keep the self-replacement gate closed too"),
        # 去掉共用心跳里的日志：两条路径同时重新变成「卡住时一片空白」，
        # 无法区分在装和死了。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         '                await self?.log("\\(label)仍在等待：已等待 \\(waited) 秒（installd 安装阶段不回报进度）")',
         "                _ = waited",
         "R10: the install wait needs a heartbeat — installd reports no progress"),
        # 容器不再把日志出口交给安装通道 = 日志通道永远静默（只声明依赖不等于接上了）。
        ("Seal/Application/AppContainer.swift",
         "                logStore: logStore,\n"
         "                operationCoordinator: operationCoordinator\n"
         "            )",
         "                logStore: nil,\n"
         "                operationCoordinator: operationCoordinator\n"
         "            )",
         "R10: AppContainer must hand the install channel a real log store"),
        # 把设备专属符号的定义挪回 `#if !targetEnvironment(simulator)` 里 = 原样重演
        # 2026-09-16 的「模拟器切片缺符号」：`build-package` 照样绿，只有
        # `swift-regression` 红。这条变异同时证明上面的检查确实在检查，而不是空转。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "    private static func isTimeoutInstallError(_ error: Error) -> Bool {\n"
         "        if error is HardTimeout.TimeoutError { return true }\n"
         "        if let failure = error as? ImportFailure,\n"
         "           failure.code == installTimeoutFailure.code {\n"
         "            return true\n"
         "        }\n"
         "        return false\n"
         "    }",
         "    #if !targetEnvironment(simulator)\n"
         "    private static func isTimeoutInstallError(_ error: Error) -> Bool {\n"
         "        if error is HardTimeout.TimeoutError { return true }\n"
         "        if let failure = error as? ImportFailure,\n"
         "           failure.code == installTimeoutFailure.code {\n"
         "            return true\n"
         "        }\n"
         "        return false\n"
         "    }\n"
         "    #endif",
         "Simulator: device-only members"),
        # 把 mutating 调用挪回 `#expect(...)` 里 = 原样重演 2026-09-16 的
        # `cannot use mutating member on immutable value: '$0' is immutable`
        # （同样只在 `swift-regression` 红）。
        ("SealTests/Installation/SelfReplacementInstallGateTests.swift",
         "        #expect(first)",
         "        #expect(gate.acquire())",
         "#expect must not call a mutating method"),
        # 把 `Set(keepMap.keys)` 写回 `Set(keepMaps.first?.keys ?? [])`：原样重演
        # `cannot convert value of type '[Any]' to expected argument type
        # 'Dictionary<String, String>.Keys'`（同样只在 `swift-regression` 红）。
        ("SealTests/Maintenance/AppMaintenanceJobTests.swift",
         "        let keptKeys = Set(keepMap.keys)",
         "        let keptKeys = Set(keepMaps.first?.keys ?? [])",
         "`?? []` after .keys/.values cannot type-check"),
        # 把带插值的注释参数换回 `String` 变量：原样重演 2026-09-21 的
        # `cannot convert value of type 'String' to expected argument type 'Comment?'`
        # （同样只在 `swift-regression` 红，一轮白等 4.5 分钟）。
        ("SealTests/Pairing/PairingStoreTests.swift",
         r'                "缺少 \(key) 时不应判定为完整的 Lockdown 配对文件"',
         "                key",
         "#expect must not pass a bare identifier as its comment"),
        # ── R64：批量续签的轨道必须复用共用视图、且计数真的接上（2026-09-21）──
        # 2026-10-04 并行 UI：headline 改为总进度条 + 阶段分布，不再用 SigningStageTrack。
        # 旧的变异锚点（①）已 obsolete，删除；R64 的断言已同步允许 totalProgress。
        # ② 批量调用点不再转发计数 ⇒ 界面上完全看不出来（轨道只是慢一点），
        #    正是「只声明依赖不等于接上了」那一类 ⇒ 必须报红 ✓。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "onWorkUnits: { units in",
         "onWorkUnitsDeprecated: { units in",
         "R64: 批量链路必须把阶段内的可数进度转成 `.appWorkUnits` 事件"),
        # ③ 批量自己另写一份采信规则（丢掉共用判据）⇒ 两处会漂移 ✓ 报红。
        ("Seal/Core/Renewal/BatchRefreshSession.swift",
         "        guard SigningWorkUnits.shouldAccept(units, over: workUnits) else { return }",
         "        if units.done < 0 { return }",
         "R64: 批量采信计数必须走共用的 `SigningWorkUnits.shouldAccept`"),
        # ④ 每阶段起点不再记录 ⇒ 轨道格内的爬动恒从 0 秒开始，整条轨道钉在地板上 ✓ 报红。
        ("Seal/Core/Renewal/BatchRefreshSession.swift",
         "            stageStartedAt = now",
         "            stageStartedAt = nil",
         "R64: `advanceStage` 必须记 `stageStartedAt`"),
        # ── R65：全部应用按实际能力共享，只有不兼容扩展独立 ──
        ("Seal/Core/Signing/AppExtensionProfileStrategy.swift",
         "static func defaultFor(isSeal _: Bool, isLiveContainer _: Bool) -> Self {\n        .sharedMainProfile",
         "static func defaultFor(isSeal _: Bool, isLiveContainer _: Bool) -> Self {\n        .independentProfiles",
         "R65①: 全部应用默认共享"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                extensionProfileStrategy: .sharedMainProfile,\n                appName: app.displayName,",
         "                extensionProfileStrategy: app.effectiveExtensionProfileStrategy,\n                appName: app.displayName,",
         "R65①: 全部应用默认共享"),
        ("Seal/Core/Signing/AppExtensionProfileStrategy.swift",
         "return [originalMainBundleID: mappedMainBundleID]",
         "return mappings",
         "R65②: 共享策略只创建主 App ID"),
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func missingLegacyExtensionStrategyDoesNotBlockProfileOnlyRenewal()",
         "func legacyStrategyBypassTest()",
         "R65⑧: 不强制依赖旧策略记录"),
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "targetBundleIdentifiers.count == app.extensions.count + 1",
         "targetBundleIdentifiers.count == app.extensions.count",
         "R65⑧: 不强制依赖旧策略记录"),
        ("Seal/Core/Renewal/ProfileOnlyRenewalRecordUpdater.swift",
         "signedBundleIdentifier: bundleIdentifier,",
         "signedBundleIdentifier: binding.bundleIdentifier,",
         "R65⑨: 共享描述文件续签后仍必须为每个实际目标保留独立记录键"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            detectedIndependentBundleIdentifiers = AppExtensionProfileStrategy.independentBundleIdentifiers(\n"
         "                mainBundleID: mappedMainBundleID,\n"
         "                entitlementsByBundleID: entitlementsByBundleID,\n"
         "                entitlementValuesByBundleID: entitlementValuesByBundleID,\n"
         "                expectedBundleIdentifiers: expectedBundleIdentifiers\n"
         "            )",
         "            detectedIndependentBundleIdentifiers = []",
         "R65⑤: 只有不兼容扩展才单独申请 App ID"),
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "let expectedProfileCount = 1 + preparation.independentExtensionBundleIdentifiers.count",
         "let expectedProfileCount = 1",
         "R65⑦: 续签应根据 IPA 实际能力共享可共享扩展"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "app.extensionProfileStrategy = result.extensionProfileStrategy",
         "app.extensionProfileStrategy = nil",
         "R65⑩: 实际扩展分配策略必须落回签名记录"),
        ("SealTests/Signing/AppExtensionProfileStrategyTests.swift",
         "func ordinaryAppWithExtensionsUsesTheSharedDefault()",
         "func ordinaryAppWithExtensionsUsesTheLegacyDefault()",
         "R65⑪: 必须覆盖默认策略、共享阻塞和共享描述文件的能力降级范围"),
        ("SealTests/Signing/AppExtensionProfileStrategyTests.swift",
         "func sharedProfileBlockerReportsTheFirstUncoveredExtensionDeterministically()",
         "func sharedProfileBlockerLegacy()",
         "R65⑪: 必须覆盖默认策略、共享阻塞和共享描述文件的能力降级范围"),
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func missingExtensionEntitlementRecordIsRebuiltWithoutFullResigning()",
         "func legacyExtensionEntitlementTest()",
         "R65⑫: 共享续签支持从旧记录恢复目标能力"),
        ("Seal/Features/Apps/AppSigningSheet.swift",
         "        return presentation.primaryAction",
         "        presentation.primaryAction",
         "Swift compile: primaryActionTitle 必须显式 return String"),
        # ── R68：续签的账号判据只能有一份，且必须识别悬空引用（2026-09-24 构建 34 真机）──
        # ①a 单项续签退回「直接采用记录里的 UUID」⇒ 悬空引用原样进签名链路 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        let resolution = RenewalAccountResolver.resolve(\n"
         "            recordedAccountID: app.accountID,\n"
         "            recordedTeamID: app.signingTeamID,\n"
         "            accounts: accounts,\n"
         "            overrideAccountID: overrideAccountID,\n"
         "            fallbackAccountID: activeAccountID\n"
         "        )",
         "        let resolution = RenewalAccountResolver.Resolution"
         ".resolved(app.accountID ?? activeAccountID ?? UUID())",
         "R68①: 续签账号解析必须"),
        # ①b `beginSigning` 退回 `(isRenewal ? app.accountID : nil) ?? accountID` 的语义
        #    ⇒ 悬空 UUID 短路掉 `??` 兜底，用户在抽屉里手选的账号也被忽略 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            let resolution = RenewalAccountResolver.resolve(\n"
         "                recordedAccountID: app.accountID,\n"
         "                recordedTeamID: app.signingTeamID,\n"
         "                accounts: accounts,\n"
         "                fallbackAccountID: accountID\n"
         "            )",
         "            let resolution = RenewalAccountResolver.Resolution"
         ".resolved(app.accountID ?? accountID)",
         "R68①: 续签账号解析必须"),
        # ①c 批量续签退回 `app.accountID ?? fallbackAccountID` ⇒ 批量里这个应用必然失败 ✓ 报红。
        ("Seal/Core/Renewal/RefreshPlanner.swift",
         "                let resolution = RenewalAccountResolver.resolve(\n"
         "                    recordedAccountID: app.accountID,\n"
         "                    recordedTeamID: app.signingTeamID,\n"
         "                    accounts: accounts,\n"
         "                    fallbackAccountID: fallbackAccountID\n"
         "                )",
         "                let resolution = RenewalAccountResolver.Resolution"
         ".resolved(app.accountID ?? fallbackAccountID ?? UUID())",
         "R68①: 续签账号解析必须"),
        # ③ 解析器重新「信任记录的 UUID」、不回账号库核对 ⇒ 悬空引用又变成合法结果 ✓ 报红。
        ("Seal/Core/Accounts/RenewalAccountResolver.swift",
         "        if let recordedAccountID,\n"
         "           let recorded = accounts.first(where: { $0.id == recordedAccountID }) {\n"
         "            return AccountAvailabilityPolicy.isSelectable(recorded)\n"
         "                ? .resolved(recorded.id)\n"
         "                : .recordedAccountNeedsVerification(recorded.id)\n"
         "        }",
         "        if let recordedAccountID {\n"
         "            return .resolved(recordedAccountID)\n"
         "        }",
         "R68③: 解析器必须真的回账号库核对"),
        # ③b 有 Team 信息却匹配不上时静默换 Team（而不是拒绝）⇒ Keychain / App Group 失配 ✓ 报红。
        ("Seal/Core/Accounts/RenewalAccountResolver.swift",
         "        if hasTeam {\n            return .recordedAccountMissing(recordedTeamID: team)\n        }",
         "        if hasTeam {\n            return .resolved(selectable[0].id)\n        }",
         "R68③: 解析器必须真的回账号库核对"),
        # ④ 同 Team 回退又只给 `isSeal` 开小灶 ⇒ 普通应用永远匹配不到 ✓ 报红。
        ("Seal/Core/Accounts/RenewalAccountResolver.swift",
         "               $0.teamID.caseInsensitiveCompare(team) == .orderedSame",
         "               $0.isSeal && $0.teamID.caseInsensitiveCompare(team) == .orderedSame",
         "R68④: 同 Team 回退必须对所有应用生效"),
        # ⑤ 去掉「一个可用账号都没有」的显式出口 ⇒ 落到「随便挑一个」 ✓ 报红。
        ("Seal/Core/Accounts/RenewalAccountResolver.swift",
         "        guard selectable.isEmpty == false else { return .noSelectableAccount }",
         "        if selectable.isEmpty { return .resolved(UUID()) }",
         "R68⑤: 账号库为空"),
        # ⑥a 其中一条失败出口不再留痕 ⇒ 真机上「点了续签什么都没发生」又查不到原因 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                await logAccountResolutionFailure(\n"
         "                    app: app,\n"
         "                    code: \"SEAL-AUTH-104b\",\n"
         "                    detail: \"解析出的账号已不可用\"\n"
         "                )",
         "                _ = \"SEAL-AUTH-104b\"",
         "R68⑥: 续签被拒的"),
        # ⑥b 两个新码之一改名 ⇒ 「需重新验证」与「找不到原账号」的下一步动作又分不开了 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                code: \"SEAL-AUTH-104f\",",
         "                code: \"SEAL-AUTH-104x\",",
         "R68⑥: 「记录账号需重新验证」"),
        # ⑦a 界面不再与判据同源（自己另算一份）✓ 报红。
        ("Seal/Features/Apps/InstalledAppActionSheet.swift",
         "        RenewalAccountResolver.resolve(\n"
         "            recordedAccountID: app.accountID,\n"
         "            recordedTeamID: app.signingTeamID,\n"
         "            accounts: viewModel.accounts\n"
         "        )",
         "        RenewalAccountResolver.Resolution.noSelectableAccount",
         "R68⑦: 界面显示必须与续签判据同源"),
        # ⑦b 界面退回「按记录 UUID 反查」⇒ 显示「未记录·自动选择」而行为是拒绝 ✓ 报红。
        ("Seal/Features/Apps/InstalledAppActionSheet.swift",
         "            if let account = viewModel.accounts.first(where: { $0.id == id }) {",
         "            if let account = viewModel.accounts.first(where: { $0.id == app.accountID }) {",
         "R68⑦: 界面显示必须与续签判据同源"),
        # ⑧ 关键单测被改名/删掉 ⇒ 悬空引用这条不变量没人守 ✓ 报红。
        ("SealTests/Accounts/RenewalAccountResolverTests.swift",
         "func resolvesToSameTeamAccountWhenRecordedAccountWasDeleted()",
         "func resolvesToSameTeamAccountLegacy()",
         "R68⑧: 解析器的关键单测必须仍在"),
        # ③b 把「空表」guard 挪回**最前面**（= 构建 35 第一次 run 的真实退化）
        #    ⇒ 记录账号判定被它抢先 ⇒ 「需重新验证」被短路成「没有可用账号」✓ 报红。
        #    ⚠️ 变异只做一次 replace，所以用「在 `let selectable` 后面**插入**一行 guard」的形态：
        #    此时文件里有两处 guard，`find()` 取到**前面那处** ⇒ 顺序断言必红 ✓。
        ("Seal/Core/Accounts/RenewalAccountResolver.swift",
         "        let selectable = accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }\n",
         "        let selectable = accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }\n"
         "        guard selectable.isEmpty == false else { return .noSelectableAccount }\n",
         "R68③b: 「记录账号是否存在」的判定必须排在"),
        # ── R69：最低支持 = iOS 17.4（禁止 16.0–17.3.1，2026-09-24 用户指令）──
        # ① 某个 target 落回 17.0 ⇒ 计数从 8 变 7 ✓ 报红（覆盖「漏改一处」这个真实退化）。
        #    ⚠️ `replace(..., 1)` 只改**第一处**，所以断言必须用计数才抓得到。
        #    ⚠️ 期望文案必须与上面 `check(...)` 的原文一致 —— 变异检查是按**字符串**匹配
        #    报错信息的（2026-10-16 改这两个字符串时漏同步过一次，CI 报
        #    `Guard failed mutation check: R69①`）。
        ("project.yml",
         '    deploymentTarget: "17.4"',
         '    deploymentTarget: "17.0"',
         "R69①: `project.yml` 的 9 处部署目标必须全是 17.4"),
        # ② 项目级 xcconfig 落回 17.0 ⇒ 与 project.yml 不一致 ✓ 报红。
        ("Config/Base.xcconfig",
         "IPHONEOS_DEPLOYMENT_TARGET = 17.4",
         "IPHONEOS_DEPLOYMENT_TARGET = 17.0",
         "R69②: `Config/Base.xcconfig` 的"),
        # ③a/③b/③c 三份 workflow 的断言各落回 17.0 ⇒ 任一漏改即红。
        (".github/workflows/ios.yml",
         'test "$SEAL_TARGET" = "17.4"',
         'test "$SEAL_TARGET" = "17.0"',
         "R69③: 三份 workflow 的部署目标断言"),
        (".github/workflows/ios-fast.yml",
         'test "$TARGET" = "17.4"',
         'test "$TARGET" = "17.0"',
         "R69③: 三份 workflow 的部署目标断言"),
        (".github/workflows/ios-release.yml",
         'test "$TARGET" = "17.4"',
         'test "$TARGET" = "17.0"',
         "R69③: 三份 workflow 的部署目标断言"),
        # ④a 「最低支持」退回 17.0 ⇒ 界面与门槛又不一致 ✓ 报红。
        ("Seal/Features/Settings/AboutView.swift",
         'infoRow("最低支持", "iOS 17.4")',
         'infoRow("最低支持", "iOS 17.0")',
         "R69④: 界面必须说清"),
        # ④b 文案退回「17.0–17.3.1 改用本机配对」的旧承诺 ✓ 报红。
        ("Seal/Features/Settings/PairingSettingsView.swift",
         "Seal 仅支持 iOS 17.4 及以上。",
         "iOS 17.0–17.3.1 会改用「本机配对」",
         "R69④: 界面必须说清"),
        # ⑤ 把 Lockdown 分流改成「一律远程配对」= 变相删掉 Lockdown 通道 ✓ 报红。
        ("Tools/SealPairingAssistant/patch_upstream.py",
         "Some(false) => PairingMode::Lockdown",
         "Some(false) => PairingMode::RemotePairing",
         "R69⑤: 配对助手的"),
        # ── R70：悬空绑定不得用裸 UUID 比较拦下续签（2026-09-25 构建 37 真机）──
        # ① 悬空分流退回「裸比较」⇒ R70① 报红（这正是真机上线时的形态）。
        #    ⚠️ 缩进是 12 空格：R81 把这段包进了 `if let boundAccountID = app.accountID {`
        #    （`accountID` 缺失也是合法状态，见 R81）—— 改缩进时要同步这里。
        ("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift",
         "            if boundAccountID != account.id {",
         "            if boundAccountID == account.id {",
         "R70①: `validateAccountAndTeam` 必须按"),
        # ② 缺省值改成 `?? false` ⇒ 未提供账号库的调用点会静默放行 ⇒ R70② 报红。
        ("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift",
         "knownAccountIDs?.contains(boundAccountID) ?? true",
         "knownAccountIDs?.contains(boundAccountID) ?? false",
         "R70②: `knownAccountIDs` 缺省"),
        # ③ 去掉回退留痕码 ⇒ R70③ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         'code: "SEAL-AUTH-111a"',
         'code: "SEAL-AUTH-111"',
         "R70③: 悬空回退必须能被调用方看见"),
        # ④ `AppsViewModel` 漏传账号库 ⇒ R70④ 报红（覆盖「漏改一处」这个真实退化）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                    knownAccountIDs: Set(accounts.map(\\.id))\n",
         "",
         "R70④: 四处调用点"),
        # ⑤ 反转第一处（Seal 分支）Team 判据 ⇒ 计数从 2 变 1 ⇒ R70⑤ 报红。
        ("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift",
         "            guard teamID.caseInsensitiveCompare(account.teamID) == .orderedSame else {",
         "            guard teamID.caseInsensitiveCompare(account.teamID) != .orderedSame else {",
         "R70⑤: 悬空回退之后"),
        # ── R71：已安装列表设备核验 ＋ 安装重试路径（2026-09-25 审查项 P1/P2/P4）──
        # ①a 把无效的「重置 Install provider」加回设备核验路径 ⇒ R71① 报红。
        ("Seal/Features/Apps/InstalledAppDeviceVerifier.swift",
         "            return try Minimuxer.isAppInstalled(bundleId: identifier)",
         "            Install.resetProvider()\n"
         "            return try Minimuxer.isAppInstalled(bundleId: identifier)",
         "R71①: `InstalledAppDeviceVerifier` 与"),
        # ①b 加回安装重试路径 ⇒ R71① 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                // 而且本函数的文档注释指出「若会话在两段之间被重建，installd 报",
         "                Install.resetProvider()\n"
         "                // 而且本函数的文档注释指出「若会话在两段之间被重建，installd 报",
         "R71①: `InstalledAppDeviceVerifier` 与"),
        # ② 默认值改回 `true` ⇒ R71② 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "    func refreshInstalledApps(\n        userInitiated: Bool = false,",
         "    func refreshInstalledApps(\n        userInitiated: Bool = true,",
         "R71②: `refreshInstalledApps` 的"),
        # ③ 退回「边问边删」⇒ R71③ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                    if existsOnDevice == false {\n"
         "                        missingOnDevice.append(app)\n"
         "                    }",
         "                    if existsOnDevice == false {\n"
         "                        mutations.append(await delete(app, refreshAfterDeletion: false))\n"
         "                    }",
         "R71③: `reconcileInstalledAppsWithDevice` 必须"),
        # ── R72：把「无条件读运行中 Seal 签名者」改回 `isSeal ? … : nil` ⇒ R72① 报红 ──
        # ⚠️ `expected` 必须是**被破坏那条 check 的消息前缀**（匹配用 `startswith`），
        # 不是描述性文字 —— 写错会得到「Guard failed mutation check」，白跑一整轮。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "        let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()",
         "        let runningIdentity = await isSeal ? SelfAppMetadata.installedIdentitySnapshot() : nil",
         "R72①:"),
        # ── R116：Seal 自更新不能在 MainActor 同步读取 CMS/Mach-O 身份 ──
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            guard let currentSeal = await SelfAppMetadata.installedIdentitySnapshot(),",
         "            guard let currentSeal = SelfAppMetadata.current(includeIcon: false)?.installedIdentity,",
         "R116①:"),
        # ── R73：删掉「候选未落盘」分支的回补调用 ⇒ R73① 报红 ──
        # 缩进 20 空格是**故意的**：`ensureRegistered` 里那两处同类调用是 12 空格，
        # 用 20 空格才能确保 `replace(…, 1)` 命中的是 `.closeAsNotInstalled` 这一处。
        # 锚点只取「调用形式」那一行：`R73①` 断言查的就是它。
        ("Seal/Core/Renewal/SelfAppRegistrar.swift",
         "                    try await reconcileSealRecordFromRunningBundleIfNeeded(",
         "                    // 回补调用被移除（变异）",
         "R73①:"),
        # ── R74：Seal 进了严格保留集合（不再被摘出）⇒ R74① 报红 ──
        #    ⚠️ 2026-10-08：`if let seal …` 后面的 `else` 分支已删（改成纯 `if let`），
        #    锚点从 `} else { … }` 换成当前真实形态（`map.removeValue` 那一行）。
        #    b11b080 改代码时漏同步，而该提交从未跑过 CI ⇒ 一直没暴露。
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "            map.removeValue(forKey: sealBundleID)\n",
         "            map[sealBundleID] = \"\"\n",
         "R74①:"),
        # ── R77：宽限期失效（退回终态关闭）⇒ R77① 报红 ──
        ("Seal/Core/Renewal/SelfReplacementPolicy.swift",
         "            return withinReplacementGrace ? .awaitNextLaunch : .closeAsNotInstalled",
         "            return .closeAsNotInstalled",
         "R77①:"),
    ]
    mutations += [
        # ── R79：覆盖更新（2026-09-25 用户反馈「新导入的话就在待签页」）──
        # ① 候选不再要求「已安装」⇒ 待签名记录也会被当成覆盖目标 ✓ 报红。
        ("Seal/Core/Import/ImportReplacementPolicy.swift",
         "record.isSeal == false, record.belongsInInstalledList",
         "record.isSeal == false, true",
         "Import: 覆盖更新候选必须是已安装的第三方记录"),
        # ② 判据改去比「签名后的身份」⇒ 「同原始包、不同签名身份」的副本会被一并吞掉 ✓ 报红。
        ("Seal/Core/Import/ImportReplacementPolicy.swift",
         "normalizedBundleIdentifier(record.originalBundleIdentifier) == target",
         "normalizedBundleIdentifier(record.mappedBundleIdentifier ?? \"\") == target",
         "Import: 覆盖更新必须按原始 Bundle ID 匹配未重签的包"),
        # ③ 去掉按 id 复核 ⇒ 确认页停留期间目标被换掉也会照着替换 ✓ 报红。
        ("Seal/Core/Import/ImportReplacementPolicy.swift",
         "        guard let candidate = installedReplacementCandidate(for: parsed, in: records),\n"
         "              candidate.id == appID else { return nil }\n"
         "        return candidate",
         "        return installedReplacementCandidate(for: parsed, in: records)",
         "Import: 替换目标必须按 id 复核后才执行"),
        # ④ 覆盖更新不保留签名身份（退回 nil）⇒ 目标 Bundle ID 变了，installd 会并存第二个 App ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "            mappedBundleIdentifier: existing.mappedBundleIdentifier,",
         "            mappedBundleIdentifier: nil,",
         "Overwrite: 覆盖更新必须保留签名身份"),
        # ⑤ 覆盖更新不再复用记录 id ⇒ 记录与文件目录键不一致 ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "            iconRelativePath: files.iconRelativePath ?? existing.iconRelativePath,\n            state: .imported,\n            accountID: existing.accountID,",
         "            iconRelativePath: files.iconRelativePath ?? existing.iconRelativePath,\n            state: .installed,\n            accountID: existing.accountID,",
         "Overwrite: 覆盖更新必须建新的待签名记录"),
        # ⑥ 留着旧版签名产物 ⇒ 「复用已签名包直接安装」会把**旧版本**装回设备 ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "            signedIPARelativePath: nil,\n"
         "            signedIPASHA256: nil,\n"
         "            signedArtifactStatus: nil,\n"
         "            preferredBundleIdentifier: existing.preferredBundleIdentifier,",
         "            signedIPARelativePath: existing.signedIPARelativePath,\n"
         "            signedIPASHA256: existing.signedIPASHA256,\n"
         "            signedArtifactStatus: existing.signedArtifactStatus,\n"
         "            preferredBundleIdentifier: existing.preferredBundleIdentifier,",
         "Overwrite: 覆盖更新必须清空旧版签名产物"),
        # ⑦ `makeRecord` 不再走覆盖更新分支 ⇒ 新代码成死代码，导入又落到待签名页 ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "        if let existing, existing.belongsInInstalledList {\n            return makeInstalledUpdateRecord(",
         "        if false {\n            return makeInstalledUpdateRecord(",
         "Overwrite: 已安装记录必须走覆盖更新分支"),
        # ⑧ 文件目录键不用新 ID ⇒ 覆盖后签名阶段找不到源包 ✓ 报红。
        # 2026-10-09 重设计：覆盖更新必须用 newRecordID。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "            let commitAppID = isPendingUpdate ? newRecordID",
         "            let commitAppID = existing?.id ?? draft.appID",
         "Overwrite: 文件目录键必须与记录 id 一致"),
        # ⑨ 「一律替换」⇒ 毁掉「同一 IPA 导入多个副本」这条刻意保留的路径 ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "            case .newRecord:\n                existing = nil",
         "            case .newRecord:\n"
         "                existing = ImportReplacementPolicy.installedReplacementCandidate(for: draft.parsedIPA, in: records)",
         "Import: 默认提交目标必须仍是新建记录"),
        # ⑩ 重试悄悄变回「新建」⇒ 两条记录争同一个签名身份 ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "        await commit(draft, target: retryTarget)",
         "        await commit(draft, target: .newRecord)",
         "Import: 重试必须沿用用户已确认的提交目标"),
        # ⑪ 去掉 Seal 自更新兜底 ⇒ 导入运行中的 Seal 会新建 `isSeal == false` 的记录 ✓ 报红。
        ("Seal/Application/AppContainer.swift",
         "                runningSealBundleIdentifier: Bundle.main.bundleIdentifier\n",
         "",
         "Import: Seal 自更新必须有「导入的就是运行中的 Seal」兜底"),
        # ⑫ 提交目标不再由确认页决定（恒为新建）⇒ 用户选了覆盖也没用 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        let target: ImportCommitTarget = importReplacementCandidate.map { .replaceInstalled(appID: $0.id) } ?? .newRecord",
         "        let target: ImportCommitTarget = .newRecord",
         "Import: 提交目标必须由确认页的选择决定"),
        # ⑬ 回落不再留痕 ⇒ 「点了覆盖更新却回到待签页」永远查不出原因 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         '                code: "SEAL-IPA-213"',
         '                code: "SEAL-IPA-213x"',
         "Import: 覆盖更新的成功与回落都必须留痕"),
        # ⑭ 确认页去掉「新建副本（不覆盖）」出口 ⇒ 多副本路径在 UI 上无法到达 ✓ 报红。
        #    ⚠️ 2026-10-08：原锚点打的是 `if isOverwriteUpdate {`，但该视图里
        #    **还有第二处**同字符串（另一处缩进不同）⇒ 只替换第一处时断言仍被满足，
        #    变异空转。改锚点「出口文案」本身（全文件唯一）。
        ("Seal/Features/Import/ImportConfirmationView.swift",
         '"新建副本（不覆盖）"',
         '"导入为新条目"',
         "Import: 覆盖更新必须给用户「新建副本」出口"),
        # ⑮ 确认页不再显示覆盖对象 ⇒ 用户看不到「替换哪一条、从哪个版本到哪个版本」✓ 报红。
        ("Seal/Features/Import/ImportConfirmationView.swift",
         '                .accessibilityIdentifier("import-summary-overwrite")',
         '                .accessibilityIdentifier("import-summary-compat")',
         "Import: 确认页必须显示覆盖更新的对象与版本变化"),
        # ⑯ 「新建副本」按钮接到别处（取消）⇒ 点了等于放弃导入 ✓ 报红。
        ("Seal/Features/Apps/AppsRootView.swift",
         "                        onCreateCopy: { Task { await viewModel.confirmImportAsNewRecord() } }",
         "                        onCreateCopy: { Task { await viewModel.cancelImport() } }",
         "Import: 确认页的「新建副本」必须接到新建路径"),
        # ⑰ 判据的关键单测被改名/删掉 ⇒ 这条不变量没人守 ✓ 报红。
        ("SealTests/Import/ImportReplacementPolicyTests.swift",
         "func findsInstalledRecordForSameOriginalBundleIdentifier()",
         "func findsInstalledRecordLegacy()",
         "Import: 覆盖更新判据的关键单测必须仍在"),
        # ── R80：设备端扫回 / 有效期秒级 / 取消 ≠ 超时（2026-09-25）──
        # ① 丢弃空 ID 的判据被移除 ⇒ 空值也可能成为记录 ✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "            guard raw.isEmpty == false else { continue }",
         "            guard true else { continue }",
         "Scan/nonempty-id:"),
        # ② 去掉 Team 可信判据 ⇒ 别的工具/旧账号留下的 profile 也会被补成记录 ✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "context.knownTeamIdentifiers.contains(team) else { continue }",
         "true else { continue }",
         "Scan/team:"),
        # ③ 墓碑判据取反 ⇒ 用户删过的反而被扫回、没删过的被跳过 ✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "context.dismissedBundleIdentifiers.contains(normalized) == false",
         "context.dismissedBundleIdentifiers.contains(normalized) == true",
         "Scan/tombstone:"),
        # ④ 给扫回记录填上证书序列号 ⇒ 证书轮换会选中它（必然失败），
        #    撤销确认弹窗也会承诺一件做不到的事 ✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "            certificateSerialNumber: nil,\n"
         "            // 设备标识符不填",
         "            certificateSerialNumber: \"deadbeef\",\n"
         "            // 设备标识符不填",
         "Scan/certificate:"),
        # ⑤ 给扫回记录盖上「已安装签名产物」⇒ 下游会拿不存在的文件去安装 ✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "            signedIPASHA256: nil,\n"
         "            signedArtifactStatus: nil,\n"
         "            preferredBundleIdentifier: draft.bundleIdentifier,\n"
         "            preferredDisplayName: nil,",
         "            signedIPASHA256: nil,\n"
         "            signedArtifactStatus: .installed,\n"
         "            preferredBundleIdentifier: draft.bundleIdentifier,\n"
         "            preferredDisplayName: nil,",
         "Scan/identity:"),
        # ⑥ 墓碑文件名硬编码 ⇒ 与 AppConfiguration 漂移（写一份、读另一份）✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "            .appending(path: AppConfiguration.Paths.dismissedInstalledRecordsFile)",
         "            .appending(path: \"DismissedInstalledRecords.json\")",
         "Scan/storage:"),
        # ⑦ 去掉阳性对照 ⇒ 通道说假话时会把整批候选都读成「没装」✓ 报红。
        ("Seal/Infrastructure/Installation/DeviceInstalledAppScanner.swift",
         "            guard control == true else { return nil }",
         "            guard true else { return nil }",
         "Scan/control:"),
        # ⑧ 逐条失败改成 continue ⇒ 「问一半、建一半」，通道一抖就静默漏掉该补的 App ✓ 报红。
        ("Seal/Infrastructure/Installation/DeviceInstalledAppScanner.swift",
         "            ) else { return nil }\n            if installed {",
         "            ) else { continue }\n            if installed {",
         "Scan/abort:"),
        # ⑨ 候选为空也照发设备查询 ⇒ 每次启动都多花一轮设备探测 ✓ 报红。
        ("Seal/Infrastructure/Installation/DeviceInstalledAppScanner.swift",
         "        guard candidates.isEmpty == false else { return [] }",
         "        guard true else { return [] }",
         "Scan/empty:"),
        # ⑩ 扫回不再接在 restoreMissingRecords() 末尾 ⇒ 恢复链路拿不到摘要 ✓ 报红。
        ("Seal/Core/Recovery/AppRecordRecovery.swift",
         "        return await recoverRecordsFromLocalInventory(localInventoryOnly: localInventoryOnly)",
         "        _ = await recoverRecordsFromLocalInventory(localInventoryOnly: localInventoryOnly)\n"
         "        return InstalledRecordRecoverySummary()",
         "Scan/append:"),
        # ⑪ 摘要不再回传 ⇒ 「扫了 0 个」与「根本没扫」重新混在一起 ✓ 报红。
        ("Seal/Core/Recovery/AppRecordRecovery.swift",
         "    @discardableResult\n    func restoreMissingRecords(localInventoryOnly: Bool = false) async throws"
         " -> InstalledRecordRecoverySummary {",
         "    func restoreMissingRecords(localInventoryOnly: Bool = false) async throws {",
         "Scan/summary:"),
        # ⑫ 清理调用改名 ⇒ 「扫回排在清理之前」这条顺序判据失去锚点 ✓ 报红。
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "        let profileOutcome = await sweepStaleProfiles(token: token)",
         "        let profileOutcome = await self.sweepStaleProfiles(token: token)",
         "Scan/order:"),
        # ⑬ 扫回不留痕 ⇒ 「一条都没补」无从归因 ✓ 报红。
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         '                    code: "SEAL-RECOVER-001"',
         '                    code: "SEAL-RECOVER-001x"',
         "Scan/log:"),
        # ⑭ 无条件写日志 ⇒ 每次启动一条「扫了 0 个」，把真实信号挤出环形缓冲 ✓ 报红。
        ("Seal/Core/Maintenance/AppMaintenanceJob.swift",
         "            if recoverySummary.shouldLog {",
         "            if true {",
         "Scan/quiet:"),
        # ⑮ 重签入口不再明确拒绝 ⇒ 用户拿到泛化的「找不到文件」✓ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         '                code: "SEAL-RECOVER-002"',
         '                code: "SEAL-RECOVER-002x"',
         "Scan/reject:"),
        # ⑯ 删除已安装记录不写墓碑 ⇒ 扫回下次启动把它加回来 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if app.belongsInInstalledList {\n"
         "                DismissedInstalledRecordTombstones.insert(",
         "            if false {\n"
         "                DismissedInstalledRecordTombstones.insert(",
         "Tombstone/write:"),
        # ⑰ 墓碑计算不再覆盖扩展 ⇒ 扩展的 profile 会被重新捞成候选 ✓ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "    private static func tombstoneBundleIdentifiers(for app: AppRecord) -> [String] {",
         "    private static func tombstoneBundleIdentifiers(for app: AppRecord) -> [String]? {",
         "Tombstone/coverage:"),
        # ⑱ 有效期退回分钟粒度 ⇒ 同一分钟内续签两次完全同形 ✓ 报红。
        ("Seal/Features/Settings/SettingsFormatters.swift",
         '        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"',
         '        formatter.dateFormat = "yyyy-MM-dd HH:mm"',
         "SecondLevel/format:"),
        # ⑲ 已删除（2026-10-04 死代码清理）：AppSigningSheet 里的 dateFormatter 零调用已删，
        # 不再有"两处一起改"的约束。
        # ⑳ 取消不再判 Task.isCancelled ⇒ 「我点了取消」被记成「安装超时」失败 ✓ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                        if Task.isCancelled {\n                            await log(",
         "                        if false {\n                            await log(",
         "Cancel/progress:"),
        # ㉑ 已暂存包路径不再判取消 ⇒ 同上 ✓ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                        if Task.isCancelled { throw CancellationError() }",
         "                        if false { throw CancellationError() }",
         "Cancel/staged:"),
        # ㉒ 重试循环不识别取消 ⇒ 会重试一次、还会 reset 拆掉仍在跑的连接 ✓ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if error is CancellationError || Task.isCancelled {",
         "                if false {",
         "Cancel/retry:"),
        # ㉓ 超时日志退回报预算上限 ⇒ 同一条日志里两个数字互相矛盾 ✓ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                        let waited = Int(Date().timeIntervalSince(startedAt))",
         "                        let waited = Int(mergedTimeout)",
         "Cancel/waited:"),
        # ㉔ 超时文案里再写回预算上限 ⇒ 与心跳数字矛盾 ✓ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         '                            "安装等待超时：\\(bundleID)，已等待 \\(waited) 秒"',
         '                            "安装等待超时：\\(bundleID)，已等待 \\(Int(mergedTimeout)) 秒"',
         "Cancel/no-budget:"),
        # ㉕ 取消判定被挪到 `lastError = error` 之后 ⇒「我点了取消」先被记成失败，
        #    再走 Minimuxer.reset() 拆掉可能仍在跑的那条连接并重推一遍 ✓ 报红。
        #    ⚠️ 不能只把 reset 的条件改成 `if false`：那既没改变顺序、又碰不到
        #    「顺序」这条判据（2026-09-25 实测该变异无判别力，已换掉）。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if error is CancellationError || Task.isCancelled {\n"
         "                    throw CancellationError()\n"
         "                }\n"
         "                lastError = error",
         "                lastError = error\n"
         "                if error is CancellationError || Task.isCancelled {\n"
         "                    throw CancellationError()\n"
         "                }",
         "Cancel/order:"),
        # ㉖ 扫描器默认值改成 live ⇒ 单测直接调 restoreMissingRecords() 时会真的去调设备 FFI ✓ 报红。
        ("Seal/Core/Recovery/AppRecordRecovery.swift",
         "        deviceScanner: (any InstalledAppScanning)? = nil",
         "        deviceScanner: (any InstalledAppScanning)? = DeviceInstalledAppScanner.live",
         "Scan/inject:"),
        # ㉗ 未接线不再留 stage ⇒ 「没人接线」与「没有可补的」混成一个结论 ✓ 报红。
        ("Seal/Core/Recovery/AppRecordRecovery.swift",
         '            summary.stage = "skipped-not-wired"',
         '            summary.stage = "skipped-no-candidates"',
         "Scan/notwired:"),
        # ㉘ AppContainer 不再接线 ⇒ 扫回永远停在 skipped-not-wired（静默失效）✓ 报红。
        ("Seal/Application/AppContainer.swift",
         "                deviceScanner: deviceInstalledAppScanner\n",
         "                deviceScanner: nil\n",
         "Scan/wire:"),
        # ㉙ 把 mapped ID 当成原始 ID 会让原始 IPA 重导入时无法接管恢复记录 ✓ 报红。
        ("Seal/Core/Recovery/InstalledRecordRecoveryPolicy.swift",
         "            originalBundleIdentifier: draft.originalBundleIdentifier,",
         "            originalBundleIdentifier: draft.bundleIdentifier,",
         "Scan/original-identity:"),
        # ㉚ 恢复若仍从 load 并发启动旧扫描，会绕过可信 Team 身份还原规则 ✓ 报红。
        # ㉛ 去掉旧记录接管会让已经保存的错误恢复记录仍然无法重导入 ✓ 报红。
        ("Seal/Core/Import/ImportReplacementPolicy.swift",
         "recoveredOriginalBundleIdentifier(for: record)",
         "legacyRecoveredOriginalBundleIdentifier(for: record)",
         "Scan/legacy-takeover:"),
        # ㉜ needsIPAImport 或空路径不再强制进入恢复导入 ⇒ 旧记录仍会被“已是最新”挡住 ✓ 报红。
        ("Seal/Core/Import/ImportWorkflow.swift",
         "existing.needsIPAImport == false,",
         "existing.needsIPAImport == true,",
         "Scan/empty-ipa-path:"),
        # ── R81：`accountID` 缺失不得拦下续签（2026-09-25 构建 43 真机）──
        # ① 删掉「缺绑定 ⇒ 同 Team 放行」分支 ⇒ R81②/R81④ 报红（扫回的记录又续签不了）。
        ("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift",
         "        } else {\n"
         "            // 记录里从来没有账号绑定（设备端扫回的记录）⇒ 同样交给同 Team 判据。\n"
         "            binding = .recoveredFromMissingBinding\n"
         "        }",
         "        }",
         "R81②: `accountID` 缺失必须走"),
        # ② 缺绑定分支里提前 `return`（跳过 Team 判据）⇒ R81④ 报红（顺序就是安全本身）。
        ("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift",
         "            binding = .recoveredFromMissingBinding\n        }",
         "            binding = .recoveredFromMissingBinding\n            return binding\n        }",
         "R81④: 缺绑定分支"),
        # ③ 去掉缺绑定的留痕码 ⇒ R81③ 报红（日志里看不出这是「扫回的记录」）。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         'code: "SEAL-AUTH-111b"',
         'code: "SEAL-AUTH-111a"',
         "R81③: 缺绑定回退必须能被调用方看见"),
        # ④ 把「缺绑定 ⇒ 同 Team 放行」改回「直接抛 `SEAL-AUTH-110`」⇒ R81① 报红
        #    （这正是真机上线时的形态：上游放行、下游又拦）。
        ("Seal/Core/Signing/SigningCertificateSelectionPolicy.swift",
         "            binding = .recoveredFromMissingBinding\n        }",
         '            throw ImportFailure(code: "SEAL-AUTH-110")\n        }',
         "R81①: `validateAccountAndTeam` 不得再因"),
        # ── R82：Seal 自己不得被排除在 profile-only 之外（2026-09-25 构建 44 真机）──
        # ① 把「按身份排除 Seal」加回准入 ⇒ R82① 报红（Seal 又回到自替换那条路，
        #    批量续签又会在 Seal 那一项把进程换掉）。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "        guard app.state == .installed,\n",
         "        guard app.isSeal == false else {\n"
         "            return .requiresFullResign(.missingInstalledArtifact)\n"
         "        }\n\n"
         "        guard app.state == .installed,\n",
         "R82①: 续签准入**不得**再按身份排除 Seal"),
        # ② 把那个「按身份一刀切」的枚举 case 加回去 ⇒ R82② 报红
        #    （它的存在本身就会让「Seal 走完整重签」重新变成恒真的默认结论）。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "    enum FullResignReason: Equatable, Sendable {\n",
         "    enum FullResignReason: Equatable, Sendable {\n        case sealSelfReplacement\n",
         "R82②: 那个「按身份一刀切」的枚举 case"),
        # ③ 在**执行侧**（而不是准入侧）按身份排除 ⇒ R82③ 报红
        #    （「准入放行、下游又拦」是最难发现的一种退化：改了一半、看起来改完了）。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "        guard forceResign, installAfterSigning else { return false }\n",
         "        guard forceResign, installAfterSigning, app.isSeal == false else { return false }\n",
         "R82③: `shouldUseProfileOnlyRenewal` 与 `renewProfilesOnly` 都**不得**再出现"),
        # ④ 把「Seal 记录完整 ⇒ 可用快路径」那条单测改名 ⇒ R82④ 报红（不变量没人守）。
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func sealIsEligibleForProfileOnlyLikeAnyThirdPartyApp()",
         "func sealEligibilityLegacy()",
         "R82④: 必须覆盖完整记录正常续签、实时身份恢复，以及不完整记录回退；"),
        # ⑤ 把「实时身份恢复不完整记录」那条单测改名 ⇒ R82④ 报红。
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func liveIdentityAdmitsAnAppWhoseRecordIsIncomplete()",
         "func incompleteIdentityLegacy()",
         "R82④: 必须覆盖完整记录正常续签、实时身份恢复，以及不完整记录回退；"),
        # ⑥ 结算退回「只看身份」⇒ R82⑤ 报红。**这正是本轮修的真问题**：
        #    准入放行了，结算侧却仍假定「Seal 续签 = 自替换」⇒ 成功项永远停在等待确认。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "if updated.isSeal, renewalExecutionPaths[item.appID] != .profileOnly {",
         "if updated.isSeal {",
         "R82⑤: 批量结算必须按**实际路径**判断"),
        # ⑦ 不再记录路径信号（只推给界面）⇒ R82⑥ 报红（判据恒为「非 profile-only」）。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "await self.rememberRenewalExecutionPath(path, for: item.appID)",
         "_ = path",
         "R82⑥: 结算要用的路径信号必须真的被**记录**下来"),
        # ⑧ 退回单变量（并行竞态回来）⇒ R82⑦ 报红。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "    private var renewalExecutionPaths: [UUID: RenewalExecutionPath] = [:]\n",
         "    private var currentRenewalExecutionPath: RenewalExecutionPath?\n",
         "R82⑦: 路径信号必须**按项隔离**"),
        # ── R83：安装失败归因不得按前缀一刀切（2026-09-25 用户诉求）──
        # ① 把「前缀 ⇒ `.localDevVPN`」加回路由 ⇒ R83① 报红（用户点「恢复」又跳到
        #    解决不了问题的 VPN 页）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        InstallFailureSettingsRoute.route(for: failure)\n",
         "        if failure.code.hasPrefix(\"SEAL-INSTALL-\") { return .localDevVPN }\n"
         "        return nil\n",
         "R83①: `AppsViewModel.settingsRoute` 必须委派给"),
        # ② 往通道码集合里塞一个与隧道无关的码（设备存储不足）⇒ R83③ 报红。
        ("Seal/Features/Settings/InstallFailureSettingsRoute.swift",
         '        "SEAL-INSTALL-710",   // 无法经本地隧道连到设备\n',
         '        "SEAL-INSTALL-710",   // 无法经本地隧道连到设备\n'
         '        "SEAL-INSTALL-702s"   // 设备存储不足（与隧道无关）\n',
         "R83③: 通道码集合必须**恰好 8 条**"),
        # ③ 把配对码塞进通道码集合 ⇒ R83④ 报红（同一个码两条路由判据打架）。
        ("Seal/Features/Settings/InstallFailureSettingsRoute.swift",
         '        "SEAL-INSTALL-710",   // 无法经本地隧道连到设备\n',
         '        "SEAL-INSTALL-710",   // 无法经本地隧道连到设备\n'
         '        "SEAL-INSTALL-703"    // 配对（错放）\n',
         "R83④: 通道码集合里**不得**出现配对码"),
        # ④ 从 pairingCodes 里删掉 707 ⇒ R83⑤ 报红（它又会落回前缀兜底）。
        ("Seal/Core/Installation/InstallChannelDiagnostic.swift",
         '        "SEAL-INSTALL-703",\n        "SEAL-INSTALL-707"\n',
         '        "SEAL-INSTALL-703"\n',
         "R83⑤: `InstallFailureActionPolicy.pairingCodes` 必须显式列出"),
        # ⑤ 把配对码判定挪到前缀兜底**之后** ⇒ R83⑥ 报红。这正是本轮修的真问题：
        #    代码看起来仍然有配对判据，但 703 / 707 已被算成「重新安装」。
        ("Seal/Core/Installation/InstallChannelDiagnostic.swift",
         '        // 配对族必须排在下面那条前缀兜底**之前** —— 否则 703 / 707 会被算成\n'
         '        // 「重新安装」，界面上给出一个改不了结果的按钮。\n'
         '        if pairingCodes.contains(code) { return nil }\n'
         '        // 同族动作相同，这一处前缀匹配是安全的；数字区间匹配才危险。\n'
         '        return code.hasPrefix("SEAL-INSTALL-") ? .reinstall : nil\n',
         '        // 同族动作相同，这一处前缀匹配是安全的；数字区间匹配才危险。\n'
         '        if code.hasPrefix("SEAL-INSTALL-") { return .reinstall }\n'
         '        if pairingCodes.contains(code) { return nil }\n'
         '        return nil\n',
         "R83⑥: `action(for:)` 里配对码判定必须排在"),
        # ⑥ 让 isPairingFailure 退回「只认 SEAL-PAIR-」⇒ R83⑦ 报红（按钮换成「重新安装」）。
        ("Seal/Features/Apps/SigningProgressView.swift",
         '        failure.code.hasPrefix("SEAL-PAIR-")\n'
         '            || InstallFailureActionPolicy.pairingCodes.contains(failure.code)\n',
         '        failure.code.hasPrefix("SEAL-PAIR-")\n',
         "R83⑦: `SigningProgressView.isPairingFailure` 必须把 703 / 707 一并认成配对失败"),
        # ⑦ 把企业身份的路由改为外部 VPN ⇒ R83③b / R83⑧ 报红。
        ("Seal/Infrastructure/Installation/SealVPNOnDemandActivator.swift",
         "usesBuiltInTunnel ? .pairing : .localDevVPN",
         "usesBuiltInTunnel ? .localDevVPN : .localDevVPN",
         "R83③b: 通道失败的 route 与恢复提示必须按运行中的签名身份分流"),
        # ⑧ 把按 Apple ID 类型分流的过时文案写回通道路由 ⇒ R83⑨ 报红。
        ("Seal/Infrastructure/Installation/SealVPNOnDemandActivator.swift",
         "        guard SealVPNRoutePolicy.usesBuiltInTunnel else {",
         "        // 免费账号需使用外部 LocalDevVPN 软件\n        guard SealVPNRoutePolicy.usesBuiltInTunnel else {",
         "R83⑨: 通道分流必须按运行中的签名身份，而非 Apple ID 账户类型"),
        # ⑨ 把「通道码 ⇒ VPN 页」那条单测改名 ⇒ R83⑩ 报红（不变量没人守）。
        ("SealTests/Settings/InstallFailureSettingsRouteTests.swift",
         "func channelFailuresRouteToLocalDevVPN(",
         "func channelFailuresLegacy(",
         "R83⑩: 必须有三个方向的单测"),
        # ⑩ 把 703 / 707 的回归单测改名 ⇒ R83⑪ 报红。
        ("SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift",
         "func pairingPrefixedInstallCodesAreNotReinstall()",
         "func pairingLegacy()",
         "R83⑪: `InstallChannelDiagnosticClassificationTests` 必须有 703 / 707 的回归单测"),
        # ── R84：续签「全部不重装」的闭环（2026-09-26 构建 46 真机）──
        # ① 去掉 CMS 签名者可安全读取判据 ⇒ R84① 报红。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "              installedIdentity.canSafelyIdentifySigners,\n",
         "",
         "R84①: 续签准入必须有"),
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "let targetTeamIdentifier = nonBlank($0.teamIdentifier) ?? teamIdentifier",
         'let targetTeamIdentifier = nonBlank($0.teamIdentifier) ?? ""',
         "R84①: 续签准入必须有"),
        # ② 让实时身份命中后仍走记录判据 ⇒ R84② 报红（新通道变成装饰）。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "            return .eligible(targetBundleIdentifiers: liveTargets)\n",
         "            return evaluate(app: app)\n",
         "R84②: 实时身份命中并校验目标后必须直接判"),
        # ③ 算了实时身份却不传下去 ⇒ R84③ 报红（「上游算好了、下游又退回」）。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "        let decision = ProfileOnlyRenewalPolicy.evaluate(app: app, liveIdentity: liveIdentity)\n",
         "        let decision = ProfileOnlyRenewalPolicy.evaluate(app: app, liveIdentity: nil)\n",
         "R84③: 准入必须**真的用上**双通道"),
        # ④ 把设备端旧 profile 前置枚举加回 profile-only 分支 ⇒ R84④ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            if useProfileOnlyRenewal {\n"
         "                let preflightElapsed = ContinuousClock.now",
         "            if useProfileOnlyRenewal {\n"
         "                _ = DeviceProfileInspector.containsProfile(\n"
         "                let preflightElapsed = ContinuousClock.now",
         "R84④:"),
        # ④b 把只在 Apple 明确拒绝当前证书时才完整重签的条件改宽 ⇒ R84④ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         'where failure.code == "SEAL-PROFILE-335"',
         'where failure.code == "SEAL-PROFILE-336"',
         "R84④:"),
        # ⑤ 把当前设备 ID 核验放松成「总是通过」⇒ R84⑤ 报红。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "        return nonBlank(deviceIdentifier) != nil\n    }\n",
         "        return true\n    }\n",
         "R84⑤: 使用本轮设备标识及实时 Bundle ID 核验"),
        # ⑥ 把候选换回「剔除运行中 Seal」的形态 ⇒ R84⑥ 报红（免费账号又会被死锁）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                candidates: candidates,\n",
         "                candidates: rotationCandidates,\n",
         "R84⑥: 证书轮换**必须**能撤到"),
        # ⑥b 把「Seal 的证书排最后」改成「排最前」⇒ R84⑥ 报红（先撤命根子）。
        ("Seal/Core/Signing/SigningCertificateMaterialPolicy.swift",
         "        if candidate.isRunningSealCertificate { return 3 }",
         "        if candidate.isRunningSealCertificate { return -1 }",
         "R84⑥: 证书轮换**必须**能撤到"),
        # ⑥c 把「剔除运行中 Seal 的证书」的闸门插回调用点 ⇒ R84⑥ 报红（死锁回归）。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            // 付费团队或 Apple 侧规则变化时，以明确 3022 为触发点执行同一轮换链路。\n",
         "            let rotationCandidates = SigningCertificateRotationGate"
         ".candidatesExcludingRunningSealCertificate(\n"
         "                candidates: candidates, isSigningSeal: isSeal\n"
         "            )\n"
         "            // 付费团队或 Apple 侧规则变化时，以明确 3022 为触发点执行同一轮换链路。\n",
         "R84⑥: 证书轮换**必须**能撤到"),
        # ⑦ 把仅推迟“缺失记录写回”的边界删掉，或让 profile 维护重新阻止本机清单同步 ⇒ R84⑦ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if operationCoordinator?.hasDeviceSessionConflict == true {\n"
         "                installedAppRefreshPendingAfterOperation = true\n"
         "                return false\n"
         "            }\n\n",
         "            if operationCoordinator?.hasDeviceSessionConflict == true {\n"
         "                installedAppRefreshPendingAfterOperation = true\n"
         "                return true\n"
         "            }\n\n",
         "R84⑦: list reconciliation may read during other work"),
        ("Seal/Application/OperationCoordinator.swift",
         "            case .resettingPairing, .scanningDeviceInventory, .managingDeviceProfiles,\n"
         "                 .importing, .updatingApp, .managingAccount, .managingCertificate, .maintainingStorage:\n"
         "                return false",
         "            case .managingDeviceProfiles:\n"
         "                return true\n"
         "            case .resettingPairing, .scanningDeviceInventory,\n"
         "                 .importing, .updatingApp, .managingAccount, .managingCertificate, .maintainingStorage:\n"
         "                return false",
         "R84⑦: list reconciliation may read during other work"),
        # ⑧ 把「实时身份放行」那条单测改名 ⇒ R84⑧ 报红（不变量没人守）。
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func liveIdentityAdmitsAnAppWhoseRecordIsIncomplete()",
         "func liveIdentityAdmitsLegacy()",
         "R84⑧: 必须有两个方向的单测"),
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func liveSignerIdentityWithoutAProfileUUIDCanRenewProfiles()",
         "func liveSignerIdentityWithoutExtensionProfileCanRenewProfiles()",
         "R84⑧: 必须有两个方向的单测"),
        # ⑨ 把「Seal 的证书仍在候选里」那条单测改名 ⇒ R84⑧ 报红。
        ("SealTests/Signing/SigningCertificateMaterialPolicyTests.swift",
         "func capacityRecoveryStillOffersTheRunningSealCertificateWhenItIsTheOnlyOne()",
         "func capacityRecoveryLegacy()",
         "R84⑧: 必须有两个方向的单测"),
        # ⑨ 删除已签名产物门槛 ⇒ R84⑨ 报红（不完整记录不能走记录回退）。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "                  app.hasSignedArtifact,\n",
         "                  true,\n",
         "R84⑨: Seal 的实时身份缺失或不匹配时，记录回退必须核对完整签名身份、目标和已装产物"),
        # ⑩ 把「A 排最后但仍进候选」改回「排除 A」⇒ Takeover 断言报红（免费账号死锁回归）。
        ("Seal/Core/Signing/SigningCertificateMaterialPolicy.swift",
         "        if candidate.isRunningSealCertificate { return 3 }\n",
         "        if candidate.isRunningSealCertificate { return 0 }\n",
         "Takeover: decision policy must cover"),

        # ── R85：本机私钥状态仅作说明，续签由 Apple 当前状态决定 ──
        # ① 删除 `.missingPrivateKey` 状态 ⇒ R85① 报红。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "        case missingPrivateKey\n",
         "        case absentLocalKey\n",
         "R85①: 本机私钥状态只用于说明"),
        # ② 把确认缺私钥误报成状态未知 ⇒ R85② 报红。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "        ) == nil ? .missingPrivateKey : .ready\n",
         "        ) == nil ? .undetermined : .ready\n",
         "R85②: 私钥状态需区分读不到与确认缺失"),
        # ③ 把未安装应用也纳入本机私钥提示 ⇒ R85③ 报红。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "        for app in apps where app.belongsInInstalledList {\n",
         "        for app in apps {\n",
         "R85③: 本机私钥状态只展示在已安装应用"),
        # ④ 让私钥状态文案在正常状态下出现 ⇒ R85⑤ 报红。
        ("Seal/Features/Apps/AppPresentation.swift",
         "        availability == .missingPrivateKey ? localCertificateRebuildDetail : nil",
         "        availability == .ready ? localCertificateRebuildDetail : nil",
         "R85⑤: 详情与进度文案只说明确认缺少私钥"),
        # ⑤ 把进度卡片换成完整版文案 ⇒ R85⑥ 报红。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "            if let note = AppSigningPresentationHelpers.localCertificateCompactNote(\n",
         "            if let note = AppSigningPresentationHelpers.localCertificateNote(\n",
         "R85⑥: 进度、详情和操作抽屉展示一致的本机私钥状态"),
        # ⑥ 在 profile-only 准入重新引入本机私钥 gate ⇒ R85⑦ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "        guard forceResign, installAfterSigning else { return false }\n",
         "        if SigningCertificateMaterialPolicy.isReusable(secret) == false { return false }\n"
         "        guard forceResign, installAfterSigning else { return false }\n",
         "R85⑦: profile-only 准入不得因本机私钥缺失而降级完整重签"),
        # ⑦ 移除 Apple 证书清单中的序列号匹配 ⇒ R85⑧ 报红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "== SigningCertificateSelectionPolicy.normalizedSerialNumber(expectedSerialNumber)",
         "!= SigningCertificateSelectionPolicy.normalizedSerialNumber(expectedSerialNumber)",
         "R85⑧: profile-only 证书必须按 Apple 当前清单核验"),
        # ⑧ 把缺私钥续签测试改名 ⇒ R85⑨ 报红。
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func missingLocalPrivateKeyDoesNotImplyProfileRenewalNeedsAFullResign()",
         "func legacyMissingKeyTest()",
         "R85⑨: 覆盖缺私钥不拦续签"),
        # ⑨ 把私钥状态文案测试改名 ⇒ R85⑩ 报红。
        ("SealTests/Apps/AppPresentationTests.swift",
         "func localCertificateNoteOnlySpeaksWhenTheDeviceIsReallyMissingTheKey()",
         "func legacyNoteTest()",
         "R85⑩: 私钥状态文案 helper 必须有单测"),

        # ── R86：子流程的阶段不得覆盖父会话（2026-09-26 构建 48 真机，用户需求②）──
        # ① 把纯判据的入口改名 ⇒ R86① 报红。
        ("Seal/Core/Signing/SigningStageUpdate.swift",
         "    static func target(for subject: SigningStageSubject?, sessionAppID: UUID?) -> Target {\n",
         "    static func targetLegacy(for subject: SigningStageSubject?, sessionAppID: UUID?) -> Target {\n",
         "R86①: 阶段归属必须抽成**纯判据**"),
        # ② 让子流程也写父会话的显示状态 ⇒ R86② 报红。**这正是本轮修的真问题**：
        #    用户看到抽屉在装完之后跳回签名阶段，读成「又重签一次」。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            rotationSubflowStage = (other.appID, stage)\n",
         "            signingSession?.status = .running(stage)\n"
         "            rotationSubflowStage = (other.appID, stage)\n",
         "R86②: **只有属于会话主体**的阶段才写父会话的显示状态"),
        # ③ 把子流程里的「回主屏」删掉 ⇒ R86③ 报红（构建 31 那次死锁会回归）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                SelfInstallAutoBackground.returnToHomeAfterSealUpload(logStore: logStore)\n"
         "            }\n"
         "            rotationSubflowStage = (other.appID, stage)\n",
         "                _ = other.isSeal\n"
         "            }\n"
         "            rotationSubflowStage = (other.appID, stage)\n",
         "R86③: 子流程里 **Seal 自替换的「回主屏」必须保留**"),
        # ④ 把子流程的闸门换回父会话的 `tick` 形态 ⇒ R86④ 报红
        #    （父会话的 `InstallStageTimeline` 收不到子流程的阶段 = 没有闸门）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            if SigningStageAttribution.isFirstInstallEntry(entering: stage, previous: previous),\n",
         "            if stage == .installing,\n",
         "R86④: 子流程的「首次进入安装阶段」闸门"),
        # ⑤ 去掉一处子流程簿记的清空 ⇒ R86⑤ 报红（上一轮的残留会让本轮「回主屏」静默不触发）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        rotationSubflowStage = nil\n",
         "",
         "R86⑤: 开新会话"),
        # ⑥ 把「别人的阶段」那条单测改名 ⇒ R86⑥ 报红。
        ("SealTests/Signing/SigningStageAttributionTests.swift",
         "func stageFromAnotherAppNeverBelongsToTheSession()",
         "func legacyAttributionTest()",
         "R86⑥: 必须有四个方向的单测"),

        # ── R87：阶段文案必须与真实操作对应（2026-09-26 构建 48 真机，用户需求④）──
        # ② 把「正在注册 Bundle ID」写回去 ⇒ R87② 报红。
        ("Seal/Core/Signing/SigningStage.swift",
         '            return "正在核对 App ID"\n',
         '            return "正在注册 Bundle ID"\n',
         "R87②: App ID 阶段不得再写「正在注册 Bundle ID」"),
        # ③ 把计数行写回「已注册」⇒ R87③ 报红（复用的那一轮一个都没注册）。
        ("Seal/Core/Signing/SigningStage.swift",
         '            return "已准备 ',
         '            return "已注册 ',
         "R87③: App ID 阶段的计数行必须报"),
        # ④ 把 App ID 阶段的新写法换成第三种说法 ⇒ R87④ 报红
        #    （只断言旧文案不在的话，把整段删空也能通过 —— 那是「绿着坏掉」）。
        ("Seal/Core/Signing/SigningStage.swift",
         '            return "正在核对 App ID"\n',
         '            return "正在准备 App ID"\n',
         "R87④: 两条文案的**新写法**必须在位"),
        # ⑤ 把文案单测改名 ⇒ R87⑤ 报红。
        ("SealTests/Signing/SigningStageCopyTests.swift",
         "func certificateStageNeverClaimsItIsApplyingForACertificate()",
         "func legacyCopyTest()",
         "R87⑤: 必须有三个方向的单测"),

        # ── R88：已安装页对账必须做阳性对照（2026-09-26 构建 49 真机复盘）──
        # ① 换一种方式取 Bundle ID ⇒ R88① 报红
        #    （只断言「有个变量叫 controlBundleID」证明不了问的是 Seal 自己）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         '            guard let controlBundleID = Bundle.main.bundleIdentifier,',
         '            guard let controlBundleID = Bundle.main.infoDictionary?["CFBundleIdentifier"] as? String,',
         "R88①: 已安装页对账必须拿"),
        # ② 取了 Bundle ID 却不照原样问设备 ⇒ R88② 报红（对照必须真的问一次）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "bundleIdentifier: controlBundleID,",
         "bundleIdentifier: controlBundleID.lowercased(),",
         "R88②: 阳性对照必须来自真实设备清单或设备查询"),
        # ③ 把「收集缺失」与删除挪到对照**之前** ⇒ R88③ 报红
        #    （代码看起来仍然有对照，但删除已经发生了 —— 顺序就是安全本身）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         '            guard let controlBundleID = Bundle.main.bundleIdentifier,',
         '            var missingOnDevice: [AppRecord] = []\n            for app in installedRecords { mutations.append(await markMissingOnDevice(app)) }\n            guard let controlBundleID = Bundle.main.bundleIdentifier,',
         "R88③: 阳性对照必须排在"),
        # ④ 对照未通过却继续往下走 ⇒ R88④ 报红
        #    （「继续问剩下的」= 让一条不可信的通道去判更多记录）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                return false\n            }\n\n            // 两种清单路径都先核实 Seal 阳性对照",
         "                return true\n            }\n\n            // 两种清单路径都先核实 Seal 阳性对照",
         "R88④: 对照未通过必须"),
        # ⑤ 只留一条留痕（第二条中止路径悄悄退出）⇒ R88⑤ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         '                    code: "SEAL-INSTALL-739"',
         '                    code: "SEAL-INSTALL-740"',
         "R88⑤: 阳性对照的两条中止路径都要留痕"),
        # ⑥ 拿不到对照 Bundle ID 时「当作通过」⇒ R88⑥ 报红
        #    （对照缺失还往下走 = 把整道网拆掉）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                return false\n            }\n\n            let deviceSnapshot:",
         "                return true\n            }\n\n            let deviceSnapshot:",
         "R88⑥: 拿不到对照 Bundle ID 也必须 fail closed"),

        # ── R89：「记录里的源包版本 ≠ 正在运行的版本」⇒ 不得走 profile-only 快路径 ──
        # ① 把版本判据翻过来（相等才算「有待安装」）⇒ R89① 报红。
        #    ⚠️ 2026-10-02：判据加了「同版本＋指纹」的第二分支（导入同版本 IPA 覆盖更新），
        #    `return` 改成了 `if { return true }`，锚点同步更新；变异体保持「翻转比较符」。
        #    ⚠️ 2026-10-08：判据重写成 `switch Version.compare(...)`，锚点同步为当前形态；
        #    变异体改成「退化成字符串相等」—— `Version.compare` 从判据里消失 ⇒ R89① 报红。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "        switch Version.compare(recorded, running) {\n"
         "        case .orderedDescending:\n"
         "            return .newVersion\n"
         "        case .orderedAscending:\n"
         "            return .downgrade\n"
         "        case .orderedSame:\n"
         "            break\n"
         "        }\n",
         "        if recorded == running {\n"
         "            return .none\n"
         "        }\n",
         "R89①: 「有已导入的更新源」判据必须是**版本比较**"),
        # ② 算了版本却不据此回落（`_ =` 丢弃结果）⇒ R89② 报红。
        #    **这正是本次要修的 bug 的形态**：判据在、但不影响控制流。
        #    ⚠️ 2026-10-02：调用点新增 `pendingUpdateSourceFingerprint` 参数
        #    （同版本 IPA 覆盖更新），锚点与变异体同步更新。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         # ⚠️ 2026-10-08：调用点新增了 `installedFingerprint:`（同版本 IPA 覆盖更新），
         # 且 `pendingUpdateSourceFingerprint:` 末尾多了逗号 —— 锚点与变异体一并同步。
         "            guard hasPendingUpdateSource(\n"
         "                recordedVersion: app.version,\n"
         "                runningVersion: liveIdentity.runningVersion,\n"
         "                pendingUpdateSourceFingerprint: app.pendingUpdateSourceFingerprint,\n"
         "                installedFingerprint: app.installedFingerprint\n"
         "            ) == false else {\n"
         "                return .requiresFullResign(.pendingSelfUpdateSource)\n"
         "            }\n",
         "            _ = hasPendingUpdateSource(\n"
         "                recordedVersion: app.version,\n"
         "                runningVersion: liveIdentity.runningVersion,\n"
         "                pendingUpdateSourceFingerprint: app.pendingUpdateSourceFingerprint,\n"
         "                installedFingerprint: app.installedFingerprint\n"
         "            )\n",
         "R89②: 实时身份通道必须比对"),
        # ③ 忘了归一化空串 ⇒ R89③ 报红（空串会被当成 0，与任何版本都不等 ⇒ 误判成有待安装）。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         "              let resolvedRunningVersion = nonBlank(runningVersion) else {\n",
         "              let resolvedRunningVersion = runningVersion else {\n",
         "R89③: 运行版本必须随实时身份一起取出"),
        # ④ 传**记录**版本而不是**运行**版本 ⇒ R89④ 报红。
        #    这是最隐蔽的一种退化：代码看起来仍然「比了版本」，但两边是同一个值 ⇒ 判据恒假。
        #    运行版本从同一份后台 CMS/Mach-O 身份快照读取。
        ("Seal/Core/Renewal/SealRenewalPolicy.swift",
         "            runningVersion: installedIdentity?.version,\n",
         "            runningVersion: app.version,\n",
         "R89④: 调用点必须传**正在运行的版本**"),
        # ⑤ 把所有拒绝都算到这一条头上（归因不再精确）⇒ R89⑤ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            if case .requiresFullResign(.pendingSelfUpdateSource) = decision {\n",
         "            if true {\n",
         "R89⑤: 这条拒绝必须**留痕**"),
        # ⑤b 把留痕码改名（这条拒绝又变成静默）⇒ R89⑤ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         '                    code: "SEAL-PROFILE-365"\n',
         '                    code: "SEAL-PROFILE-366"\n',
         "R89⑤: 这条拒绝必须**留痕**"),
        # ⑥ 让这条理由没有可读说明 ⇒ R89⑥ 报红（日志里只剩一个没有解释的枚举名）。
        ("Seal/Core/Renewal/ProfileOnlyRenewalPolicy.swift",
         '        case .pendingSelfUpdateSource: "已导入的更新源尚未安装"\n',
         '        case .pendingSelfUpdateSource: ""\n',
         "R89⑥: `describe(_:)` 必须给这条理由一句可读说明"),
        # ⑦ 把索引里的码改名 ⇒ R89⑦ 报红（用户查码表查不到）。
        ("docs/qa/log-code-index.md",
         "| `SEAL-PROFILE-365` |",
         "| `SEAL-PROFILE-366` |",
         "R89⑦: 新日志码必须登记进"),
        # ⑧ 详情页漏接这条说明 ⇒ R89⑧ 报红（同一个状态一个界面说、另一个不说）。
        ("Seal/Features/Apps/AppDetailView.swift",
         "            if let note = AppSigningPresentationHelpers.pendingUpdateNote(\n"
         "                for: app,\n"
         "                runningVersion: Version.current\n"
         "            ) {\n"
         "                Divider()\n"
         "                signingNoteRow(note)\n"
         "            }\n",
         "",
         "R89⑧: 详情页必须说清"),
        # ⑧b 界面自己另算一份判据（不再与准入同源）⇒ R89⑧ 报红。
        ("Seal/Features/Apps/AppPresentation.swift",
         "              ProfileOnlyRenewalPolicy.hasPendingUpdateSource(\n",
         "              app.hasPendingSelfUpdateSource ||\n",
         "R89⑧: 详情页必须说清"),
        # ⑨ 把「版本不一致 ⇒ 完整重签」那条单测改名 ⇒ R89⑨ 报红（不变量没人守）。
        ("SealTests/Renewal/ProfileOnlyRenewalPolicyTests.swift",
         "func liveIdentityRefusesProfileOnlyWhileAnImportedUpdateIsNotInstalledYet()",
         "func liveIdentityRefusesLegacy()",
         "R89⑨: 必须有三个方向的单测"),
        # ⑩ 把文案 helper 的单测改名 ⇒ R89⑩ 报红。
        ("SealTests/Apps/AppPresentationTests.swift",
         "func pendingUpdateNoteOnlySpeaksWhenTheRecordDescribesSomethingNotInstalledYet()",
         "func pendingUpdateNoteLegacy()",
         "R89⑩: 文案 helper 必须有单测"),

        # ── R90：「不打开 App 的后台自动续签」必须真的能在后台跑完 ──
        # ① 不声明 audio 后台模式（静音音频只在前台有效）⇒ R90① 报红。
        ("project.yml",
         "\n        UIBackgroundModes:\n          - audio\n",
         "\n        UIBackgroundModes:\n          - fetch\n",
         "R90①:"),
        # ② 会话类别不是 playback ⇒ R90② 报红。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])",
         "try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])",
         "R90②:"),
        # ③ 只播一遍（1 秒后保活就结束，日志却仍写「已启动」）⇒ R90③ 报红。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "player.numberOfLoops = -1",
         "player.numberOfLoops = 0",
         "R90③:"),
        # ④ 音量改成 0（系统可能判定「没有在播放」）⇒ R90④ 报红。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "player.volume = 0.01",
         "player.volume = 0",
         "R90④:"),
        # ⑤ 恢复时不再激活会话（一次来电就永久打断保活）⇒ R90⑤ 报红。
        #    ⚠️ 2026-09-27 锚点跟着重构改：恢复动作已抽进 `reactivate(reason:)`，
        #    旧锚点（`handleInterruption` 里那行 `AVAudioSession.sharedInstance().setActive`）
        #    已不存在 ⇒ 不改会报 `Mutation anchor missing`。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "            try session.setActive(true)\n",
         "            try session.setActive(false)\n",
         "R90⑤:"),
        # ⑥ 不再调用运行时生成（静音音频来源被换掉）⇒ R90⑥ 报红。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "        try BackgroundKeepAliveAssets.silentWAVData().write(to: url, options: .atomic)\n",
         "        try Data().write(to: url, options: .atomic)\n",
         "R90⑥:"),
        # ⑦ 让快捷指令把 Seal 弹到前台（「不打开 App」不成立）⇒ R90⑦ 报红。
        ("Seal/Features/Intents/SealRenewalIntent.swift",
         "static let openAppWhenRun: Bool = false",
         "static let openAppWhenRun: Bool = true",
         "R90⑦:"),
        # ⑧ 让一条 phrase 丢掉 `.applicationName`（App Shortcut 静默不注册）⇒ R90⑧ 报红。
        #    ⚠️ 锚点里那个反斜杠用 `chr(92)` 拼，不写 `\\(` ——
        #    Swift 插值写进 Python 字符串时层数写错**不会报错**，只会让断言与锚点一个过一个不过
        #    （skill 规则 5d）。
        ("Seal/Features/Intents/SealRenewalIntent.swift",
         "                \"用 " + chr(92) + "(.applicationName) 续签全部应用\",\n",
         "                \"用 Seal 续签全部应用\",\n",
         "R90⑧:"),
        # ⑨ 后台触发绕开 `refreshAll()`、直接进 `startBatchRefresh()`（单飞判据被绕过）⇒ R90⑨ 报红。
        #    ⚠️ 锚点在 2026-09-26 收窄过：旧锚点是「`refreshAll()` ＋ 函数收尾 ＋ 下一段的文档注释」，
        #    而 1.3.24 把触发层改成「先 `await` 等通道、再 `refreshAll()`」⇒ `refreshAll()`
        #    不再是函数最后一句 ⇒ 旧锚点失配（守卫会报 `Mutation anchor missing`）。
        #    改成**只钉那一行调用**（全文件唯一），锚点越短越不容易被无关编辑带坏。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            self.refreshAll()",
         "            self.startBatchRefresh()",
         "R90⑨:"),
        # ⑩ 后台触发的留痕码改名（又变回静默触发）⇒ R90⑩ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         'code: "SEAL-BACKGROUND-006"',
         'code: "SEAL-BACKGROUND-007"',
         "R90⑩:"),
        # ⑪ 如果重新在 Seal 启动时无条件播放保活音频 ⇒ R90⑪ 报红。
        ("Seal/App/SealApp.swift",
         "        SealAppEnvironment.install(container)\n",
         "        SealAppEnvironment.install(container)\n        container.backgroundKeepAlive.start()\n",
         "R90⑪:"),
        # ⑫ 让环境持有者自己新建容器（第二份 store / 通道实例）⇒ R90⑫ 报红。
        ("Seal/Application/SealAppEnvironment.swift",
         "        installedContainer = container\n",
         "        installedContainer = AppContainer.live()\n",
         "R90⑫:"),
        # ⑬ 把「采样全为 0」那条单测改名（不变量没人守）⇒ R90⑬ 报红。
        ("SealTests/Background/BackgroundKeepAliveTests.swift",
         "func silentWAVPayloadIsEntirelySilent()",
         "func silentWAVPayloadLegacy()",
         "R90⑬:"),
        # ⑭ `start()` 的幂等闸门改回自维护的布尔位（保活死后不再自愈）⇒ R90⑭ 报红。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "guard isRunning == false else { return }",
         "guard isEnabled == false else { return }",
         "R90⑭:"),
        # ⑮ 不再监听路由变更（拔耳机 / 断蓝牙后保活静默失效）⇒ R90⑮ 报红。
        ("Seal/Infrastructure/Background/BackgroundKeepAliveService.swift",
         "forName: AVAudioSession.routeChangeNotification,",
         "forName: Notification.Name(\"SealDisabledRouteChange\"),",
         "R90⑮:"),
        # ⑯ 新增的自愈日志码从码表里删掉（日志出现时无从判读）⇒ R90⑯ 报红。
        ("docs/qa/log-code-index.md",
         "SEAL-BACKGROUND-012",
         "SEAL-BACKGROUND-912",
         "R90⑯:"),

        # ── R91：签名/续签的**性能**改动不得改变产物语义 ──
        # ① `size()` 退回「build 一遍再数长度」（Pass 1 的省法被撤销）⇒ R91① 报红。
        ("Vendor/CodeSignKit/Sources/CodeDirectoryBuilder.swift",
         "public func size() -> Int { layout().totalSize }",
         "public func size() -> Int { build().count }",
         "R91①:"),
        # ② Pass 1 退回 `build()`（全零缓冲 + 逐页哈希又回来了）⇒ R91② 报红。
        ("Vendor/CodeSignKit/Sources/MachOSigner.swift",
         "let dummyCDData = Data(count: dummyCD.size())",
         "let dummyCDData = dummyCD.build()",
         "R91②:"),
        # ③ 页哈希退回 `subdata` 复制 ⇒ R91③ 报红。
        ("Vendor/CodeSignKit/Sources/CodeDirectoryBuilder.swift",
         "                let page = UnsafeRawBufferPointer(rebasing: raw[pageStart..<pageEnd])",
         "            let pageData = binaryData.subdata(in: pageStart..<pageEnd)\n"
         "                let page = UnsafeRawBufferPointer(rebasing: raw[pageStart..<pageEnd])",
         "R91③:"),
        # ④ 签名输入退回整块读（mmap 被撤销）⇒ R91④ 报红。
        ("Vendor/CodeSignKit/Sources/CodeSigner.swift",
         "try Data(contentsOf: executableURL, options: .mappedIfSafe)",
         "try Data(contentsOf: executableURL)",
         "R91④:"),
        # ④b 改成直接在输入上原地改写（mmap 页被写 ⇒ 真机 SIGBUS）⇒ R91④b 报红。
        ("Vendor/CodeSignKit/Sources/MachOSigner.swift",
         "        var finalBinary = workingData.subdata(in: 0..<min(codeLimit, workingData.count))",
         "        var finalBinary = workingData",
         "R91④b:"),
        # ⑤ PKCS#12 缓存被撤（每访问一次重解一遍）⇒ R91⑤ 报红。
        ("Vendor/CodeSignKit/Sources/CMSSigner.swift",
         "private lazy var parsedPKCS12: Result<PKCS12Parser, Error> = Result {",
         "private var parsedPKCS12Legacy: Result<PKCS12Parser, Error> = Result {",
         "R91⑤:"),
        # ⑥ 去掉 reserveCapacity ⇒ R91⑥ 报红。
        ("Vendor/CodeSignKit/Sources/MachOSigner.swift",
         "finalBinary.reserveCapacity(codeLimit + realSuperBlobData.count)",
         "finalBinary.reserveCapacity(0)",
         "R91⑥:"),
        # ⑦ 分块扫描退回「每轮新建一份 Data」⇒ R91⑦ 报红。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "                return Self.bufferContains(base, count: total, needle: needleBytes)",
         "                return Data(buffer[0..<total]).range(of: needle) != nil",
         "R91⑦:"),
        # ⑦b 去掉跨块 overlap 的 memmove（跨块匹配被漏掉 / 越界写堆）⇒ R91⑦ 报红。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "                    memmove(base, base.advanced(by: total - overlap), overlap)",
         "                    _ = base",
         "R91⑦:"),
        # ⑧a 自替换打包自己再抄一份 zipItem（压缩策略出现两份实现）⇒ R91⑧a 报红。
        ("Seal/Core/Renewal/SelfAppRegistrar.swift",
         "        try SigningWorkspace.writeIPA(from: payload, to: ipaURL)",
         "        try FileManager.default.zipItem(at: payload, to: ipaURL, "
         "shouldKeepParent: true, compressionMethod: .deflate)",
         "R91⑧a:"),
        # ⑧b 逐条目选压缩方法退回「一律 deflate」⇒ R91⑧b 报红。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "                compressionMethod: compressionMethod(forRelativePath: entryPath)",
         "                compressionMethod: .deflate",
         "R91⑧b:"),
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "                try writeIPAUsingStreamingWriter(\n                    payloadRoot: payloadURL,",
         "                try writeIPAUsingZIPFoundation(\n                    payloadRoot: payloadURL,",
         "R91⑧b:"),
        # ⑨a `layoutOnly` 不再跳过瘦身（开关失效，白花 30–35 秒）⇒ R91⑨a 报红。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "            if purpose == .signing {\n"
         "                try stripArm64eArchitecture(in: appURL)\n"
         "            }",
         "            if true {\n"
         "                try stripArm64eArchitecture(in: appURL)\n"
         "            }",
         "R91⑨a:"),
        # ⑨c fat 里只有 arm64e 时不再阻断（照样把 fat(arm64+arm64e) 的 dylib 瘦成 arm64）⇒ R91⑨c 报红。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "        return sawArm64e ? .blocksStripping : .irrelevant",
         "        return .irrelevant",
         "R91⑨c:"),
        # ⑨b 把「会改变扩展集合」的步骤也塞进 `purpose` 开关 ⇒ R91⑨b 报红。
        ("Seal/Infrastructure/Signing/SigningWorkspace.swift",
         "            try rejectUnsupportedBundles(in: appURL)\n",
         "            if purpose == .signing { try rejectUnsupportedBundles(in: appURL) }\n",
         "R91⑨b:"),
        # ⑩ profile-only 那处 `prepare` 改回 `.signing` ⇒ R91⑩ 报红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "            purpose: .layoutOnly\n",
         "            purpose: .signing\n",
         "R91⑩:"),
        # ⑪ 四条关键单测被改名（不变量没人守）⇒ R91⑪ 报红。
        ("Vendor/CodeSignKit/Tests/CodeDirectoryBuilderTests.swift",
         "func sizeMatchesBuildLengthForManyShapes()",
         "func sizeMatchesBuildLengthLegacy()",
         "R91⑪:"),
        ("Vendor/CodeSignKit/Tests/MachOSignerTests.swift",
         "func signingIsUnaffectedByHowTheInputDataWasLoaded()",
         "func signingLegacy()",
         "R91⑪:"),
        ("Vendor/CodeSignKit/Tests/CMSSignerTests.swift",
         "func repeatedAccessIsStableAndKeepsTheOriginalError()",
         "func repeatedAccessLegacy()",
         "R91⑪:"),
        ("SealTests/Signing/SigningWorkspaceTests.swift",
         "func layoutOnlyKeepsMappingsAndExtensionSetIdenticalToSigning()",
         "func layoutOnlyLegacy()",
         "R91⑪:"),
        # ── R112：2026-10-03 签名/续签提速三件套 ──
        # ① 页哈希退回裸 swift-crypto（丢掉 CryptoKit 硬件加速）⇒ R112① 报红。
        ("Vendor/CodeSignKit/Sources/CodeDirectoryBuilder.swift",
         "                    return FastSHA256.hashPage(page)",
         "                    var hasher = SHA256()\n"
         "                    hasher.update(bufferPointer: page)\n"
         "                    return Data(hasher.finalize())",
         "R112①:"),
        # ①b 资源哈希退回裸 swift-crypto ⇒ R112① 报红。
        ("Vendor/CodeSignKit/Sources/CodeResourcesBuilder.swift",
         "            let sha256 = FastSHA256.hash(data: fileData)",
         "            let sha256 = Data(SHA256.hash(data: fileData))",
         "R112①:"),
        # ③b addAppID 成功后不再失效缓存（后一个 App 拿旧列表匹配）⇒ R112③b 报红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                        appID = createdBox.value\n"
         "                        // 批量缓存失效：新建的 App ID 已落地，同一批量里后一个 App\n"
         "                        // 不能拿着缺它的旧列表去匹配（见文件头 MARK 注释）。\n"
         "                        invalidateAppIDsCache(forTeamIdentifier: team.identifier)",
         "                        appID = createdBox.value\n"
         "                        // cache invalidation removed",
         "R112③b:"),
        # ③c 恢复性重拉不再 bypass（拿缓存糊弄「再看一眼」）⇒ R112③b 报红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "                        let refreshed = try await fetchAppIDs(team: team, session: session, bypassCache: true)",
         "                        let refreshed = try await fetchAppIDs(team: team, session: session)",
         "R112③b:"),
        # ③d-1 会话验证的实时结果不再回填共享缓存（主流程又冷拉一次）⇒ R112③d 报红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "        await teamCache.store(box.value, accountIdentifier: account.identifier)",
         "        // backfill removed",
         "R112③d:"),
        # ③d-2 协调器不再把共享缓存传给库存服务（它自己再拉一次）⇒ R112③d 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "        let inventoryService = ApplePortalInventoryService(teamCache: portal.teamCache)",
         "        let inventoryService = ApplePortalInventoryService()",
         "R112③d:"),
        # ④a planner 默认改成过滤（手动全量续签被静默缩水）⇒ R112④a 报红。
        ("Seal/Core/Renewal/RefreshPlanner.swift",
         "        predictiveWindow: TimeInterval? = nil",
         "        predictiveWindow: TimeInterval? = PredictiveRenewalPolicy.baseWindow",
         "R112④a:"),
        # ④b 后台改回走 refreshPredictive（触发不再全量续签）⇒ R112④b 报红。
        #    ⚠️ 锚点必须带上分支注释：本函数里手动分支也是 refreshAll，
        #    裸换 `refreshAll`→`refreshPredictive` 会误伤手动分支。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "                // 🔴 快捷指令触发 = 全量续签（2026-10-03 用户明确要求）：\n"
         "                // 触发就走续签，不做预测式过滤。之前预测式（48h 窗口）让测试连点时\n"
         "                // 每轮 0 个纳入、静默结束 —— 用户要的是\"点了就有动作\"。\n"
         "                result = try await renewalCoordinator.refreshAll(triggerSource: triggerSource, progress: progress)\n"
         "            }\n"
         "            // 拿到结果就发通知",
         "                // 🔴 快捷指令触发 = 全量续签（2026-10-03 用户明确要求）：\n"
         "                // 触发就走续签，不做预测式过滤。之前预测式（48h 窗口）让测试连点时\n"
         "                // 每轮 0 个纳入、静默结束 —— 用户要的是\"点了就有动作\"。\n"
         "                result = try await renewalCoordinator.refreshPredictive(triggerSource: triggerSource, progress: progress)\n"
         "            }\n"
         "            // 拿到结果就发通知",
         "R112④b:"),
        # ④c 后台 total == 0 改回弹 SEAL-RENEW-001（莫名其妙的过期 alert）⇒ R112④c 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         '                        code: "SEAL-RENEW-029"',
         '                        code: "SEAL-RENEW-001"',
         "R112④c:"),
        # ⑤ 关键单测被改名（不变量没人守）⇒ 对应断言报红。
        # ⚠️ `hashPageMatchesReference` 是 R112② 断言的（一致性单测），不是 R112⑤ ⇒
        # 期望前缀必须是 R112②:，写 R112⑤: 会让自检误报。
        ("Vendor/CodeSignKit/Tests/FastSHA256Tests.swift",
         "func hashPageMatchesReference()",
         "func hashPageLegacy()",
         "R112②:"),
        ("SealTests/Renewal/PredictiveRenewalPolicyTests.swift",
         "func windowWidensForWeeklyTrigger()",
         "func windowLegacy()",
         "R112⑤:"),

        # ── R133：签名被双重认证中断后自动续跑 ──
        # ① 进度页跳走前不再存上下文（验证完无从续跑）⇒ R133① 报红。
        ("Seal/Features/Apps/SigningProgressView.swift",
         "        viewModel.stashInterruptedSigningForReauthentication()",
         "        // stash removed",
         "R133①:"),
        # ② 账号落库后不再发验证成功通知（AppsViewModel 等不到）⇒ R133② 报红。
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "            name: .sealAccountReverified,",
         "            name: .sealRenewalCompleted,",
         "R133②:"),

        # ── R134：灵动岛配对终态呈现 ──
        # ① 完成态保留退回 15 秒 ⇒ R134① 报红。
        ("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift",
         "    private static let completionLifetime: TimeInterval = 30",
         "    private static let completionLifetime: TimeInterval = 15",
         "R134①:"),
        # ② 终态不再先 update 送达（只剩 end 附带内容）⇒ R134① 报红。
        # （锚点 2026-10-22 随 R137 迁移：终态 update 已带 alertConfiguration。）
        ("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift",
         "            await activityForEnd.update(content, alertConfiguration: alertConfiguration)\n",
         "",
         "R134①:"),
        # ②b 终态提交里恢复 end（147 真机「配对完成岛消失」的平台语义坑）⇒ R134① 报红。
        ("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift",
         "            await activityForEnd.update(content, alertConfiguration: alertConfiguration)\n",
         "            await activityForEnd.update(content, alertConfiguration: alertConfiguration)\n            await activityForEnd.end(content, dismissalPolicy: .after(dismissalDate))\n",
         "R134①:"),
        # ③ 完成路径不再申请后台执行时间（改名即脱钩）⇒ R134② 报红。
        ("Seal/Features/Settings/SettingsViewModel.swift",
         '                withName: "Seal Pairing Completion"',
         '                withName: "Seal Pairing Legacy"',
         "R134②:"),
        # ④ 导入成功后不再等待完成态提交 ⇒ R134② 报红。
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "            await pairingLiveActivity.awaitPendingOperation()\n"
         "            await installChannel?.reset()",
         "            await installChannel?.reset()",
         "R134②:"),

        # ── R135：本机证据不足时交给设备核验 ──
        ("Seal/Features/Apps/AppsViewModel.swift",
         "reconcileInstalledAppsWithDevice(userInitiated: userInitiated, records: unresolved)",
         "reconcileInstalledAppsWithDevice(userInitiated: userInitiated, records: [])",
         "R135①:"),

        # ── R136：共享 Team 缓存读出装箱 ──
        # ① 缓存返回值脱箱（直接返回存储数组）⇒ R136① 报红（且 CI 编译失败）。
        ("Seal/Infrastructure/Signing/PortalTeamCache.swift",
         "        return LegacyBox(entry.teams)",
         "        return entry.teams",
         "R136①:"),
        # ② 调用点不取 .value ⇒ R136① 报红。
        ("Seal/Infrastructure/Signing/ApplePortalCertificateService.swift",
         "            return cached.value",
         "            return cached",
         "R136①:"),
        # ③ 缓存单测漏改 .value（合并推送首轮 CI 的实际漏网点）⇒ R136① 报红。
        ("SealTests/Signing/PortalReadCacheTests.swift",
         "        #expect(fresh?.value.first?.identifier == \"TEAM123456\")",
         "        #expect(fresh?.first?.identifier == \"TEAM123456\")",
         "R136①:"),

        # ── R137：灵动岛配对三态呈现 ──
        # ① 配对码退回静默 update + 设 stale（码到了不弹、输码途中岛被收）⇒ R137① 报红。
        ("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift",
         "            await activityForUpdate.update(\n"
         "                .init(state: Self.codeState(code), staleDate: nil),\n"
         "                alertConfiguration: Self.codeAlertConfiguration(code)\n"
         "            )",
         "            await activityForUpdate.update(\n"
         "                .init(state: Self.codeState(code), staleDate: Date().addingTimeInterval(180))\n"
         "            )",
         "R137①:"),
        # ② 成功态文案回退「配对完成」⇒ R137② 报红。
        ("SealLiveActivity/PairingLiveActivityWidget.swift",
         "        case .paired: return \"配对成功\"",
         "        case .paired: return \"配对完成\"",
         "R137②:"),
        # ③ 终态 update 丢掉 alertConfiguration（完成态不弹出展开）⇒ R137② 报红。
        ("Seal/Infrastructure/Pairing/PairingLiveActivityController.swift",
         "            await activityForEnd.update(content, alertConfiguration: alertConfiguration)",
         "            await activityForEnd.update(content)",
         "R137②:"),

        # ── R138：更新下载 ──
        # ① 后台会话标识被改（系统侧任务与接管记录对不上）⇒ R138① 报红。
        ("Seal/Infrastructure/UpdateIPADownloader.swift",
         'static let backgroundSessionIdentifier = "eu.seal.update-ipa-download"',
         'static let backgroundSessionIdentifier = "eu.seal.update-ipa-download-v2"',
         "R138①:"),
        # ② 校验失败码被改（View 映射认不出 506）⇒ R138④ 报红。
        ("Seal/Infrastructure/UpdateIPADownloader.swift",
         'static let failureCode = "SEAL-UPDATE-DL-506"',
         'static let failureCode = "SEAL-UPDATE-DL-505"',
         "R138④:"),

        # ── R139：就绪门 ──
        # 复查次数被放大（最坏等待失控、快路径被拖慢）⇒ R139① 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "static let maxAttempts = 4",
         "static let maxAttempts = 40",
         "R139①:"),

        # ── R140：待更新保护 ──
        # 判据改回只认指纹（同指纹导入指纹为 nil ⇒ 误删回归）⇒ R140① 报红。
        ("Seal/Core/Renewal/SelfAppIdentity.swift",
         "record.isSeal && record.replacesInstalledAppID != nil",
         "record.isSeal && record.pendingUpdateSourceFingerprint != nil",
         "R140①:"),

        # ── R141：抽屉仲裁 ──
        # 250ms 硬等被塞回交接路径 ⇒ R141② 报红。
        ("Seal/Features/Apps/AppsRootView.swift",
         "sheetArbiter.request(.batchResult)",
         "Task.sleep(for:.milliseconds(250))\n            sheetArbiter.request(.batchResult)",
         "R141②:"),

        # ── R142：证书页判据 ──
        # 悬空分流判据被改恒真（绑定还在也走 Team 分流）⇒ R142① 报红。
        ("Seal/Features/Settings/CertificatesRootView.swift",
         "knownAccountIDs.contains(boundAccountID) == false",
         "knownAccountIDs.contains(boundAccountID) == true",
         "R142①:"),
        # 取源统一被绕过一处（计数跌破 7）⇒ R142② 报红。
        ("Seal/Features/Settings/SigningCertificateSettingsView.swift",
         "effectiveCertificateSerialNumber(for: account)",
         "account.certificateSerialNumber ?? \"\"",
         "R142②:"),

        # ── R143：anisette 归因 ──
        # 分类器的归因分支被换成别的结论（顺序断言找不到标记串）⇒ R143② 报红。
        ("Seal/Core/Import/FailureClassifier.swift",
         "AppleServiceFailurePolicy.transportAttribution(for: error) == .anisetteServersUnreachable",
         "AppleServiceFailurePolicy.transportAttribution(for: error) == .appleServiceUnreachable",
         "R143②:"),

        # ── R144：凭据不丢失 ──
        # 删号改回真删 secret ⇒ R144③ 报红。
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "try await keychain.detach(accountID: account.id)",
         "try await keychain.delete(accountID: account.id)",
         "R144③:"),

        # ── R145：日志去重 ──
        # append 绕过合并（恒不合并）⇒ R145① 报红。
        ("Seal/Infrastructure/Diagnostics/SealLogStore.swift",
         "LogDedupPolicy.merging(entry, into: buffer)",
         "nil",
         "R145①:"),

        # ── R146：已登录 ID 不许人为失效 ──
        # 全兜底匹配被摘掉 ⇒ R146① 报红。
        ("Seal/Infrastructure/Security/KeychainVault.swift",
         "CredentialIdentityMatcher.match(",
         "CredentialIdentityMatcher.noMatch(",
         "R146①:"),
        # 空标识改成放行（认错人）⇒ R146① 报红。
        ("Seal/Core/Accounts/CredentialIdentityMatcher.swift",
         "accountIdentifier.isEmpty == false",
         "accountIdentifier.isEmpty == true",
         "R146①:"),
        # 调用点不再传账号标识 ⇒ R146② 报红。
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "accountIdentifier: account.accountIdentifier",
         "accountIdentifier: nil",
         "R146②:"),

        # ── R147：抽屉全域仲裁 ──
        # 仲裁器不再注入应用页（各行其是）⇒ R147① 报红。
        ("Seal/App/RootTabView.swift",
         "sheetArbiter: $sheetArbiter",
         "sheetArbiter: $otherArbiter",
         "R147①:"),
        # 图标交接的 onDismiss 被摘掉（回硬等形态）⇒ R147② 报红。
        ("Seal/Features/Apps/AppSigningSheet.swift",
         "onDismiss: performPendingIconAction",
         "onDismiss: performNothing",
         "R147②:"),
        # 接管任务又一律降级 .fresh ⇒ R147③ 报红。
        ("Seal/Infrastructure/UpdateIPADownloader.swift",
         "attemptKind: matchedRecord?.attemptKind ?? .fresh",
         "attemptKind: .fresh",
         "R147③:"),

        # ── R148：更新包转交窗口不许丢失 ──
        # 校验通过后不再写完成登记（窗口里被杀即成孤儿）⇒ R148① 报红。
        ("Seal/Infrastructure/UpdateIPADownloader.swift",
         "UpdateDownloadCompletedStore.save(",
         "UpdateDownloadCompletedStore.saveDisabled(",
         "R148①:"),
        # 更新导入绕开自更新身份检查 ⇒ R148② 报红。
        ("Seal/App/RootTabView.swift",
         "await appsViewModel.importSelfUpdateFile(url)",
         "await appsViewModel.importSelectedFile(url, autoOpenSigning: true)",
         "R148②:"),

        # ── R149：微信/QQ 液态玻璃 ──
        # 指定名单被改名/扩围 ⇒ R149① 报红。
        ("Seal/Features/Glass/SealGlassPolicy.swift",
         'case .weChat: "com.tencent.xin"',
         'case .weChat: "com.tencent.xin2"',
         "R149①:"),
        # 长按液态玻璃入口被摘掉 ⇒ R149② 报红。
        ("Seal/Features/Apps/AppsRootView.swift",
         "Button(glassMenuTitle(for: glassTarget))",
         "Button(glassMenuTitle(for: glassTarget) + \"\")",
         "R149②:"),
        # 错误码登记被改号 ⇒ R149③ 报红。
        ("docs/error-catalog/glass.json",
         '"code": "SEAL-GLASS-001"',
         '"code": "SEAL-GLASS-101"',
         "R149③:"),

        # ── R113：导入按钮真液态玻璃 ──
        # ① 退回手贴 glassEffect（假玻璃又回来了）⇒ R113① 报红。
        ("Seal/Features/Apps/AppsRootView.swift",
         "                .buttonStyle(.glass)\n                .buttonBorderShape(.circle)",
         "                .buttonStyle(ImportGlassButtonStyle())",
         "R113①:"),
        # ② 旧 ImportGlassButtonStyle 被恢复 ⇒ R113② 报红。
        ("Seal/Features/Apps/AppsRootView.swift",
         "private struct ImportFallbackButtonStyle: ButtonStyle {",
         "private struct ImportGlassButtonStyle: ButtonStyle {\n"
         "    @Environment(\\.accessibilityReduceTransparency) private var reduceTransparency",
         "R113②:"),

        # R113③：label 又被加回 44x44 frame（玻璃撑大）⇒ R113③ 报红。
        ("Seal/Features/Apps/AppsRootView.swift",
         '                Image(systemName: "plus")\n'
         '                    .font(.system(size: 21, weight: .semibold))\n'
         '                    .foregroundStyle(Color.sealAccent)\n'
         '                    // ⚠️',
         '                Image(systemName: "plus")\n'
         '                    .font(.system(size: 21, weight: .semibold))\n'
         '                    .foregroundStyle(Color.sealAccent)\n'
         '                    .frame(width: 44, height: 44)\n'
         '                    // ⚠️',
         "R113③:"),

        # ── R117：并行续签 ──
        # ① 退回串行（task group 被删）⇒ R117① 报红。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "        try await withThrowingTaskGroup(of: (Int, ProcessItemOutcome, RenewalRoundItem).self) { group in",
         "        // serial fallback",
         "R117①:"),
        # ② 路径信号退回单变量（并行竞态回来）⇒ R117② 报红。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "    private var renewalExecutionPaths: [UUID: RenewalExecutionPath] = [:]",
         "    private var currentRenewalExecutionPath: RenewalExecutionPath?",
         "R117②:"),
        # ③ 注入排队被删（351 抛错回来）⇒ R117③ 报红。
        ("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift",
         "        while isBusy {\n            try Task.checkCancellation()",
         "        while false {\n            try Task.checkCancellation()",
         "R117③:"),
        # ── R85：Seal 首次本机私钥接管 ──
        # 纯函数若不再要求无私钥的 Seal 进入完整重签 ⇒ R85⑪ 报红。
        ("Seal/Core/Renewal/SelfSigningIdentity.swift",
         "return signerHasLocalPrivateKey == false",
         "return true",
         "R85⑪:"),
        # ④ 若预测时漏查 Seal 运行签名者的本机私钥，首次接管会进并行组并被自替换杀进程。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "if SelfSigningBootstrapPolicy.requiresFullResign(\n"
         "                isSeal: true,\n"
         "                signerSerialNumber: liveIdentity.certificateSerialNumber,\n"
         "                signerHasLocalPrivateKey: signerHasLocalPrivateKey\n"
         "            ) {",
         "if false {",
         "R117④:"),

        # ── R92：后台触发的通道时序 / 通道瞬时重试 / 未预期错误可观测 ──
        # ① 点火前不再等通道（退回「拿到容器就续签」）⇒ R92① 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            await self.awaitDeviceChannelBeforeBackgroundRenewal()\n",
         "",
         "R92①:"),
        # ①b 把等待挪到点火**之后**（顺序反了）⇒ R92① 报红。
        #    ⚠️ 2026-09-27：`refreshAllFromBackgroundTrigger` 里在等待与点火之间插入了
        #    「让位」闸门，旧锚点（等待紧跟 `self.refreshAll()`）已不存在 ⇒ 改成
        #    「在等待之前先插一次 `self.refreshAll()`」：`index(await) > index(refreshAll)`
        #    同样能把顺序判据打红（变异不必是合法 Swift，只需让判据落空）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            await self.awaitDeviceChannelBeforeBackgroundRenewal()\n",
         "            self.refreshAll()\n"
         "            await self.awaitDeviceChannelBeforeBackgroundRenewal()\n",
         "R92①:"),
        # ② 等待退化成弱判据 `isReady()`（裸 TCP 探测）。
        #    ⚠️ 锚点必须带上下文：`_ = try await installChannel.start()` 在 AppsViewModel 里
        #    出现 3 次（`refreshSigningChannel` / `beginSigningChannel` / 这里），
        #    只替换第一处 ⇒ 变异**不会**碰到等待函数 ⇒ 白写一条变异。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "            _ = try await installChannel.start()\n"
         "            failureDetail = nil",
         "            _ = await installChannel.isReady()\n"
         "            failureDetail = nil",
         "R92②:"),
        # ②b 顺手清掉失败熔断（每次后台触发都白等一轮 75 秒诊断）⇒ R92② 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        guard let installChannel else { return }\n        let startedAt = Date()",
         "        guard let installChannel else { return }\n"
         "        await installChannel.clearFailureCooldown()\n        let startedAt = Date()",
         "R92②:"),
        # ③ `-008` 被改名（代码与码表脱节）⇒ R92③ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         'code: "SEAL-BACKGROUND-008"',
         'code: "SEAL-BACKGROUND-008x"',
         "R92③:"),
        # ③b 码表里漏登记 `-009` ⇒ R92③ 报红。
        ("docs/qa/log-code-index.md",
         "SEAL-BACKGROUND-009",
         "SEAL-BACKGROUND-009x",
         "R92③:"),
        # ④ 等不到通道就 early return（等于把功能关掉）⇒ R92④ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        if let failureDetail {",
         "        if let failureDetail {\n            return",
         "R92④:"),
        # ⑤ `MinimuxerError` 的 case 换序（判据静默失效）⇒ R92⑤ 报红。
        ("Vendor/Minimuxer/Sources/MinimuxerError.swift",
         "    case NoDevice\n    case NoConnection",
         "    case NoConnection\n    case NoDevice",
         "R92⑤:"),
        # ⑤b 码集合多收 `PairingFile`（记录问题被当成瞬时抖动）⇒ R92⑤ 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         "transientChannelErrorCodes: Set<Int> = [0, 1]",
         "transientChannelErrorCodes: Set<Int> = [0, 1, 2]",
         "R92⑤:"),
        # ⑤c 错误域写错（判据恒假）⇒ R92⑤ 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         'minimuxerErrorDomain = "Minimuxer.MinimuxerError"',
         'minimuxerErrorDomain = "MinimuxerError"',
         "R92⑤:"),
        # ⑤d `Error` 重载被改名（调用点只能拿 `Error`；判据必须保留「可构造输入」的那个入口）
        #    ⇒ R92⑤ 报红。⚠️ 改名而不是删掉：**保持这条变异仍能编译**，
        #    这样「断言有没有判别力」与「Swift 能不能编译」两件事互不干扰。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         "    static func isTransientChannelFailure(_ error: Error) -> Bool {",
         "    static func channelTransientFailure(_ error: Error) -> Bool {",
         "R92⑤:"),
        # ⑥ 通道判定被删（退回「只重试网络错误」）⇒ R92⑥ 报红。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "        if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }\n",
         "",
         "R92⑥:"),
        # ⑦ 通道退避被调回网络基数（重试必然撞在通道还没恢复时）⇒ R92⑦ 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         "channelRetryDelayNanoseconds: UInt64 = 8_000_000_000",
         "channelRetryDelayNanoseconds: UInt64 = 2_000_000_000",
         "R92⑦:"),
        # ⑧ `SEAL-SIGN-500` 的用户文案带回 `[域 码]` 术语 ⇒ R92⑧ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         'reason: "签名失败了，遇到了未知错误。\\(ImportFailure.sendLogToAuthor)。"',
         'reason: "签名失败了，遇到了未知错误。\\n[\\(nsError.domain) \\(nsError.code)]"',
         "R92⑧:"),
        # ⑧b `SEAL-SELF-109` 的用户文案带回 `[域 码]` 术语 ⇒ R92⑧ 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         'reason: "Seal 更新失败了，请重试。"',
         'reason: "Seal 更新失败了，请重试。\\n[\\(nsError.domain) \\(nsError.code)]"',
         "R92⑧:"),
        # ⑨ 关键单测被改名（不变量没人守）⇒ R92⑨ 报红。
        ("SealTests/Renewal/DeviceChannelTransientPolicyTests.swift",
         "func pairingFileIsDeliberatelyNotTransient()",
         "func pairingFileIsTransient()",
         "R92⑨:"),
        # ⑩ 通道码表里漏掉一个真实存在的码（该重试的认不出来）⇒ R92⑩ 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         '        "SEAL-INSTALL-706b",  // 设备连接失败（超时 / 网络不可达 / 无设备）\n',
         '',
         "R92⑩:"),
        # ⑩b 通道码表里混进安装阶段 / 超时码（重试会造并发 installd）⇒ R92⑩ 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         '        "SEAL-VPN-001",       // 签名完成后仍无法连接设备完成安装\n',
         '        "SEAL-VPN-001",\n        "SEAL-INSTALL-702t",\n',
         "R92⑩:"),
        # ⑩c `Error` 重载不再优先按 `ImportFailure` 的码判（安装链路的通道码静默落空）⇒ R92⑩b 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         "        if let failure = error as? ImportFailure {\n"
         "            return isTransientChannelFailure(failure)\n"
         "        }\n",
         "",
         "R92⑩b:"),
        # ⑩d 续签重试把通道判定挪到 `SEAL-NET-` 分支之后（等于没加）⇒ R92⑩c 报红。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         '        if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }\n'
         '        if let failure = error as? ImportFailure {\n'
         '            return failure.code.hasPrefix("SEAL-NET-")\n'
         '        }\n',
         '        if let failure = error as? ImportFailure {\n'
         '            return failure.code.hasPrefix("SEAL-NET-")\n'
         '        }\n'
         '        if DeviceChannelTransientPolicy.isTransientChannelFailure(error) { return true }\n',
         "R92⑩c:"),
        # ⑪ 把「已有操作在进行」的码从码表里删掉（用户报「点了没反应」时无从判读）⇒ R92⑪ 报红。
        ("docs/qa/log-code-index.md",
         "`SEAL-OP-002`",
         "`SEAL-OP-902`",
         "R92⑪:"),

        # ── R93：profile-only 续签的「超时污染」必须能自愈 ──
        # ① `consume()` 不再回读原值（恒返回 true ⇒ 每项续签都白重置一次通道）⇒ R93① 报红。
        ("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift",
         "        let wasTainted = isTainted",
         "        let wasTainted = true",
         "R93①:"),
        # ②a actor 内不再消费污染标记（一次超时毒掉后续全部续签）⇒ R93② 报红。
        ("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift",
         "        if taint.consume() {\n            await onProgress(.healingTaint)\n            profileServiceWarmUntilUptime = nil\n            await channel.reset()",
         "        if false {\n            await onProgress(.healingTaint)\n            profileServiceWarmUntilUptime = nil\n            await channel.reset()",
         "R93②:"),
        # ②b `reset()` 之后不再重新 `start()`（传输退回 Lockdown、自愈后第一次注入必失败）⇒ R93② 报红。
        ("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift",
         "            _ = try await channel.start()\n            await onTaintHealed()",
         "            await onTaintHealed()",
         "R93②:"),

        # ── R94：通道就绪原因可判读 + 掉线自愈 ──
        # ① vendor 的 case 改名而映射不同步（该原因静默落进 unknown）⇒ R94① 报红。
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "        case noVPNInterface\n",
         "        case noVpnInterface\n",
         "R94①:"),
        # ①b Seal 侧映射漏掉一个 rawValue ⇒ R94① 报红。
        ("Seal/Core/Renewal/ChannelReadinessPolicy.swift",
         '        case "noVPNInterface":\n',
         '',
         "R94①:"),
        # ①c 嵌套类型写成裸名（`cannot find type in scope`，整档 swift-regression 红）⇒ R94① 报红。
        #     2026-09-27 CI 实测踩到过这一条 —— 静态守卫钉住，别等编译器。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "-> Minimuxer.MinimuxerReadyVerdict?",
         "-> MinimuxerReadyVerdict?",
         "R94①:"),
        # ② 安装入口退回裸 `isReady()`（失败原因丢失）⇒ R94② 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        try await requireReady()\n",
         "        guard await isReady() else { throw Self.channelNotReadyFailure }\n",
         "R94②:"),
        # ③ 通道里自抄一张分类表（两张表迟早漂移）⇒ R94③ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        switch ChannelReadinessPolicy.cause(fromIssueRawValue: issueRawValue) {\n",
         "        switch issueRawValue {\n",
         "R94③:"),
        # ④ reset 之后不再作废 Swift 侧缓存（重试撞死会话）⇒ R94④ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                    invalidateCachedSession()\n"
         "                    await waitForNetworkRefresh(rounds: 4",
         "                    await waitForNetworkRefresh(rounds: 4",
         "R94④:"),
        # ⑤ 掉线判定不再接线（缓存不被作废）⇒ R94⑤ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        guard DeviceChannelVPNDropPolicy.isVPNDrop(error) else { return }\n",
         "",
         "R94⑤:"),
        # ⑤b `SEAL-VPN-003` 不再登记进码索引 ⇒ R94⑤ 报红。
        ("docs/qa/log-code-index.md",
         "`SEAL-VPN-003`",
         "`SEAL-VPN-903`",
         "R94⑤:"),
        # ⑥ 关键单测被改名（不变量没人守）⇒ R94⑥ 报红。
        ("SealTests/Renewal/DeviceChannelVPNDropPolicyTests.swift",
         "func deterministicRejectionsAreNotDrops()",
         "func deterministicRejectionsAreDrops()",
         "R94⑥:"),

        # ── R95：RemotePairing 端口自愈 ──
        # ① 服务类型列表漏一个（那个类型的 NWBrowser 静默无结果）⇒ R95① 报红。
        ("Seal/Core/Renewal/RemotePairingPortPolicy.swift",
         '        "_remotepairing-pairable-host._tcp",\n',
         "",
         "R95①:"),
        # ② 触发条件退回数字区间（709 也被算成「端口不对」）⇒ R95② 报红。
        ("Seal/Core/Renewal/RemotePairingPortPolicy.swift",
         "        return reprobeFailureCodes.contains(failureCode)\n",
         '        return failureCode.hasPrefix("SEAL-INSTALL-71")\n',
         "R95②:"),
        # ③ 安装失败那一处不再重查端口（只剩诊断一处）⇒ R95③ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         'await adoptDiscoveredRemotePairingPort(reason: "安装失败后")\n',
         "",
         "R95③:"),
        # ③b 换端口挪到 reset 之后（重建那一轮仍撞旧端口）⇒ R95③ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "            await reprobeRemotePairingPortIfNeeded(afterFailure: diagnostics.failure)\n"
         "            await reset()\n",
         "            await reset()\n"
         "            await reprobeRemotePairingPortIfNeeded(afterFailure: diagnostics.failure)\n",
         "R95③:"),
        # ④ 采纳不再同步给 Rust 侧（连接仍用旧端口）⇒ R95④ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        Minimuxer.setRemotePairingPort(newPort)\n",
         "",
         "R95④:"),
        # ④b `SEAL-VPN-004` 不再登记进码索引 ⇒ R95④ 报红。
        ("docs/qa/log-code-index.md",
         "`SEAL-VPN-004`",
         "`SEAL-VPN-904`",
         "R95④:"),
        # ⑤ Rust 侧换端口不再写入状态（连接仍连 49152）⇒ R95⑤ 报红。
        ("Vendor/Minimuxer/RustBridge/src/idevice_support/rsd.rs",
         "        state.port = port;\n",
         "",
         "R95⑤:"),
        # ⑤b FFI 被改名（Swift 侧改了没用）⇒ R95⑤ 报红。
        # ⚠️ 新名必须**不含**原名作为子串（`..._port_v2` 会含 ⇒ 变异不生效、白跑一轮）。
        ("Vendor/Minimuxer/RustBridge/src/bridge_idevice.rs",
         "pub extern \"C\" fn rust_bridge_idevice_set_remote_pairing_port(port: u16) {",
         "pub extern \"C\" fn rust_bridge_idevice_remote_pairing_port(port: u16) {",
         "R95⑤:"),
        # ⑥ 关键单测被改名（不变量没人守）⇒ R95⑥ 报红。
        ("SealTests/Renewal/RemotePairingPortPolicyTests.swift",
         "func siblingCodesDoNotTriggerReprobe()",
         "func siblingCodesDoTriggerReprobe()",
         "R95⑥:"),
        # ── R96：单应用续签的通道瞬时重试 ──
        # ① 单签重试预算被调回 1（等于把重试关掉）⇒ R96① 报红。
        ("Seal/Core/Renewal/DeviceChannelTransientPolicy.swift",
         "static let singleAppMaxAttempts = 3",
         "static let singleAppMaxAttempts = 1",
         "R96①:"),
        # ①b 单签不再用共享词表（本地另判）⇒ R96① 报红。
        # ⚠️ 新名不含原名作为子串（`shouldRetryDisabled(` 后紧跟的不是 `(` ⇒ 锚点不匹配）。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "RenewalCoordinator.isRetryable(error)",
         "RenewalCoordinator.isRetryableDisabled(error)",
         "R96①:"),
        # ② 重试前不再恢复设备通道（复用缓存 ⇒ 重试撞同一个死会话）⇒ R96② 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "try await signingCoordinator.recoverInstallChannel(",
         "try await signingCoordinator.recoverInstallChannelDisabled(",
         "R96②:"),
        # ②b 恢复动作本体被改成「一律清熔断」（通道类不再 reset ⇒ 重试仍撞死会话）⇒ R96②b 报红。
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "let reset = DeviceChannelTransientPolicy.requiresChannelResetBeforeRetry(error)",
         "let reset = false",
         "R96②b:"),
        # ③ 通道失败退回笼统的 `SEAL-SIGN-500`（用户看不到「去开 LocalDevVPN」）⇒ R96③ 报红。
        ("Seal/Core/Import/FailureClassifier.swift",
         'code: "SEAL-SIGN-504"',
         'code: "SEAL-SIGN-500"',
         "R96③:"),
        # ③b `SEAL-SIGN-504` 不再登记进码索引 ⇒ R96③ 报红。
        ("docs/qa/log-code-index.md",
         "`SEAL-SIGN-504`",
         "`SEAL-SIGN-904`",
         "R96③:"),
        # ③c `SEAL-SIGN-504` 不再路由到 LocalDevVPN 页（「恢复」按钮无处可去）⇒ R96③ 报红。
        ("Seal/Features/Settings/InstallFailureSettingsRoute.swift",
         '"SEAL-SIGN-504"',
         '"SEAL-SIGN-904"',
         "R96③:"),
        # ④ 归类函数不再是 `nonisolated`（测试 target 调不到，判据无人守）⇒ R96④ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "nonisolated static func signingFailure(\n",
         "private static func signingFailure(\n",
         "R96④:"),
        # ④b 关键单测被改名（不变量没人守）⇒ R96④ 报红。
        ("SealTests/Renewal/DeviceChannelTransientPolicyTests.swift",
         "func shouldRetryRespectsBudgetAndChannelJudgement()",
         "func shouldRetryIgnoresBudget()",
         "R96④:"),
        # ── R97：批量的通道恢复（与单签同源）──
        # ① 批量重试前不再恢复设备通道（重试撞同一个死会话）⇒ R97① 报红。
        ("Seal/Core/Renewal/RenewalCoordinator.swift",
         "try await signingCoordinator.recoverInstallChannel(",
         "try await signingCoordinator.recoverInstallChannelDisabled(",
         "R97①:"),
        # ③ `SEAL-RENEW-503` 不再登记进码索引 ⇒ R97③ 报红。
        ("docs/qa/log-code-index.md",
         "`SEAL-RENEW-503`",
         "`SEAL-RENEW-903`",
         "R97③:"),
        # ── R98：安装失败取词与终端判定同源 ──
        # ① `installationFailure` 退回 `diagnostic` 取词（对 ImportFailure 只拿到 title）⇒ R98① 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        let detail = errorDetail(error)\n",
         "        let detail = diagnostic(error)\n",
         "R98①:"),
        # ── R99：dump 目录枚举失败必须 fail closed ──
        # ① 退回 `(try? ...) ?? []`（失败退化成空清单）⇒ R99① 报红。
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "        do {\n            profileURLs = try fileManager.contentsOfDirectory(",
         "        do {\n            profileURLs = (try? fileManager.contentsOfDirectory(",
         "R99①:"),
        # ── R100：日志导出也必须过脱敏 ──
        # ① 导出退回未脱敏的 `buffer.reversed()` ⇒ R100① 报红。
        ("Seal/Infrastructure/Diagnostics/SealLogStore.swift",
         "        return SealLogTextFormatter.exportText(\n            buffer.map(Self.redacted).reversed(),",
         "        return SealLogTextFormatter.exportText(\n            buffer.reversed(),",
         "R100①:"),
        # ── R101：剩余天数四舍五入 ──
        # ① 退回向下取整（刚签完显示 6 天）⇒ R101① 报红。
        ("Seal/Features/Apps/AppPresentation.swift",
         "Int((interval / 86_400).rounded())",
         "Int(interval / 86_400)",
         "R101①:"),
        # ② 紧急阈值退回按真实剩余时间（「显示 4 天却橙色」）⇒ R101② 报红。
        ("Seal/Features/Apps/AppPresentation.swift",
         "let isUrgent = days <= 3",
         "let isUrgent = interval < 4 * 86_400",
         "R101②:"),
        # ── R102：快速路径两支各自的 7 天复用校验 ──
        # ① 把快速路径的 `reuseStatus` 硬编成 `.reusable`（绕过纯函数里的 7 天门）
        #    ⇒ 次日到期的证书被签进新包 ⇒ R102① 报红。
        ("Seal/Infrastructure/Signing/ApplePortalSigningService.swift",
         "reuseStatus: SigningCertificateMaterialPolicy.reuseStatus(local)",
         "reuseStatus: .reusable",
         "R102①:"),
        # ② 抹掉纯函数里的 7 天门（`guard reuseStatus == .reusable` → `guard true`）
        #    ⇒ 非 reusable 的证书被当成可复用 ⇒ R102② 报红。
        ("Seal/Core/Signing/SigningCertificateMaterialPolicy.swift",
         "guard reuseStatus == .reusable else { return .fallThroughToSlowPath }",
         "guard true else { return .fallThroughToSlowPath }",
         "R102②:"),
        # ── R103：证书导出的安全不变量 ──
        # ① 退回「用 Apple ID 账号口令当证书密码」⇒ R103① 报红。
        ("Seal/Infrastructure/Accounts/CertificateExportHandler.swift",
         'let password = ""',
         'let password = secret.password ?? ""',
         "R103①:"),
        # ② 退回「不做 URL query 转义」⇒ R103② 报红。
        ("Seal/Infrastructure/Accounts/CertificateExportHandler.swift",
         'allowed.remove(charactersIn: ";/?:@&=+$, ")',
         'allowed.remove(charactersIn: "")',
         "R103②:"),
        # ── R104：端口不对必须归成 710 并触发端口自愈 ──
        # ① 设备标识探测退回裸 `isReady()`（原因丢失 ⇒ 误报 708）⇒ R104① 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "        guard let verdict = await readinessVerdict() else { return nil }\n",
         "        guard await isReady() else { return nil }\n",
         "R104①:"),
        # ② 最终失败不再看就绪原因（退回只看 `lastDiscoveryDetail` ⇒ 恒空 ⇒ 708）⇒ R104② 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if tunnelReachable, let issueRaw = lastReadinessIssueRaw {\n",
         "                if false, let issueRaw = lastReadinessIssueRaw {\n",
         "R104②:"),
        # ③ 循环内不再重查端口（配对校验路径失去自愈）⇒ R104③ 报红。
        ("Seal/Infrastructure/Installation/MinimuxerInstallChannel.swift",
         "                if !didReprobePort {\n"
         "                    let portLevelFailure = Self.readinessFailure(for: lastReadinessIssueRaw)\n",
         "",
         "R104③:"),
        # ④ 单测被改名（不变量没人守）⇒ R104④ 报红。
        # ⚠️ 新名必须**不含**原名作为子串（`...MapsToReprobeCode` 会含 ⇒ 变异不生效、白跑一轮）。
        ("SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift",
         "func portLevelReadinessReasonMapsToReprobeCode()",
         "func portLevelReadinessReasonMapsToCode()",
         "R104④:"),
        # ── R106：锁屏下的「快捷指令续签」钥匙串可读 + 成功后发系统通知 ──
        # ① 可访问性退回 `WhenUnlockedThisDeviceOnly`（锁屏读不到 ⇒ 后台续签全失败）⇒ R106① 报红。
        ("Seal/Infrastructure/Security/KeychainAccessibility.swift",
         "static let value: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly",
         "static let value: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly",
         "R106①:"),
        # ② 只留 `SealApp.init()` 一个调用点（锁屏冷启动迁移被拒后没人补做）⇒ R106② 报红。
        #    ⚠️ 2026-10-08：第二处调用点实际缩进是 24/28 空格（原锚点按 16/20 写）⇒
        #    匹配不到、变异空转。按当前真实缩进修正。
        ("Seal/App/SealApp.swift",
         "                        migrateKeychainAccessibility: {\n"
         "                            container.migrateKeychainAccessibilityIfNeeded()\n",
         "                        migrateKeychainAccessibility: {\n",
         "R106②:"),
        # ③ `errorCode` 退回恒 1（真机日志又只剩 `Seal.KeychainError 1`）⇒ R106③ 报红。
        ("Seal/Infrastructure/Security/KeychainVault.swift",
         "var errorCode: Int { Int(status) }",
         "var errorCode: Int { 1 }",
         "R106③:"),
        # ④ 标记不再清位（「快捷指令失败一次 + 之后手动续签」误发通知）⇒ R106④ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        let requested = backgroundTriggerRequested\n"
         "        backgroundTriggerRequested = false\n",
         "        let requested = backgroundTriggerRequested\n",
         "R106④:"),
        # ⑤ `shouldNotify` 改成恒假（有项要续签也不发 ⇒ 全失败那一轮彻底沉默）⇒ R106④ 报红。
        ("Seal/Infrastructure/Notifications/BackgroundRenewalNotifier.swift",
         "var shouldNotify: Bool { total > 0 }",
         "var shouldNotify: Bool { false }",
         "R106④:"),
        # ⑥ 通知码改名（码表查不到 ⇒ 用户报「没收到通知」时无从判读）⇒ R106⑤ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         'code: "SEAL-BACKGROUND-015"',
         'code: "SEAL-BACKGROUND-016"',
         "R106⑤:"),
        # ⑦ 清位挪到第一条 `guard` 之后（三条不产生 result 的出口会让标记跨轮存活 ⇒
        #    「快捷指令失败一次 + 之后手动续签」误发通知）⇒ R106④ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        let wasBackgroundTriggered = consumeBackgroundTriggerFlag()\n"
         "        guard let renewalCoordinator else { return }\n",
         "        guard let renewalCoordinator else { return }\n"
         "        let wasBackgroundTriggered = consumeBackgroundTriggerFlag()\n",
         "R106④:"),
        # ⑧ 让位分流判据翻面（让位给续签也发「未执行」⇒ 与那一轮自己的结论重复）⇒ R106⑥ 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "if self.hasActiveRenewalWork == false {",
         "if self.hasActiveRenewalWork == true {",
         "R106⑥:"),
        # ── R107：应用内更新下载 IPA 的 SHA256 完整性校验 ──
        # ① `.sha256` 资产过滤退成恒 false（挑不到校验和 ⇒ 缺校验和时仍继续装）⇒ R107① 报红。
        ("Seal/Infrastructure/UpdateChecker.swift",
         'name.lowercased().hasSuffix(".sha256")',
         'false',
         "R107①:"),
        # ② 哈希比对硬编成 true（本地算出的哈希与 Release 不一致也放行）⇒ R107② 报红。
        # （0.1.52 校验下沉下载器，锚点随之改到下载器内的比对调用。）
        ("Seal/Infrastructure/UpdateIPADownloader.swift",
         "UpdateChecker.hashMatches(expected: expected, actual: actualSHA256)",
         "true",
         "R107②:"),
        # ── R108：非 Seal 自替换的批量续签结果也必须持久化 ──
        # ① 非自替换分支退回「也传 true」（把已成功的 Seal 记成等待核验 / 或退回到只留
        #    awaiting 分支持久化，结果只在内存）⇒ R108 报红。
        ("Seal/Features/Apps/AppsViewModel.swift",
         "persistPendingBatchResult(forceSealAwaiting: false)",
         "persistPendingBatchResult(forceSealAwaiting: true)",
         "R108:"),
        # ── R109：RemotePairing 端口持久化 ──
        # ① 冷启动死回默认（不再从 UserDefaults 恢复上次端口）⇒ R109 报红。
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "_remotePairingPort: UInt16 = restoredRemotePairingPort()",
         "_remotePairingPort: UInt16 = MuxerConstants.rsdPort",
         "R109:"),
        # ② 采纳后不再写回真实端口（写成固定默认）⇒ R109 报红。
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "UserDefaults.standard.set(Int(port), forKey: remotePairingPortDefaultsKey)",
         "UserDefaults.standard.set(Int(MuxerConstants.rsdPort), forKey: remotePairingPortDefaultsKey)",
         "R109:"),
        # ③ 冷启动恢复端口后不再同步 Rust（只写 Swift 内存）⇒ R109 报红。
        ("Vendor/Minimuxer/Sources/Minimuxer.swift",
         "RustIdevice.setRemotePairingPort(port)\n        return port",
         "return port",
         "R109:"),
        # ── R110：定位保活与权限不得复活 ──
        # ① 重新声明定位后台模式 ⇒ R110① 报红。
        ("project.yml",
         "        UIBackgroundModes:\n          - audio\n",
         "        UIBackgroundModes:\n          - audio\n          - location\n",
         "R110①:"),
        ("Seal/Resources/Info.plist",
         "<key>NSLocalNetworkUsageDescription</key>\n\t<string>Seal 使用本地网络发布设备配对服务，并连接此设备安装应用。</string>\n",
         "<key>NSLocalNetworkUsageDescription</key>\n\t<string>Seal 使用本地网络发布设备配对服务，并连接此设备安装应用。</string>\n"
         "\t<key>NSLocationAlwaysAndWhenInUseUsageDescription</key>\n\t<string>Seal 定位权限。</string>\n",
         "R110①:"),
        # ② 隐私政策重新声称收集定位信息 ⇒ R110② 报红。
        ("Seal/Features/Settings/PrivacyNoticeView.swift",
         "使用虚拟定位时，Seal 在前台读取设备的精确位置",
         "定位：仅当您启用后台自动续签并授予权限时使用",
         "R110②:"),
        # ③ 容器重新持有定位保活服务 ⇒ R110③ 报红。
        ("Seal/Application/AppContainer.swift",
         "    let backgroundKeepAlive: BackgroundKeepAliveService\n",
         "    let backgroundKeepAlive: BackgroundKeepAliveService\n"
         "    let locationKeepAlive: LocationKeepAliveService\n",
         "R110③:"),
        # ④ 启动或快捷指令路径重新调用定位保活 ⇒ R110④ 报红。
        ("Seal/App/SealApp.swift",
         "                container.backgroundKeepAlive.setApplicationForeground(isForeground)\n",
         "                container.backgroundKeepAlive.setApplicationForeground(isForeground)\n"
         "                container.locationKeepAlive.start()\n",
         "R110④:"),
        ("Seal/Features/Intents/SealRenewalIntent.swift",
         "            switch container.appsViewModel.refreshAllFromBackgroundTrigger() {\n",
         "            container.locationKeepAlive.start()\n"
         "            switch container.appsViewModel.refreshAllFromBackgroundTrigger() {\n",
         "R110④:"),
        # ── R111：发布成功后必须自动同步官网 ──
        # ① 把同步调用**挪到** `gh release create` 之前（注入一份）⇒ 会同步到上一版，R111① 报红。
        #    ⚠️ 只「删掉」同步步骤的话 ①–⑤ 会一起红，测不出 ① 自己的判别力 ⇒ 用「挪位」形态。
        (".github/workflows/ios-release.yml",
         '          gh release create "$TAG" "${ARGS[@]}" --repo 3188447354/MJorb-0.1.0 \\',
         '          SITE_SYNC_URL="https://ios.sealsign.eu.cc/api/update.php?action=sync"\n'
         '          gh release create "$TAG" "${ARGS[@]}" --repo 3188447354/MJorb-0.1.0 \\',
         "R111①:"),
        # ② 同步接口路径写错（`action` 不是 `sync`）⇒ 接口不存在、官网永不刷新，R111② 报红。
        (".github/workflows/ios-release.yml",
         'SITE_SYNC_URL="https://ios.sealsign.eu.cc/api/update.php?action=sync"',
         'SITE_SYNC_URL="https://ios.sealsign.eu.cc/api/update.php?action=noop"',
         "R111②:"),
        # ③ 去掉 `continue-on-error` ⇒ 官网抖动会把「发布成功」标成「发布失败」，R111③ 报红。
        (".github/workflows/ios-release.yml",
         "        continue-on-error: true\n",
         "",
         "R111③:"),
        # ④ 重试塌成一次 ⇒ 服务端撞上 GitHub 未认证限流（60 次/小时/IP）就静默停在旧版本，R111④ 报红。
        (".github/workflows/ios-release.yml",
         "for attempt in 1 2 3; do",
         "for attempt in 1; do",
         "R111④:"),
        # ⑤ 两个发布档**都要**钉住 —— 只给快速档加同步、完整档漏掉，是这仓库反复踩过的形态
        #（R60 的注释里专门写过「两个发布档必须同时钉住」）。这里对 `ios.yml` 各留一条。
        (".github/workflows/ios.yml",
         'SITE_SYNC_URL="https://ios.sealsign.eu.cc/api/update.php?action=sync"',
         'SITE_SYNC_URL="https://ios.sealsign.eu.cc/api/update.php?action=noop"',
         "R111②:"),
        (".github/workflows/ios.yml",
         "        continue-on-error: true\n",
         "",
         "R111③:"),
        # ── R118：ARMv8.1 LSE 指令集基线（2026-10-08 A10 秒退）──
        # ① 删掉出包通路上的 ensure-unicorn 步骤（最可能的回退形态：以为「xcframework
        #    已经入库了，这一步多余」）⇒ R118① 报红。
        (".github/workflows/ios-fast.yml",
         "      - name: Ensure Unicorn matches vendored xcframework (no ARMv8.1 LSE)\n"
         "        run: bash Scripts/ensure-unicorn.sh\n\n",
         "",
         "R118①:"),
        # ② `Package.swift` 回退到上游远程二进制包（= 换回带 LSE 的件）⇒ R118③ 报红。
        ("Vendor/AnisetteKit/Package.swift",
         'path: "Unicorn.xcframework"',
         'url: "https://github.com/mahee96/unicorn/releases/download/2.1.4-multiarch/'
         'Unicorn.xcframework.zip",\n'
         '        checksum: "4f61907db6aafc56fb3e336b524d742342312f498bb40739f1da55fb4a24614a"',
         "R118③:"),
        # ── R119：灵动岛品牌文案移出胶囊；已签名 App 行仅显示应用名 ──
        ("SealLiveActivity/PairingLiveActivityWidget.swift",
         "} compactLeading: {\n                EmptyView()",
         "} compactLeading: {\n                sealMark",
         "R119①:"),
        ("SealLiveActivity/PairingLiveActivityWidget.swift",
         "            status(for: state)\n        }\n        .foregroundStyle(.white)",
         "            Spacer()\n        }\n        .foregroundStyle(.white)",
         "R119②:"),
        ("Seal/Features/Settings/AppleAccountDetailView.swift",
         "            Text(item.name)",
         '            Text("应用名称")',
         "R119③:"),
        ("SealLiveActivity/PairingLiveActivityWidget.swift",
         "UIImage(contentsOfFile: imageURL.path)",
         "UIImage()",
         "R119④:"),
        ("SealLiveActivity/PairingLiveActivityWidget.swift",
         'if let image = UIImage(named: "SealBrandIconSmall", in: .main, compatibleWith: nil) {',
         'if let image = UIImage(systemName: "SealBrandIconSmall") {',
         "R119④:"),
        ("SealLiveActivity/PairingLiveActivityWidget.swift",
         ".widgetAccentedRenderingMode(.fullColor)",
         ".widgetAccentedRenderingMode(.accented)",
         "R119④:"),
        ("Shared/PairingActivityAttributes.swift",
         "try container.encode(deviceName, forKey: .deviceName)",
         "try container.encode(deviceName, forKey: .deviceName)\n        try container.encode(Data(repeating: 0, count: 8_000), forKey: .sealIconPNG)",
         "R119④:"),
        ("Seal/Application/OperationCoordinator.swift",
         "if inventoryWork.contains(activeKind), inventoryWork.contains(requestedKind) {\n            return true\n        }",
         "if inventoryWork.contains(activeKind) || inventoryWork.contains(requestedKind) {\n            return true\n        }",
         "G:"),
        ("Seal/Application/OperationCoordinator.swift",
         "timeout: TimeInterval? = nil",
         "timeout: TimeInterval? = 30",
         "G:"),
        ("Vendor/Minimuxer/RustBridge/src/idevice_support/rsd.rs",
         "        Err(_) => {\n            Err(IdeviceError::Socket(io::Error::new(",
         "        Err(_) => {\n            invalidate_rsd_connection();\n            Err(IdeviceError::Socket(io::Error::new(",
         "G:"),
        ("Seal/Infrastructure/Installation/DeviceInstalledAppScanner.swift",
         "kind: .managingDeviceProfiles",
         "kind: .scanningDeviceInventory",
         "G:"),
        ("Seal/Features/Apps/AppsViewModel.swift",
         "        let installedRecords = installedApps\n",
         "        guard operationCoordinator?.hasDeviceSessionConflict != true else { return false }\n"
         "        let installedRecords = installedApps\n",
         "G:"),
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "availability = await gate.beginForeground()",
         "availability = await gate.begin()",
         "G:"),
        ("project.yml",
         "- path: SealLiveActivity/Resources/SealBrandIcon.png",
         "- path: SealLiveActivity/Resources/MissingBrandIcon.png",
         "R119④:"),
        ("Seal/Infrastructure/Security/KeychainVault.swift",
         "request[kSecMatchLimit as String] = kSecMatchLimitAll",
         "request[kSecMatchLimit as String] = kSecMatchLimitOne",
         "R125:"),
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "if let unindexedSecrets = try? await keychain.loadAllSecrets() {",
         "if false, let unindexedSecrets = try? await keychain.loadAllSecrets() {",
         "R125:"),
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "let secrets = (try? await keychain.loadAllSecrets()) ?? []",
         "let secrets: [AccountSecret] = []",
         "R125:"),
        # ── R120：更新抽屉共用 SealDrawer，呈现层必须在导航与 Tab 栏之上 ──
        ("Seal/Features/UpdateNoticeView.swift",
         "SealDrawer(",
         "VStack(",
         "R120:"),
        ("Seal/Features/Settings/AboutView.swift",
          "updateCoordinator.checkManually()",
          "updateCoordinator.checkAutomatically()",
         "R120:"),
        ("Seal/App/RootTabView.swift",
          ".sheet(item: updateNoticeItem, onDismiss: updateSheetDidDismiss)",
         ".overlay {",
         "R120:"),
        ("Seal/Infrastructure/UpdateChecker.swift",
         "verifier.isValidSignature(envelope.signature, for: envelope.payload)",
         "true",
         "R120:"),
        # ── R121：不带 ZIP UTF-8 标记的 IPA 路径仍按其 UTF-8 文件名导入 ──
        ("Seal/Core/Import/IPAArchivePathPolicy.swift",
         "return entry.path(using: .utf8)",
         "return entry.path(using: .ascii)",
         "R121:"),
        # ── R122：更新下载任务必须使用进度代理 ──
        # （0.1.52 后台会话形态：委托在建会话时绑定，摘掉绑定即无进度事件。）
        ("Seal/Infrastructure/UpdateIPADownloader.swift",
         "URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)",
         "URLSession(configuration: configuration, delegate: nil, delegateQueue: delegateQueue)",
         "R122:"),
        # ── R123：IPA 的设备与系统版本声明不能阻断签名前置流程 ──
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            let preferredIconData: Data?",
         "            _ = IPADeviceCompatibility.currentModelIdentifier()\n            let preferredIconData: Data?",
         "R123:"),
        # ── R124：跨团队 App Group 必须映射到当前团队可授权的组 ──
        ("Seal/Core/Signing/AppGroupOrderingPolicy.swift",
         "return identifier + teamSuffix",
         "return identifier",
         "R124:"),
        # ── R126：设备查询取消后不释放仍在运行的同步 FFI 闸门 ──
        ("Seal/Features/Apps/InstalledAppDeviceVerifier.swift",
         "            onLateCompletion: { _ in\n"
         "                await InstalledAppRefreshProbeGate.inventory.finish(probeID: probeID)\n"
         "                await InstalledAppInventoryOperationLease.end(operationLease, using: operationCoordinator)\n"
         "            },\n",
         "            onLateCompletion: { _ in\n"
         "                await InstalledAppInventoryOperationLease.end(operationLease, using: operationCoordinator)\n"
         "            },\n",
         "R126:"),
        ("Seal/Core/Apps/InstalledAppRefreshProbePolicy.swift",
         "        guard activeProbeID == probeID else { return }",
         "        guard activeProbeID != nil else { return }",
         "R126:"),
        ("Seal/Features/Apps/InstalledAppDeviceVerifier.swift",
         "onWorkNeverStarted: {\n"
         "                await InstalledAppRefreshProbeGate.inventory.finish(probeID: probeID)",
         "onWorkNeverStarted: {\n"
          "                return",
         "R126:"),
        # ── R127：只串行同一 misagent 服务的描述文件调用 ──
        ("Seal/Infrastructure/Renewal/ProfileOnlyProvisioningProfileInstaller.swift",
         "        while isBusy {",
         "        if isBusy {",
         "R127:"),
        # ── R128：启动自注册不得在 MainActor 同步解析 CMS / profile ──
        ("Seal/Application/AppContainer.swift",
         "await SelfAppMetadata.loadCurrentAsync()",
         "SelfAppMetadata.current()",
         "R128:"),
        # ── R129：profile-only 预检清单不得与注入/读回争用设备会话 ──
        ("Seal/Core/Signing/SigningCoordinator.swift",
         "            if useProfileOnlyRenewal {\n",
         "            if useProfileOnlyRenewal {\n                _ = ProfileOnlyIdentityVerifier.verify(\n",
         "R129:"),
        # ── R130：父任务取消先于原生任务启动时，不得留下永久设备租约 ──
        ("Seal/Infrastructure/Installation/DeviceProfileCleaner.swift",
         "            onWorkNeverStarted: {\n"
         "                await gate.finish(probeID: probeID)\n"
         "                await releaseOperationLease()\n"
         "                await onNativeCompletion()\n"
         "            },\n",
         "            onWorkNeverStarted: {\n"
         "                await gate.finish(probeID: probeID)\n"
         "                await releaseOperationLease()\n"
         "            },\n",
         "R130:"),
        # ── R131：安装结果确认必须由状态事件触发，不能每两秒重读 ──
        ("Seal/Features/Settings/SigningCertificateSettingsView.swift",
         'Text("检查安装结果")',
         'Text("检查安装结果")\n                    .task(id: viewModel.selfManagement.state) {',
         "R131:"),
        # ── R132：较早的身份读取不得覆盖更新的检查结果 ──
        ("Seal/Features/Settings/SettingsViewModel.swift",
         "        guard selfManagementRefreshGeneration.accepts(generation) else { return }\n",
         "",
         "R132:"),
    ]
    # 变异检查每一遍都会把所有源文件**重新读一遍**：200+ 文件 × 90 多遍 ≈ 2 万次磁盘读。
    # 本仓在 OneDrive 同步目录里，单次读延迟不稳定 —— 实测同一份代码整轮耗时在
    # 61–117 秒之间波动，已经贴到命令默认 120 秒超时（超时会被 SIGTERM，且**没有任何
    # 输出**，很容易误判成脚本崩了）。`base_read` 就是上面那个按路径缓存的读取器。
    total_mutations = len(mutations)
    mutation_start = int(os.environ.get("SEAL_GUARD_MUTATION_START", "1"))
    mutation_end = int(os.environ.get("SEAL_GUARD_MUTATION_END", str(total_mutations)))
    if not (1 <= mutation_start <= mutation_end <= total_mutations):
        print("Invalid mutation range: " + str(mutation_start) + "-" + str(mutation_end)
              + " (total " + str(total_mutations) + ")")
        return 2
    selected_mutations = list(enumerate(mutations, start=1))[mutation_start - 1:mutation_end]
    for mutation_index, (path, old, new, expected) in selected_mutations:
        if mutation_index == mutation_start or mutation_index % 10 == 0 or mutation_index == mutation_end:
            print("Guard mutation checks: " + str(mutation_index) + "/" + str(total_mutations), flush=True)
        original = base_read(path)
        if old not in original:
            # ⚠️ 报错必须带**锚点文本**：只说文件名的话，一个文件里有十几个变异时
            # 根本不知道是哪一个（2026-09-18 为此白跑了一整轮守卫）。
            failures.append(
                "Mutation anchor missing: " + path + "\n  anchor=" + repr(old[:160])
            )
            continue
        changed = original.replace(old, new, 1)
        try:
            _, mutated_failures = violations(lambda p: changed if p == path else base_read(p))
        except AssertionError as error:
            # 变异把某条 `section()` 的标记删掉了 ⇒ 守卫崩掉，一条失败都报不出来。
            # 这**本身就是**「变异破坏了被断言的结构」，按失败报出来 ——
            # 别让调用者看到一段 Python 栈，误以为守卫自己坏了（2026-09-17 实际踩到）。
            # 修法是那一处改用 `section_or_empty()`。
            failures.append(
                "Guard crashed while checking a mutation (a section() marker was removed "
                "by the mutation — that call site should use section_or_empty()): "
                + str(error)
            )
            continue
        if not any(item.startswith(expected) for item in mutated_failures):
            failures.append(
                "Guard failed mutation check: " + expected + " at " + path
                + " anchor=" + repr(old[:160])
            )
    print("Source regression checks: " + str(count))
    print("Guard mutation checks: " + str(len(selected_mutations))
          + " of " + str(total_mutations))
    if failures:
        # Test-IPA builds on the Box development branch: guard drift in
        # mainline files is reported as warnings instead of blocking
        # packaging, only while the marker file exists.
        test_ipa = (ROOT / "docs/box/TEST_IPA_BUILD").exists()
        blocking = []
        for failure in failures:
            is_mutation = failure.startswith((
                "Mutation anchor missing",
                "Guard failed mutation check",
                "Guard crashed while checking a mutation",
            ))
            if test_ipa:
                print("WARN (test IPA build): " + failure)
                continue
            blocking.append(failure)
            print("FAIL: " + failure)
            if os.environ.get("GITHUB_ACTIONS") == "true":
                annotation = failure.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
                print("::error title=Release safety invariant::" + annotation)
        if blocking:
            return 1
    print("PASS. Static guards only; Swift/Rust compilation and device regression still required.")
    return 0

if __name__ == "__main__":
    sys.exit(main())
