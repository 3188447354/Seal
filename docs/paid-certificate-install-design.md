# Seal 付费证书签名与安装

## 目标

用户选证书后只点「签名并安装」。P12、私钥和密码留在设备。已签名 IPA 在所有路径间复用。设备确认身份匹配后才报告安装成功。

## 源码证据

- [Feather 安装设置](https://github.com/claration/Feather/blob/main/Feather/Views/Settings/Installation/InstallationView.swift) 把系统 OTA 和依赖配对、VPN 的设备服务分开。[排障说明](https://github.com/claration/Feather/wiki/Troubleshooting) 记录全本地方案的 TLS 和 DNS 依赖。
- [ForgeSign 本机服务](https://github.com/Mesutcydev/ForgeSign-iOS/blob/HEAD/App/LocalInstallServer.swift) 只绑定回环，系统从公网 HTTPS 拿清单，IPA 从手机回环读取，支持 HTTP Range。[安装控制器](https://github.com/Mesutcydev/ForgeSign-iOS/blob/HEAD/App/Services/InstallController.swift) 维护安装交接时的前台及后台生命周期。
- [Wax 回环服务](https://github.com/dylldev/wax-signer/blob/HEAD/Sources/InstallKit/LoopbackHost.swift) 同时在本机服务清单与 IPA，需要 iOS 信任的 TLS 和回环 DNS。[对象存储上传](https://github.com/dylldev/wax-signer/blob/HEAD/Sources/InstallKit/S3Host.swift) 展示签名下载 URL 的做法。

## 设计

1. **签名**。解析主包与每个扩展实际使用的描述文件，确认签名者、App ID、有效期、权限及设备范围。保存一份签好的 IPA、哈希及安装目标信息。重试安装只复用该产物。
2. **有 Wi-Fi 优先回环**。启动仅监听回环的临时服务。先验证本机端点，再由 Seal 官方 HTTPS 服务生成清单，只传递包名、构建号和一次性本机路径。在 iOS 下载期间按文件流提供 IPA，支持 HEAD、Range、暂停后重取。第一版优先验证这种半本地模式；完全本地 TLS 需另外维护受信证书、DNS 和轮换。
3. **无 Wi-Fi**。走公网 OTA，蜂窝可用时分段上传到对象存储。后台签发限定对象、大小和时效的上传授权；校验已上传大小和完整性后才发布短期 HTTPS 清单。单段失败可续传。轻云只承担控制请求，IPA 数据绕开当前返回 413 的请求链。对象存储自动过期清理。
4. **切换**。在系统还没有确认或领取旧安装请求、且回环明确不可达时，改用公网路径。同一尝试避免重复唤起系统安装；系统已开始下载或安装后，保留状态并让用户明确重试。仅在现成设备通道真实可达时，才可将设备安装作为补充路径。
5. **确认**。存独立安装事务。区分已签名、上传或本机供包、已交给 iOS、已验证安装。系统清单能核对包名、版本和构建号；覆盖同版本同构建时须额外取得可区分新旧产物的证据，例如仅该次签名声明的安装标记。取不到证据保留待确认，不能凭打开系统链接或完成下载报成功。日志分别记录清单访问、IPA 下载和可观察的安装结果，不记临时 URL 凭据。

## 发布验收

同一张有效企业证书和一张授权本机的 Ad Hoc 证书分别验收。用 207.3 MB 问题包验证 Wi-Fi 回环无上传、蜂窝公网无 VPN、切网复用签名包、Home Screen 出现图标且 App 能打开。再验证覆盖安装保留数据、取消后无假成功以及重试不重复签名。记录 iOS 版本及请求阶段。项目源码可证明实现方式，不能代替 Seal 的真机安装结果。

## 回环 HTTPS 身份

分发 IPA 不允许包含回环 HTTPS 私钥。证书签名安装继续读取现有的回环身份缓存和
在线配置。该身份只用于安装域名，与用户导入的 Apple 签名证书分开。在线配置是
目前安装链路的依赖，后续调整身份分发时需验证新装、锁屏、离线缓存和证书轮换。
