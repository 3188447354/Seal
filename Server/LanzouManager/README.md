# 蓝奏云 IPA 文件管理器

这是一个放在 `seal.mjorb.eu.cc/lanzou/` 下的私有 PHP 网页。它允许你用独立管理密码登录，再连接蓝奏云账号，浏览文件夹和文件，并把 `.ipa` 上传到当前文件夹。

## 安全和限制

- 页面仅允许 HTTPS；首次打开前，请先在主机面板为 `seal.mjorb.eu.cc` 启用 HTTPS。
- 蓝奏云未提供公开文件管理 API 文档。社区维护的接口库指出用户名密码登录已失效，建议使用 Cookie 登录；因此此管理器不收集蓝奏云密码，改为导入你在官网登录后获得的 Cookie。参考：[社区接口说明](https://github.com/zaxtyson/LanZouCloud-API)。
- Cookie 等同于短期登录凭证。它只放在服务器 PHP 会话中，退出蓝奏云或管理器后清除；不要把 Cookie 发给别人或放进公开仓库。官网登录态过期后，需要重新登录并导入新的 Cookie。
- 页面只提供浏览和上传，不提供删除，也不覆盖同名文件。单个 IPA 限制为 100 MB，不绕过网盘限制。
- PHP 需启用 cURL，且主机能连接 `pc.woozooo.com`。上传限制配置在 `.user.ini`；部分主机需要在面板里设置相同的 PHP 参数或联系主机商。
- `private/` 目录包含一次性设置密钥和管理密码哈希配置；Apache 会由 `.htaccess` 阻止访问，PHP 文件本身也带有直接访问保护。不要把这两个文件发到公开仓库或公开链接。

## 上传和首次设置

1. 在主机文件管理器中，进入 `seal.mjorb.eu.cc` 对应的网站根目录，新建 `lanzou` 文件夹。
2. 将本目录 `web/` 里的全部文件和 `private/` 文件夹上传到这个 `lanzou` 文件夹。确认 `index.php`、`setup.php`、`.htaccess`、`.user.ini` 和 `private/` 在同一层级。
3. 浏览器打开 `https://seal.mjorb.eu.cc/lanzou/setup.php`。
4. 打开本地部署包里的 `web/private/setup-key.php`，读取其中的一次性密钥，填入设置页；再设置一个独立且至少 12 位的管理密码。成功后，服务器会自动删除 `setup-key.php`。
5. 设置完成后，使用管理密码进入文件管理器。在电脑浏览器打开 `https://pc.woozooo.com` 登录蓝奏云；打开开发者工具的“网络（Network）”，刷新网盘页，选择 `mydisk.php` 请求，在“请求标头（Request Headers）”复制完整的 `Cookie` 值，回到管理页粘贴并验证。Safari 先在“设置 → 高级”打开网页开发者功能，再通过“网页检查器 → 网络”查看请求标头。
6. 进入目标文件夹，选择 IPA 并上传。完成后页面会重新读取列表；若浏览器提示连接中断，先刷新列表确认文件是否已存在，再决定是否重传。

若主机使用 Nginx，`.htaccess` 不会生效。此时请在主机面板或联系主机商，为 `/lanzou/private/` 设置禁止外部访问；此外，管理密码配置文件与一次性密钥的 PHP 脚本带有直接访问保护。完成部署后再打开初始化页。
