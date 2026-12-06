# 支持者名单

独立 iPhone / iPad App，Bundle ID 为 `com.mjorb.seal.supporters`，与 Seal 分开安装。内置网页加载现有赞赏管理后台。登录和退出使用后台会话；账户口令不存到 App 原生代码。支持返回、刷新、下拉刷新和 CSV 导出分享；内嵌页面无法打开时可在 App 内改用系统 Safari 页面。后台部署的页面变化会在刷新或重新打开时生效。

使用 Xcode 和 XcodeGen：`bash Tools/SupportersApp/build.sh`。产物放在 `build/支持者名单/测试包`；未签名测试包需要通过自己的证书签名后安装。
