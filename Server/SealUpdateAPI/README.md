# Seal 更新 API

这个目录提供一个轻量的 PHP 上传接口和 JSON 版本清单。它不需要数据库。

## 接口

- `GET /uploads.php?action=latest`：公开读取 `data/latest.json`。尚未发布过更新、清单不存在时返回 `available:false`（客户端显示“已是最新版本”）；清单存在但不可读或 JSON 损坏时返回 503。
- `POST /uploads.php?action=upload`：需要 `X-Upload-Password` 请求头；表单字段为 `ipa`、`version`、`title`、`message`。
- IPA 和 SHA-256 文件放在 `data/packages/`；每次发布后只保留当前包和上一版包。

清单字段为 `version`、`title`、`message`、`download_url`、`sha256_url`、`size`、`sha256`、`published_at`。这与 Seal 当前更新提示需要的版本、更新说明、IPA 直链和 SHA-256 校验文件相对应。

## 部署前必须配置

1. 将此目录内容上传到你自己的 HTTPS 网站目录。`78host.cn/login` 是江湖主机的控制台登录页，不是更新 API 的公开网址；需要从已购主机信息里确认网站域名、站点根目录和 HTTPS 状态。
2. 将上传口令的哈希配置到 `seal-admin-config.php` 的 `upload_password_hash`，或 PHP 环境变量 `SEAL_UPLOAD_PASSWORD_HASH`。不要把真实口令提交到 GitHub，也不要写进 iOS 客户端。
3. `PUBLIC_BASE_URL` 已设为 `https://zs.mjorb.eu.cc`。如果服务器将 API 放在网站子目录，需同步在 PHP 和 Seal 客户端中调整完整路径。
4. PHP 需要启用 ZIP 扩展（`ZipArchive`）；PHP 进程需要能够在 `data/` 和 `data/packages/` 中写入文件。上传限制需允许至少 1 GiB，并确认站点磁盘空间足够。
5. 关闭 `data/` 和 `data/packages/` 的目录浏览。站点必须使用 HTTPS，因为上传口令通过请求头发送。

初始 `latest.json` 的 `available` 为 `false`；首次成功上传后，接口会原子更新清单并返回公开下载地址。接口会先检查 IPA 压缩包内是否含 `Payload/*.app/Info.plist`，并生成 SHA-256 校验文件。

## 上传请求字段

- `ipa`：Seal 的 `.ipa` 文件。
- `version`：三段版本号，例如 `0.1.55`。
- `title`：更新弹窗标题。
- `message`：更新说明，每行会显示为一条更新内容。

## Mac 命令行一键上传

版本号唯一来源是 `Config/Version.xcconfig`，必须与 `RELEASE_NOTES.md` 第一节一致。所有分发包共用 Release 构建脚本；成功后 `build/Seal 更新包/` 只保留当前哈希命名 IPA、对应 SHA-256 和 `latest.json` 三份文件，旧 Seal 包会清理。运行 `bash Scripts/upload-seal-update.sh` 上传当前 IPA；脚本在上传前核对版本、包结构、文件名哈希和 SHA-256。运行时需要输入服务器上传口令，输入内容不会显示；也可以通过 `SEAL_UPLOAD_PASSWORD` 环境变量提供口令。服务器会自行生成线上 `data/latest.json`，本地清单供手动核对，不要另行上传覆盖服务器清单。

成功后，服务器会生成 SHA-256 文件、更新 `data/latest.json`，并按本接口的保留规则清理更旧版本。不要再手动覆盖这份线上清单。若使用 FTP 手动上传，则将构建目录里的 IPA 和 `.ipa.sha256` 放入 `data/packages/`，并将本地 `latest.json` 放入 `data/` 覆盖线上清单；该清单中的下载地址已经按哈希文件名生成。不要把上传口令写进脚本、工程配置或版本库。脚本只在你手动运行时上传，不会自动连接 GitHub 或自行发布。

旧版 Seal 使用 `https://zs.mjorb.eu.cc/uploads.php?action=latest` 检查更新。新版 Seal 优先使用下文的签名策略接口。接口不可用时，Seal 会显示更新服务暂不可用。请先把本目录部署到该域名的网站根目录，并确认 latest 接口返回 JSON，再上传新版本。客户端只接受该域名 `/data/packages/` 下的 HTTPS IPA 和 SHA-256 文件。

### 企业应用临时安装接口

将 `ota.php` 放在受信任证书保护的 HTTPS 站点。为 PHP 进程设置以下环境变量：

- `SEAL_OTA_URL`：此 PHP 文件的完整 HTTPS 地址，不带查询参数。
- `SEAL_OTA_STORAGE`：站点根目录之外、仅 PHP 进程可写的绝对目录。
- `SEAL_OTA_UPLOAD_TOKEN`：至少 32 个字符的随机上传凭据。按部署单独配置。

POST 使用 `Authorization: Bearer <token>`，以 multipart 发送 `ipa`、`bundle_id`、
`version` 和 `title`。其中 `version` 使用签名包里的 `CFBundleVersion`。
返回的 `manifest_url` 可用于 iOS 的 `itms-services`。IPA 和清单链接一小时后失效。
按预期包大小设置 Web 服务器与 PHP 的请求体限制。给专用暂存目录设置定时清理，
删除超过两小时的任务子目录，避免安装进行中清理文件。P12、密码和私钥无需上传。

轻云这类只提供网页面板的主机，可以把 `seal-ota-config.php` 放在 `wwwroot`
的上一级。文件用 PHP 数组返回 `url`、`storage`、`upload_token` 和
`cleanup_token`。两种凭据分别生成，暂存目录和配置文件均放在 Web 根目录之外。
在「计划任务」中以 `*/15 * * * *` 访问
`<OTA HTTPS 地址>?type=cleanup&key=<cleanup_token>`。该凭据仅能清理过期文件。


### 赞赏后台：QQ 头像与保持登录

后台填写 QQ 号并保存后即绑定头像。头像按 6 小时时段更新：首次被查看时从 QQ 重新抓取，失败时沿用最近成功图片并重试。公开名单和头像地址不包含 QQ 号。上传新图片会切换为固定头像；清除和匿名都会解除绑定。旧版只保存了快照，补填 QQ 号一次即可开始同步。

HTTPS 管理后台登录后，当前浏览器可自动恢复登录 30 天，退出会撤销当前浏览器的凭据。Web 根目录需允许 PHP 写入并执行 `supporters-private.php`；旧 `supporters.json` 仅用于首次读取，之后以私有文件为准。备份应通过后台导出或受限的服务器文件访问进行。不要在公开目录开启目录浏览或把 PHP 源文件按静态文件提供。

在后台列表点已有支持者的「追加」，填本次金额和到账时间。累计金额实时更新，支持人数和最初记录时间不变。每笔追加的明细保存在该支持者记录中，公开接口只返回累计金额。

## Seal 管理台

将 `seal-admin.php` 和 `seal-update-policy-admin.php` 上传到当前站点的 Web 根目录，
与 `uploads.php` 和 `supporters.php` 同级。管理台地址为
`https://zs.mjorb.eu.cc/seal-admin.php`。

部署时更新 `uploads.php` 以提供策略接口，并合并线上已有的上传口令配置。
若需更新 `supporters.php`，先备份当前脚本并保留其站点配置。赞赏页会读取原有
`supporters-private.php`、`supporters.json`、`supporters-admin-key.php` 和头像目录。
保留现有 `data/`，部署包不带任何线上数据或口令。

### 配置登录

管理台兼容 PHP 7.2，推荐部署在仍受支持的 PHP 版本上。将 `password_hash($password, PASSWORD_DEFAULT)` 生成的哈希
配置为 PHP 进程环境变量 `SEAL_ADMIN_PASSWORD_HASH`，或者在 Web 根目录上一级建立
`seal-admin-config.php`，内容格式如下：

```php
<?php
return [
    'password_hash' => '后台登录密码的完整哈希',
    'upload_password_hash' => '正式版上传口令的完整哈希',
];
```

管理台要求 HTTPS。让 PHP 进程可读取私有密码配置，并在 Web 根目录上一级建立
PHP 可写的 `seal-admin-storage/`。其中的 `seal-client-config.json` 和
`.seal-config.lock` 由后台创建。密码配置与存储目录均位于 Web 根目录之外。
管理员登录后可发布公告、调整客户端入口，上传正式更新时输入已有的更新接口上传口令。
「后台入口」提供捐赠后台和软件源后台，两项分别在新标签页打开。工作台汇总当前发布状态。

登录后可在「修改密码」验证当前密码并保存新密码，其他管理台会话随即失效。
密码哈希存放在 Web 根目录之外的 `seal-admin-storage/admin-password.json`，由 PHP 进程写入。
忘记密码时，从主机控制台修改原登录配置的 `password_hash` 或环境变量
`SEAL_ADMIN_PASSWORD_HASH`，新基础哈希会覆盖历史修改的登录密码。IPA 上传口令和赞赏后台独立保管。

### 客户端配置

`GET /seal-admin.php?action=config` 返回启用的公告、公开链接和应用集入口的显示状态。支持全局公告的 Seal 在
启动或回到前台时读取公告，并用独立的居中弹窗显示当次运行尚未展示的内容。「不再显示」
记住当前公告内容，正文或链接变更后可再次提示。公告可发布故障说明、解决方案、服务通知
和活动，每条支持可选的 HTTPS 详情链接。更新提醒由更新接口提供，使用底部更新抽屉。
快捷指令导入入口优先使用后台填写的 iCloud 链接。
「公告」「快捷指令」「应用集」分别编辑和保存。不同栏目提交时只更新所属设置，
同一栏目同时编辑时由后台检查保存版本。旧的编辑接口仍可读写原字段。
「应用集」页控制源页入口是否显示，默认显示。该页也可开启服务器升级提示、修改预计恢复时间和结束升级。
公开配置通过 `app_collection_maintenance` 返回升级状态与预计恢复的 Unix 时间戳。
支持升级状态的 Seal 在进入应用集时提示。升级期间，应用集卡片的应用数量显示为 0，分组和应用列表隐藏。确认后，原公告卡片显示升级说明和倒计时。
前台处于升级页面时每 15 秒核对配置。管理员结束升级后恢复原公告、应用数量、分组及列表，并刷新目录。预计时间到达后仍以后台发布的升级状态为准。
客户端普通读取缓存五分钟，「我的」中下拉刷新可立即重新请求。配置接口无法访问时，
当前进程沿用最近一次成功配置，首次读取失败时快捷指令使用内置链接。
已安装的旧版继续使用原来的更新接口，升级到包含客户端配置支持的版本后才显示公告与新入口。

## 更新抽屉配置

客户端优先读取 `GET uploads.php?action=policy`，并在本机校验 Ed25519 签名、
生效时间和配置版本。该接口没有配置或返回的配置无法验证时，
客户端仍可用原有 `action=latest` 显示普通更新。两个接口共用当前的 HTTPS 域名。

签名前的 JSON 示例如下。后台自动生成 7 天有效期，并将最低客户端版本设为 `0.0.0`，发布普通更新提示。
`revision` 每次发布或修改都必须递增。
发布强制更新时，将 `minimumSupportedVersion` 设为 `latestVersion`，再用发布密钥签名并通过同一后台上传。

```json
{
  "schemaVersion": 1,
  "revision": 1,
  "issuedAt": "2026-11-27T02:00:00Z",
  "expiresAt": "2026-12-03T02:00:00Z",
  "latestVersion": "1.1.0",
  "minimumSupportedVersion": "0.0.0",
  "downloadURL": "https://seal.749863.xyz",
  "releaseNotes": "## 新增功能\n- 支持 **新功能**"
}
```

在「版本更新」导出更新配置。在持有签发私钥的 Mac 上运行签发脚本。

```sh
swift Scripts/sign-update-policy.swift sign "$HOME/.config/seal/update-policy-ed25519" policy.json update-policy.json
```

回到「版本更新」并上传刚生成的 `update-policy.json`。服务器使用 PHP Sodium 或支持 Ed25519 的 PHP OpenSSL 校验签名，
检查策略时效和序号，并原子保存到 `data/update-policy.json`。PHP 进程需要读写
`data/`。签发私钥只保存在签发机器上，并在本机单独备份。

如果宿主缺少原生 Ed25519 验签支持，将 [Sodium Compat v1.24.2](https://github.com/paragonie/sodium_compat/releases/tag/v1.24.2)
的 `sodium-compat.phar` 保存为 `seal-sodium-compat.phar`，放在网站根目录上一级。
当前轻云站点使用这个路径。签发密钥与验签组件分开存放。

新版 IPA 放在网盘，管理台填写 HTTPS 网盘分享页或资源站入口。已安装的客户端仍可读取原有更新接口。
