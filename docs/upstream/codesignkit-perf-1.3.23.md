# CodeSignKit 性能补丁留痕（1.3.23，2026-09-26）

> **为什么要这个文件**：`Vendor/CodeSignKit` 是**上游 SideStore 的一字不差副本**
> （2026-09-26 核对：`diff -rq upstream/CodeSignKit Vendor/CodeSignKit` 只有
> `Package.swift` 不同 —— 那是本仓改的 SwiftPM 依赖声明）。
> 本仓在这份副本上做了改动 ⇒ **下次同步上游时必须知道改了哪几处、为什么改**，
> 否则一次「照抄上游」就会把下面这些优化全部静默回退 ✗。
>
> ⚠️ 本仓**不能** `git merge` / `git rebase` 上游（历史被重建过、没有共同祖先）
> ⇒ 只能做**语义对照**，所以留痕靠的就是这份清单 + 守卫（**R91**）。

## 怎么重新生成 diff

```bash
# 上游快照在仓库根的 upstream/CodeSignKit（与 Vendor/CodeSignKit 同源）
for f in CodeDirectoryBuilder MachOSigner CMSSigner CodeSigner; do
  diff -u "upstream/CodeSignKit/Sources/$f.swift" "Vendor/CodeSignKit/Sources/$f.swift"
done
```

## 改了哪几处

| 文件 | 位置锚点（改后） | 改动 | 为什么 | 守卫 |
| --- | --- | --- | --- | --- |
| `CodeDirectoryBuilder.swift` | `public func size() -> Int { layout().totalSize }` ＋ `private func layout() -> Layout` | 新增 `size()`；把尺寸公式抽成 `layout()`，`build()` 与 `size()` **共用** | `MachOSigner` 的 Pass 1 只需要**长度**（算 `LC_CODE_SIGNATURE` 的偏移/长度），原来却传一份 `codeLimit` 字节的全零缓冲、让 `build()` 逐页哈希一遍 —— 那份哈希**没有任何地方用到** ✗。对齐 Apple `cdbuilder.cpp` 的 `Builder::size(version)` | R91① / R91② |
| `CodeDirectoryBuilder.swift` | `let page = UnsafeRawBufferPointer(rebasing: raw[pageStart..<pageEnd])` | 页哈希改成在 `binaryData` 的裸缓冲区上取切片（零拷贝），不再 `binaryData.subdata(in:)` | 原写法**每页新建一份 `Data`**（malloc ＋ memcpy）：200 MB 二进制按 16 KB 页算约 **1.2 万次**，而副本马上被哈希器吃掉 ✗ | R91③ |
| `MachOSigner.swift` | Pass 1：`binaryData: Data(),` ＋ `let dummyCDData = Data(count: dummyCD.size())` | Pass 1 只调 `size()`，不再 `build()` | 同上一行；**保留** dummy CMS 预签（Apple 自己也要预签一次估 CMS 长度） | R91② |
| `MachOSigner.swift` | `finalBinary.reserveCapacity(codeLimit + realSuperBlobData.count)` | 追加 SuperBlob 前预留容量 | 此时 `finalBinary.count == codeLimit`，直接 append 会「分配新缓冲 ＋ 整份复制」 | R91⑥ |
| `CMSSigner.swift` | `private lazy var parsedPKCS12: Result<PKCS12Parser, Error>` | PKCS#12 **实例级只解析一次**，`leafCertificate` 与 `sign()` 共用 | 原来 `leafCertificate` 是**计算属性**、`sign()` 又各自 `try PKCS12Parser(...)` ⇒ 同一个 `CMSSigner` 上每访问一次重解一遍（PBKDF2 2048 轮 ＋ AES ＋ DER）；33 个二进制约 **99 次** ✗ | R91⑤ |
| `CodeSigner.swift` | `try Data(contentsOf: executableURL, options: .mappedIfSafe)` | 签名输入改 mmap | 对每个 Mach-O 跑一次，整块读等于把每一份都白搬进内存（主二进制上百 MB ⇒ 内存峰值被 jetsam 盯上） | R91④ |

### ⚠️ 两处**刻意不动**的地方（改上面那些时别顺手「优化」掉）

1. **`MachOSigner` 对传入的 `binaryData` 全程只读** —— `let workingData = sliceData` 只能是别名，
   所有原地改写必须落在 `subdata` **复制**出来的 `finalBinary` 上。
   ⚠️ 这正是 `CodeSigner` 敢用 mmap 的**唯一**前提；破坏了它 ⇒ 写映射页 ⇒ **真机 SIGBUS**
   （同族事故：`SigningWorkspace.rewriteExecutablePathReferences`，见构建 151 的 `.ips`）。
   守卫 **R91④b**。
2. **`CodeSigner.removeSignature` 仍然用普通读取**（`Data(contentsOf:)`，没有 mmap）——
   `removeSignatureThinBinary` 里会 `prefix` 出切片再 `replaceSubrange` 原地改写，
   与上面那条判据**不同**。别把两处的 mmap 判据互相套用 ✗。

## 上游侧待办（本仓不做，但要知道）

- 这 6 处都是**上游也能受益**的改动 ⇒ 后续可以给上游提 PR（`Magesh-K/CodeSignKit`）。
- **没有**改动上游任何对外行为（`public` API 只**新增**了 `CodeDirectoryBuilder.size()`，
  其余全是内部实现）⇒ 补丁对上游是**向后兼容**的。

## 单测（CI `signer-tests` 跑 `swift test`，working-directory `Vendor/CodeSignKit`）

| 测试 | 钉住什么 |
| --- | --- |
| `CodeDirectoryBuilderTests.sizeMatchesBuildLengthForManyShapes` | `size()` 与 `build()` 长度**逐位一致**（8 种形状 × 2 种哈希算法） |
| `CodeDirectoryBuilderTests.codeDirectorySizeIgnoresBinaryContent` | 尺寸只与 `codeLimit` 有关、**与内容无关** ⇒ Pass 1 可以传空 `Data()` |
| `CodeDirectoryBuilderTests.pageHashesMatchLegacySubdataImplementation` | 零拷贝页哈希与原来的 `subdata` 实现**逐页逐字节相同** |
| `MachOSignerTests.codeSignatureLoadCommandMatchesTheAppendedSuperBlob` | `LC_CODE_SIGNATURE` 的 `dataoff`/`datasize` 与实际追加的 SuperBlob 完全吻合 |
| `MachOSignerTests.signingIsUnaffectedByHowTheInputDataWasLoaded` | mmap 读取与整块读取产出**完全相同的签名字节**（ad-hoc ⇒ 无签名时间 ⇒ 可比对） |
| `CMSSignerTests.repeatedAccessIsStableAndKeepsTheOriginalError` | 缓存后行为不变：指纹稳定、坏 P12 恒 `nil`、`sign()` **仍抛解析器真实错误** |

---

## 2026-10-03 追加：`FastSHA256` 硬件加速（R112①②）

> 1.3.23 那 6 处是「消灭浪费」（省掉不该做的功）；这一处是「加速必要功」——
> 页哈希与资源哈希**省不掉**（签名语义的一部分），但可以算得更快。

| 文件 | 改动 | 为什么 | 守卫 |
| --- | --- | --- | --- |
| `Sources/FastHash.swift`（新增） | `enum FastSHA256`：`#if canImport(CryptoKit)` 走 `CryptoKit.SHA256`（ARMv8 SHA 硬件指令），否则走 `Crypto.SHA256`（swift-crypto） | 全仓 `import Crypto` 的 SHA-256 是纯 Swift 实现；Apple 平台的 CryptoKit 快一个数量级。页哈希（每 16KB 一页）与资源哈希（全树文件）是签名里最大的两块 CPU，且与证书/平台无关 ⇒ 对**每次**签名都生效（比「签名缓存」更普适：缓存要命中率，加速不要） | R112① / R112② |
| `CodeDirectoryBuilder.swift` | 页循环的 SHA-256 分支改调 `FastSHA256.hashPage(page)`（SHA-1 分支不动） | 同上 | R112① |
| `CodeResourcesBuilder.swift` | `SHA256.hash(data:)` 改调 `FastSHA256.hash(data:)`（SHA-1 不动） | 同上 | R112① |

### ⚠️ 三处刻意不动

1. **SHA-1 分支不动** —— `CS_HASHTYPE_SHA1` 是 legacy 路径，真机几乎走不到；最小改动。
2. **`setSpecialSlot` / `CMSSigner` 的小数据哈希不动** —— 都是字节级小数据，加速收益为零。
3. **不改任何 public API** —— 只新增内部文件 + 替换两处内部调用 ⇒ 对上游向后兼容（仍可提 PR）。

### 单测

| 测试 | 钉住什么 |
| --- | --- |
| `FastSHA256Tests.hashMatchesReferenceForVariousInputs` | `hash(data:)` 与 `Crypto.SHA256` 参照输出逐字节一致（空/1 字节/整页/跨页/100KB） |
| `FastSHA256Tests.hashPageMatchesReference` | `hashPage` 与参照一致（整页/1 字节/跨页/大块） |
| `FastSHA256Tests.hashPageOfEmptyBufferMatchesEmptyHash` | 空缓冲行为一致 |

在 macOS CI（`canImport(CryptoKit)` 为真）上测的是 CryptoKit 分支；在 Linux 上是 swift-crypto 分支（恒等，烟雾测试）。

---

## 2026-11-11 追加：大资源的有界流式哈希

### 根因证据

构建 1.0.3.122 的 ARK 签名日志停在重签完成。配对 iPhone 的 `JetsamEvent-2026-11-11-081624.ips`
记录 Seal 因 `per-process-limit` 被终止，峰值约 3.0 GiB。系统报告没有应用调用栈，不能仅凭它认定峰值来自某个单独函数。

此前 `CodeResourcesBuilder` 对整份资源文件创建 `.alwaysMapped` `Data`，并以整个资源文件数调用
`DispatchQueue.concurrentPerform`；游戏 IPA 会让多个大文件同时映射和哈希。此模式没有明确内存上界。

### 修复

| 文件 | 改动 | 正确性边界 |
| --- | --- | --- |
| `CodeResourcesBuilder.swift` | 每轮最多两个资源文件并行；每个文件用 `FileHandle` 按 1 MiB 读取，同时增量计算 SHA-1 和 `FastSHA256.StreamingHasher` | 保持 CodeResources 中 SHA-1/SHA-256 摘要和文件规则不变；大文件不再整份映射；读失败仍停止签名 |
| `FastHash.swift` | 新增跨 CryptoKit / swift-crypto 的 SHA-256 增量包装 | Apple 平台仍使用 CryptoKit，非 Apple 平台仍使用 swift-crypto |
| `SigningWorkspace.swift` | ZIP64 回退归档每写一个条目后排空自动释放池 | ZIP64 格式、压缩方式和条目内容不变 |
| `ApplePortalSigningService.swift` | 记录「开始写入已签名 IPA 归档」 | 闪退日志能区分重签与归档阶段 |

**待 Release 编译及大型 IPA 真机验证**；系统日志已确认内存终止，但当前没有足够证据断定本次峰值准确发生在 CodeResources 哈希或 ZIP64 写入。

---

## 2026-10-26 追加：代码页哈希受限并行与资源读取安全

### 为什么改

真机一次约 754 MB IPA 的记录显示，准备阶段约 9 秒、Mach-O 重签约 44 秒、打包约 31 秒，设备安装约 180 秒。原先「签名约 1 秒，因此不要并行」的决策已不适用于这次完整签名记录。签名器仍按主 App、扩展和 Mach-O 的既有依赖顺序处理；只把同一个 Mach-O 内彼此独立的只读代码页摘要分给有限数量的工作线程。

### 变更

| 文件 | 改动 | 正确性边界 |
| --- | --- | --- |
| `CodeDirectoryBuilder.swift` | ≥128 页时按连续页分块并行计算 SHA-256/SHA-1；工作线程各自生成结果块，主线程按页序拼回原 CodeDirectory 区域；小文件保持串行 | 页面边界、哈希算法、字节序和输出顺序不变；异常聚合时回退串行重算 |
| `CodeResourcesBuilder.swift` | 给并发结果数组写入加锁；`.alwaysMapped` 和普通读取都失败时让签名失败，不再用空数据伪造资源哈希 | 文件清单、SHA-1/SHA-256 算法和规则不变；只消除并发写竞态及错误吞掉 |

### 校验

新增 `parallelPageHashesMatchSerialReference`，在超出并行门槛的 258 页输入上逐页对比 SHA-256 和 SHA-1 串行参考值。真机性能收益仍需后续用同一大包复测；本条记录本身不宣称提速倍数。
