<?php
declare(strict_types=1);

require_once __DIR__ . '/seal-update-policy-admin.php';

const SEAL_CONFIG_PATH = __DIR__ . '/../seal-admin-storage/seal-client-config.json';
const SEAL_EXISTING_CONFIG_PATH = __DIR__ . '/../seal-client-config.json';

function sealConfigPath(): string
{
    return is_file(SEAL_EXISTING_CONFIG_PATH) ? SEAL_EXISTING_CONFIG_PATH : SEAL_CONFIG_PATH;
}
const SEAL_ADMIN_PASSWORD_PATH = __DIR__ . '/../seal-admin-storage/admin-password.json';
const SEAL_DEFAULT_SHORTCUT = 'https://www.icloud.com/shortcuts/49fc7cdfa1174c719e59b639927ef963';

function sealJson(array $body, int $status = 200): void
{
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    $encoded = json_encode($body, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    if (!is_string($encoded)) {
        http_response_code(500);
        $encoded = '{"ok":false,"message":"服务器无法生成响应。"}';
    }
    echo $encoded;
    exit;
}

function sealDefaults(): array
{
    return [
        'schema_version' => 1, 'revision' => '', 'show_app_collection' => true, 'announcements' => [],
        'links' => ['shortcut' => SEAL_DEFAULT_SHORTCUT],
        'app_collection_maintenance' => ['enabled' => false, 'expected_recovery_at' => null],
    ];
}

function sealReadConfig(): array
{
    $configPath = sealConfigPath();
    if (!file_exists($configPath)) {
        return sealDefaults();
    }
    $text = file_get_contents($configPath);
    if ($text === false || strlen($text) > 65536) {
        throw new RuntimeException('服务器配置暂不可读。');
    }
    $data = sealDecodeJSON($text, 16);
    if (!is_array($data) || ($data['schema_version'] ?? null) !== 1
        || !is_string($data['revision'] ?? null) || !is_array($data['announcements'] ?? null)
        || !is_array($data['links'] ?? null)) {
        throw new RuntimeException('服务器配置格式无效。');
    }
    $data += sealDefaults();
    if (!is_bool($data['show_app_collection'])) {
        throw new RuntimeException('应用集入口配置格式无效。');
    }
    $maintenance = $data['app_collection_maintenance'];
    if (!is_array($maintenance) || !is_bool($maintenance['enabled'] ?? null)) {
        throw new RuntimeException('服务器升级配置格式无效。');
    }
    $recovery = $maintenance['expected_recovery_at'] ?? null;
    if (($recovery !== null || $maintenance['enabled']) && !sealValidRecoveryTimestamp($recovery)) {
        throw new RuntimeException('服务器升级配置格式无效。');
    }
    $data['app_collection_maintenance'] = ['enabled' => $maintenance['enabled'], 'expected_recovery_at' => $recovery];
    unset($data['links']['help'], $data['links']['status']);
    return $data;
}

function sealField(array $data, string $key, int $limit): string
{
    $value = $data[$key] ?? '';
    if (!is_string($value) || strlen($value) > $limit || preg_match('//u', $value) !== 1
        || preg_match('/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/', $value) === 1) {
        throw new InvalidArgumentException('字段格式无效或内容过长。');
    }
    return trim($value);
}

function sealURL(array $data, string $key): string
{
    $value = sealField($data, $key, 2048);
    if ($value === '') {
        return '';
    }
    $parts = parse_url($value);
    if (!filter_var($value, FILTER_VALIDATE_URL) || !is_array($parts)
        || strtolower($parts['scheme'] ?? '') !== 'https' || empty($parts['host'])
        || isset($parts['user']) || isset($parts['pass']) || isset($parts['port'])) {
        throw new InvalidArgumentException('链接必须是有效的 HTTPS 地址。');
    }
    if ($key === 'shortcut' && preg_match('~^https://www\.icloud\.com/shortcuts/[a-f0-9]{32}$~iD', $value) !== 1) {
        throw new InvalidArgumentException('快捷指令请填写完整的 iCloud 分享链接。');
    }
    return $value;
}

function sealValidRecoveryTimestamp($value): bool
{
    return is_int($value) && $value > 0 && $value <= 253402300799;
}

function sealModuleRevisions(array $config): array
{
    $sections = [
        'announcements' => $config['announcements'],
        'shortcut' => $config['links']['shortcut'] ?? '',
        'collection' => $config['show_app_collection'],
        'maintenance' => $config['app_collection_maintenance'],
    ];
    foreach ($sections as &$section) {
        $section = hash('sha256', serialize($section));
    }
    unset($section);
    return $sections;
}

function sealEditorConfig(array $config): array
{
    $config['module_revisions'] = sealModuleRevisions($config);
    return $config;
}

function sealEditedNotices($postedNotices, array $previous): array
{
    if (!is_array($postedNotices) || count($postedNotices) > 8) {
        throw new InvalidArgumentException('最多发布 8 条公告。');
    }
    $knownIDs = array_column($previous, 'id', 'id');
    $notices = [];
    foreach ($postedNotices as $notice) {
        if (!is_array($notice)) {
            throw new InvalidArgumentException('公告格式无效。');
        }
        $title = sealField($notice, 'title', 180);
        $body = sealField($notice, 'body', 3600);
        if ($title === '' || $body === '') {
            throw new InvalidArgumentException('每条公告都需要标题和正文。');
        }
        $id = sealField($notice, 'id', 32);
        if (!isset($knownIDs[$id]) || isset($notices[$id])) {
            $id = bin2hex(random_bytes(16));
        }
        $notices[$id] = ['id' => $id, 'title' => $title, 'body' => $body,
            'link' => sealURL($notice, 'link'), 'enabled' => ($notice['enabled'] ?? false) === true];
    }
    return array_values($notices);
}

function sealEditedMaintenance($input, array $previous): array
{
    if (!is_array($input) || !is_bool($input['enabled'] ?? null)) {
        throw new InvalidArgumentException('请选择正确的服务器升级状态。');
    }
    if (!$input['enabled']) {
        $previous['enabled'] = false;
        return $previous;
    }
    $recovery = $input['expected_recovery_at'] ?? null;
    if (!sealValidRecoveryTimestamp($recovery) || $recovery <= time()) {
        throw new InvalidArgumentException('请选择晚于当前时间的预计恢复时间。');
    }
    return ['enabled' => true, 'expected_recovery_at' => $recovery];
}

function sealSaveConfig(array $input): array
{
    $scope = array_key_exists('scope', $input) ? $input['scope'] : 'legacy';
    if (!in_array($scope, ['legacy', 'announcements', 'shortcut', 'collection', 'maintenance'], true)) {
        throw new InvalidArgumentException('配置栏目无效。');
    }
    $configPath = sealConfigPath();
    $directory = dirname($configPath);
    if (!is_dir($directory) && !mkdir($directory, 0755, true) && !is_dir($directory)) {
        throw new RuntimeException('无法创建配置目录。');
    }
    $lock = fopen($directory . '/.seal-config.lock', 'c');
    if ($lock === false) {
        throw new RuntimeException('服务器配置目录不可写。');
    }
    try {
        if (!flock($lock, LOCK_EX)) {
            throw new RuntimeException('服务器配置正在写入，请重试。');
        }
        $current = sealReadConfig();
        $expectedRevision = $scope === 'legacy' ? $current['revision'] : sealModuleRevisions($current)[$scope];
        if (($input['revision'] ?? null) !== $expectedRevision) {
            throw new DomainException('该设置已被另一个页面修改，请重新读取后再保存。');
        }
        $config = $current;
        if ($scope === 'legacy' || $scope === 'announcements') {
            $config['announcements'] = sealEditedNotices($input['announcements'] ?? null, $current['announcements']);
        }
        if ($scope === 'legacy' || $scope === 'shortcut') {
            $links = $input['links'] ?? null;
            if (!is_array($links)) {
                throw new InvalidArgumentException('快捷指令格式无效。');
            }
            $config['links']['shortcut'] = sealURL($links, 'shortcut') ?: SEAL_DEFAULT_SHORTCUT;
        }
        if ($scope === 'collection' || ($scope === 'legacy' && array_key_exists('show_app_collection', $input))) {
            if (!is_bool($input['show_app_collection'] ?? null)) {
                throw new InvalidArgumentException('应用集入口必须为开启或关闭。');
            }
            $config['show_app_collection'] = $input['show_app_collection'];
        }
        if ($scope === 'maintenance') {
            $config['app_collection_maintenance'] = sealEditedMaintenance(
                $input['app_collection_maintenance'] ?? null,
                $current['app_collection_maintenance']
            );
        }
        $config['revision'] = bin2hex(random_bytes(16));
        $config['published_at'] = gmdate('c');
        $json = json_encode($config, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT);
        if (!is_string($json)) {
            throw new RuntimeException('无法生成配置文件。');
        }
        $tmp = tempnam($directory, '.seal-config-');
        if ($tmp === false) {
            throw new RuntimeException('无法暂存配置。');
        }
        try {
            if (file_put_contents($tmp, $json . "\n") !== strlen($json) + 1
                || !rename($tmp, $configPath)) {
                throw new RuntimeException('保存配置失败，请检查目录写入权限。');
            }
            @chmod($configPath, 0600);
        } finally {
            if (is_file($tmp)) {
                @unlink($tmp);
            }
        }
        return $config;
    } finally {
        fclose($lock);
    }
}

function sealPasswordHashIsValid($hash): bool
{
    return is_string($hash) && (password_get_info($hash)['algoName'] ?? 'unknown') !== 'unknown';
}

function sealEffectivePasswordHash(string $baseHash): string
{
    if (!file_exists(SEAL_ADMIN_PASSWORD_PATH)) {
        return $baseHash;
    }
    $raw = @file_get_contents(SEAL_ADMIN_PASSWORD_PATH, false, null, 0, 4097);
    $saved = is_string($raw) && strlen($raw) <= 4096 ? json_decode($raw, true) : null;
    if (!is_array($saved) || !is_string($saved['base_id'] ?? null)
        || !sealPasswordHashIsValid($saved['password_hash'] ?? null)) {
        throw new RuntimeException('管理台密码设置暂不可读取。');
    }
    return hash_equals(hash('sha256', $baseHash), $saved['base_id']) ? $saved['password_hash'] : $baseHash;
}

function sealChangeAdminPassword(string $baseHash, string $sessionPasswordID, array $form): string
{
    $current = $form['current_password'] ?? null;
    $next = $form['new_password'] ?? null;
    $confirm = $form['confirm_password'] ?? null;
    if (!is_string($current) || strlen($current) > 512 || !is_string($next)
        || strlen($next) > 72 || strpos($next, "\0") !== false || preg_match('/\A.{12,}\z/us', $next) !== 1) {
        throw new InvalidArgumentException('新密码至少 12 个字符，且最多 72 字节。');
    }
    if (!is_string($confirm) || $next !== $confirm) {
        throw new InvalidArgumentException('两次输入的新密码不一致。');
    }
    $directory = dirname(SEAL_ADMIN_PASSWORD_PATH);
    if (!is_dir($directory) && !@mkdir($directory, 0700, true) && !is_dir($directory)) {
        throw new RuntimeException('管理台密码目录暂不可写。');
    }
    $lock = @fopen($directory . '/.admin-password.lock', 'c');
    if ($lock === false) {
        throw new RuntimeException('管理台密码目录暂不可写。');
    }
    try {
        if (!flock($lock, LOCK_EX)) {
            throw new RuntimeException('暂时无法保存密码。');
        }
        clearstatcache(true, SEAL_ADMIN_PASSWORD_PATH);
        $effective = sealEffectivePasswordHash($baseHash);
        if (!hash_equals($sessionPasswordID, hash('sha256', $effective))) {
            throw new DomainException('后台密码已变更，请重新登录。');
        }
        if (!password_verify($current, $effective)) {
            usleep(300000);
            throw new InvalidArgumentException('当前密码不正确。');
        }
        if (hash_equals($current, $next)) {
            throw new InvalidArgumentException('新密码需要与当前密码不同。');
        }
        $newHash = password_hash($next, PASSWORD_BCRYPT);
        if (!is_string($newHash)) {
            throw new RuntimeException('无法生成新密码哈希。');
        }
        $record = json_encode(['base_id' => hash('sha256', $baseHash), 'password_hash' => $newHash]);
        $tmp = is_string($record) ? @tempnam($directory, '.admin-password-') : false;
        if ($tmp === false) {
            throw new RuntimeException('无法暂存密码设置。');
        }
        try {
            if (@file_put_contents($tmp, $record) !== strlen($record)
                || !@chmod($tmp, 0600) || !@rename($tmp, SEAL_ADMIN_PASSWORD_PATH)) {
                throw new RuntimeException('无法保存密码设置。');
            }
        } finally {
            if (is_file($tmp)) {
                @unlink($tmp);
            }
        }
        return $newHash;
    } finally {
        fclose($lock);
    }
}

function sealEscape(string $value): string
{
    return htmlspecialchars($value, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
}

$action = $_GET['action'] ?? '';
$method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
header('Cache-Control: no-store');
header('X-Content-Type-Options: nosniff');
header('Referrer-Policy: no-referrer');

if ($action === 'config' && $method === 'GET') {
    try {
        $config = sealReadConfig();
        $publicNotices = [];
        foreach ($config['announcements'] as $notice) {
            if (($notice['enabled'] ?? false) !== true) {
                continue;
            }
            $publicNotices[] = [
                'id' => $notice['id'], 'title' => $notice['title'], 'body' => $notice['body'],
                'link' => $notice['link'] ?: null,
            ];
        }
        $config['announcements'] = $publicNotices;
        $config['links'] = array_map(static function (string $link): ?string {
            return $link !== '' ? $link : null;
        }, $config['links']);
        sealJson($config);
    } catch (Throwable $error) {
        sealJson(['ok' => false, 'message' => '客户端配置暂不可用。'], 503);
    }
}

$nonce = bin2hex(random_bytes(16));
header("Content-Security-Policy: default-src 'none'; script-src 'nonce-$nonce'; style-src 'nonce-$nonce'; connect-src 'self'; frame-src 'none'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'");
ini_set('session.use_strict_mode', '1');
ini_set('session.use_only_cookies', '1');
session_name('seal_admin');
$cookiePath = $_SERVER['SCRIPT_NAME'] ?? '/seal-admin.php';
if (PHP_VERSION_ID >= 70300) {
    session_set_cookie_params(['path' => $cookiePath, 'secure' => true, 'httponly' => true, 'samesite' => 'Strict']);
} else {
    session_set_cookie_params(0, $cookiePath, '', true, true);
}
session_start();
if (!isset($_SESSION['csrf'])) {
    $_SESSION['csrf'] = bin2hex(random_bytes(32));
}
$csrf = $_SESSION['csrf'];
$passwordHash = getenv('SEAL_ADMIN_PASSWORD_HASH');
if (!$passwordHash) {
    $privatePath = dirname(__DIR__) . '/seal-admin-config.php';
    if (is_file($privatePath)) {
        $private = require $privatePath;
        $passwordHash = is_array($private) ? ($private['password_hash'] ?? '') : '';
    }
}
$basePasswordHash = $passwordHash;
$configured = sealPasswordHashIsValid($basePasswordHash);
$passwordSettingsUnavailable = false;
if ($configured) {
    try {
        $passwordHash = sealEffectivePasswordHash($basePasswordHash);
    } catch (RuntimeException $error) {
        $configured = false;
        $passwordSettingsUnavailable = true;
    }
}
$loggedIn = $configured && isset($_SESSION['login_expires'], $_SESSION['password_id'])
    && $_SESSION['login_expires'] > time()
    && hash_equals(hash('sha256', $passwordHash), $_SESSION['password_id']);
$errorMessage = '';
if ($method === 'POST' && $action === 'login') {
    $provided = $_POST['password'] ?? '';
    $formToken = $_POST['csrf'] ?? '';
    if ($configured && is_string($formToken) && hash_equals($csrf, $formToken)
        && is_string($provided) && strlen($provided) <= 512 && password_verify($provided, $passwordHash)) {
        session_regenerate_id(true);
        $_SESSION = ['csrf' => bin2hex(random_bytes(32)), 'login_expires' => time() + 28800,
            'password_id' => hash('sha256', $passwordHash)];
        header('Location: seal-admin.php', true, 303);
        exit;
    }
    usleep(300000);
    $errorMessage = '登录失败，请检查后台密码后重试。';
}
if ($method === 'POST' && $action === 'logout') {
    $formToken = $_POST['csrf'] ?? '';
    if ($loggedIn && is_string($formToken) && hash_equals($csrf, $formToken)) {
        $_SESSION = [];
        session_destroy();
    }
    header('Location: seal-admin.php', true, 303);
    exit;
}
$passwordError = '';
if ($action === 'change-password') {
    if ($method !== 'POST') {
        header('Allow: POST');
        sealJson(['ok' => false, 'message' => '请求方法不支持。'], 405);
    }
    if (!$loggedIn) {
        header('Location: seal-admin.php', true, 303);
        exit;
    }
    $token = $_POST['csrf'] ?? null;
    if (!is_string($token) || !hash_equals($csrf, $token)) {
        $passwordError = '页面已过期，请重新打开管理台。';
        http_response_code(403);
    } else {
        try {
            $newHash = sealChangeAdminPassword($basePasswordHash, $_SESSION['password_id'], $_POST);
            session_regenerate_id(true);
            $_SESSION['csrf'] = bin2hex(random_bytes(32));
            $_SESSION['password_id'] = hash('sha256', $newHash);
            $_SESSION['password_changed'] = true;
            header('Location: seal-admin.php#password', true, 303);
            exit;
        } catch (InvalidArgumentException $error) {
            $passwordError = $error->getMessage();
            http_response_code(422);
        } catch (DomainException $error) {
            header('Location: seal-admin.php', true, 303);
            exit;
        } catch (Throwable $error) {
            $passwordError = '密码暂时无法保存，请稍后重试。';
            http_response_code(503);
        }
    }
}
if ($action === 'update-policy') {
    if (!$loggedIn) {
        sealJson(['ok' => false, 'message' => '请重新登录管理台。'], 401);
    }
    session_write_close();
    try {
        if ($method === 'GET') {
            $published = sealReadPolicy();
            sealJson(['ok' => true, 'policy' => $published['policy'] ?? null,
                'canVerify' => sealCanVerifyPolicy()]);
        }
        if ($method !== 'POST') {
            header('Allow: GET, POST');
            sealJson(['ok' => false, 'message' => '请求方法不支持。'], 405);
        }
        if (!hash_equals($csrf, $_SERVER['HTTP_X_SEAL_CSRF'] ?? '')) {
            sealJson(['ok' => false, 'message' => '页面已过期，请重新打开管理台。'], 403);
        }
        $raw = file_get_contents('php://input', false, null, 0, SEAL_POLICY_ENVELOPE_LIMIT + 1);
        if ($raw === false || strlen($raw) > SEAL_POLICY_ENVELOPE_LIMIT) {
            sealJson(['ok' => false, 'message' => '签名配置超过大小限制。'], 413);
        }
        sealJson(['ok' => true, 'policy' => sealPublishPolicy($raw)]);
    } catch (UnexpectedValueException $error) {
        sealJson(['ok' => false, 'message' => '请选择签发脚本生成的 JSON 文件。'], 422);
    } catch (InvalidArgumentException $error) {
        sealJson(['ok' => false, 'message' => $error->getMessage()], 422);
    } catch (DomainException $error) {
        sealJson(['ok' => false, 'message' => $error->getMessage()], 409);
    } catch (RuntimeException $error) {
        sealJson(['ok' => false, 'message' => $error->getMessage()], 503);
    } catch (Throwable $error) {
        sealJson(['ok' => false, 'message' => '更新策略暂不可用。'], 503);
    }
}
if ($action === 'editor') {
    if (!$loggedIn) {
        sealJson(['ok' => false, 'message' => '请重新登录管理台。'], 401);
    }
    session_write_close();
    try {
        if ($method === 'GET') {
            sealJson(sealEditorConfig(sealReadConfig()));
        }
        if ($method !== 'POST') {
            sealJson(['ok' => false, 'message' => '请求方法不支持。'], 405);
        }
        if (!hash_equals($csrf, $_SERVER['HTTP_X_SEAL_CSRF'] ?? '')) {
            sealJson(['ok' => false, 'message' => '页面已过期，请重新打开管理台。'], 403);
        }
        $body = file_get_contents('php://input', false, null, 0, 65537);
        if ($body === false || strlen($body) > 65536) {
            sealJson(['ok' => false, 'message' => '配置内容过长。'], 413);
        }
        $input = sealDecodeJSON($body, 16);
        if (!is_array($input)) {
            throw new InvalidArgumentException('配置格式无效。');
        }
        sealJson(sealEditorConfig(sealSaveConfig($input)));
    } catch (InvalidArgumentException $error) {
        sealJson(['ok' => false, 'message' => $error->getMessage()], 422);
    } catch (UnexpectedValueException $error) {
        sealJson(['ok' => false, 'message' => 'JSON 格式无效。'], 422);
    } catch (DomainException $error) {
        sealJson(['ok' => false, 'message' => $error->getMessage()], 409);
    } catch (Throwable $error) {
        sealJson(['ok' => false, 'message' => '服务器配置读写失败，请检查目录权限。'], 503);
    }
}
$passwordChanged = $loggedIn && !empty($_SESSION['password_changed']);
if ($passwordChanged) {
    unset($_SESSION['password_changed']);
}
session_write_close();
header('Content-Type: text/html; charset=utf-8');
?>
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="seal-csrf" content="<?= sealEscape($csrf) ?>">
<title>Seal 管理台</title>
<style nonce="<?= $nonce ?>">
:root{color-scheme:light dark;--bg:#eef2f6;--card:#fff;--ink:#152234;--dim:#56667b;--line:#dce5ee;--blue:#164eae;--accent:#e8f0ff;--header:#102b4e}
@media(prefers-color-scheme:dark){:root{--bg:#111a25;--card:#1b2735;--ink:#ecf4ff;--dim:#abb9cc;--line:#35465a;--blue:#a8caff;--accent:#243d63;--header:#142a48}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}
a{color:var(--blue)}button,input,textarea{font:inherit}h1,h2,h3,p{margin:0}h1{font-size:clamp(1.65rem,4vw,2.2rem)}h2{font-size:1.28rem}h3{font-size:1rem}
.top{background:var(--header);color:#fff}.top-inner,.wrap{width:min(1120px,calc(100% - 36px));margin:auto}
.top-inner{padding:24px 0;display:flex;align-items:center;justify-content:space-between;gap:12px}
.wrap{padding:24px 0 48px}.muted,small{color:var(--dim)}.stack{display:grid;gap:16px}.actions{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.columns{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:16px}
.card{padding:20px;border:1px solid var(--line);border-radius:18px;background:var(--card);min-width:0}
.card a{overflow-wrap:anywhere}[hidden]{display:none!important}
.tabs{display:flex;gap:6px;flex-wrap:wrap;border-bottom:1px solid var(--line);padding-bottom:9px}
.tabs a{padding:8px 13px;border-radius:10px;text-decoration:none;color:var(--dim);font-weight:650}
.tabs a[aria-current=page]{color:var(--blue);background:var(--accent)}
.frame{width:100%;height:min(78vh,960px);min-height:420px;border:1px solid var(--line);border-radius:16px;background:var(--card)}
select{font:inherit;padding:9px;border:1px solid var(--line);border-radius:10px;background:var(--bg);color:var(--ink)}

button,.button{border:1px solid var(--line);border-radius:10px;background:var(--accent);color:var(--blue);padding:8px 13px;cursor:pointer;text-decoration:none;font-weight:600}
button.primary{background:#1759c2;color:white;border-color:#1759c2}button:disabled{opacity:.55;cursor:wait}
button.quiet{background:transparent;color:inherit}.top button{border-color:#6885a6}.head{display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap}
label{display:grid;gap:5px;font-weight:600}input:not([type=checkbox]),textarea{min-width:0;width:100%;border:1px solid var(--line);border-radius:10px;background:var(--bg);color:var(--ink);padding:9px 11px}textarea{resize:vertical;min-height:96px}
.check{display:flex;align-items:center;gap:8px}.notice{border:1px solid var(--line);border-radius:12px;padding:13px;display:grid;gap:10px}
.entry-switch{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:9px 0;cursor:pointer}
.entry-switch input{appearance:none;margin:0;width:42px;height:24px;border:1px solid var(--dim);border-radius:999px;background:var(--bg);cursor:inherit}
.entry-switch input::after{content:"";display:block;width:16px;height:16px;margin:3px;border-radius:50%;background:var(--dim)}
.entry-switch input:checked{background:var(--blue);border-color:var(--blue)}
.entry-switch input:checked::after{transform:translateX(18px);background:var(--card)}
.entry-switch input:focus-visible{outline:2px solid var(--blue);outline-offset:3px}
.entry-switch input:disabled{opacity:.55;cursor:default}
@media(forced-colors:active){.entry-switch input{appearance:auto;width:24px}.entry-switch input::after{display:none}}
.status{min-height:1.5em;white-space:pre-wrap;overflow-wrap:anywhere}.error{color:#b83338}.login{max-width:440px;margin:44px auto}.account{width:min(100%,540px)}
progress{width:100%;height:9px}code{overflow-wrap:anywhere}details summary{cursor:pointer}details ul{margin-bottom:0}
.shell{display:grid;grid-template-columns:196px minmax(0,1fr);max-width:1440px;min-height:100vh;margin:auto}
.sidebar{position:sticky;top:0;align-self:start;display:flex;flex-direction:column;gap:20px;min-height:100vh;padding:22px 14px 16px;background:var(--card);border-inline-end:1px solid var(--line)}
.sidebar-head{display:flex;align-items:center;gap:10px;padding:0 8px}
.brand{font-size:1.1rem;font-weight:750;white-space:nowrap}
.mark{display:grid;place-items:center;width:29px;height:29px;border-radius:8px;background:#1759c2;color:white;font-weight:700}
.tabs{display:grid;padding:0;border:0}.tabs a{display:flex;align-items:center;min-height:42px;font-size:.94rem}
.logout{margin-top:auto}.logout button{width:100%;text-align:left}
.panel-picker{display:none}
.workspace{width:auto;margin:0;padding:clamp(18px,4vw,50px);min-width:0}
.workspace>section{min-width:0;max-width:740px;margin-inline:auto}
.page-title{font-size:clamp(1.5rem,4vw,2rem)}
.worklist{border:1px solid var(--line);border-radius:14px;background:var(--card);overflow:hidden}
.workrow{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:12px 16px;min-height:53px}
.workrow+.workrow{border-top:1px solid var(--line)}
a.workrow,button.workrow{width:100%;border:0;border-radius:0;background:transparent;color:var(--ink);text-decoration:none;text-align:left;font-weight:600}
a.workrow+.workrow,button.workrow+.workrow{border-top:1px solid var(--line)}
a.workrow:hover,button.workrow:hover{background:var(--accent)}
a.workrow:focus-visible,button.workrow:focus-visible{outline-offset:-3px}
.row-tail{display:flex;align-items:center;justify-content:flex-end;gap:10px;color:var(--dim);font-size:.9rem;font-weight:400;text-align:right}
.row-actions{display:flex;align-items:center;justify-content:flex-end;gap:6px;flex-wrap:wrap}
.row-actions button{padding:5px 9px}.row-actions .quiet{font-weight:500}
.entry-switch.workrow{padding:12px 16px}
.section-status:empty{display:none}
.appearance{display:flex;align-items:center;justify-content:space-between;gap:12px}
.api-list{padding-left:18px}.api-list li+li{margin-top:10px}
dialog{width:min(405px,calc(100% - 32px));padding:21px;border:1px solid var(--line);border-radius:17px;background:var(--card);color:var(--ink)}
dialog::backdrop{background:#14243d66}
:root[data-theme="light"]{color-scheme:light;--bg:#eef2f6;--card:#fff;--ink:#152234;--dim:#56667b;--line:#dce5ee;--blue:#164eae;--accent:#e8f0ff;--header:#102b4e}
:root[data-theme="dark"]{color-scheme:dark;--bg:#111a25;--card:#1b2735;--ink:#ecf4ff;--dim:#abb9cc;--line:#35465a;--blue:#a8caff;--accent:#243d63;--header:#142a48}
@media(max-width:1000px){.shell{grid-template-columns:164px minmax(0,1fr)}.columns{grid-template-columns:1fr}}
@media(max-width:680px){
  .shell{display:block}.sidebar{position:static;min-height:0;display:grid;grid-template-columns:minmax(0,1fr) auto;align-items:center;gap:8px;padding:10px 12px;border-inline-end:0;border-bottom:1px solid var(--line)}
  .sidebar-head{padding:0}.tabs{display:none}.panel-picker{display:block;min-width:0;max-width:42vw}.logout{grid-column:1/-1}.logout button{width:auto;padding:4px 7px}
  .workspace{padding:16px 12px 30px}.card{padding:14px}.workrow{padding-inline:12px}.row-tail{gap:6px}
}
</style>
</head>
<body>
<?php if (!$loggedIn): ?>
<header class="top"><div class="top-inner"><h1>Seal 管理台</h1></div></header>
<main class="wrap">
<section class="card login stack">
<h2>登录管理台</h2>
<?php if ($passwordSettingsUnavailable): ?>
<p class="error" role="alert">后台密码设置暂不可读。</p>
<?php elseif (!$configured): ?>
<p class="muted">请在服务器配置后台密码后再打开此页面。</p>
<?php else: ?>
<form method="post" action="?action=login" class="stack">
<input type="hidden" name="csrf" value="<?= sealEscape($csrf) ?>">
<label>后台密码<input type="password" name="password" autocomplete="current-password" required></label>
<?php if ($errorMessage !== ''): ?><p class="error" role="alert"><?= sealEscape($errorMessage) ?></p><?php endif; ?>
<button class="primary">登录</button>
</form>
<?php endif; ?>
</section>
</main>
<?php else: ?>
<div class="shell">
<aside class="sidebar">
<div class="sidebar-head"><span class="mark" aria-hidden="true">S</span><div class="brand">Seal 管理台</div></div>
<nav class="tabs" aria-label="管理台">
<a href="#home" aria-current="page">工作台</a>
<a href="#notices-page">公告</a>
<a href="#updates">版本更新</a>
<a href="#shortcut">快捷指令</a>
<a href="#collection">应用集</a>
<a href="#portals">后台入口</a>
<a href="#password">设置</a>
</nav>
<select class="panel-picker" id="panelPicker" aria-label="管理台导航">
<option value="home">工作台</option><option value="notices-page">公告</option><option value="updates">版本更新</option>
<option value="shortcut">快捷指令</option><option value="collection">应用集</option><option value="portals">后台入口</option>
<option value="password">设置</option>
</select>
<form class="logout" method="post" action="?action=logout"><input type="hidden" name="csrf" value="<?= sealEscape($csrf) ?>"><button class="quiet">退出登录</button></form>
</aside>
<main class="workspace">
<div id="configReadProblem" class="actions" hidden><p id="configReadError" class="error" role="alert"></p><button type="button" id="reloadConfig">重新读取</button></div>
<section class="stack" id="home">
<h1 class="page-title">工作台</h1>
<div class="worklist">
<a class="workrow" href="#notices-page">公告 <span class="row-tail"><span id="homeNotices">—</span><span aria-hidden="true">›</span></span></a>
<a class="workrow" href="#updates">版本更新 <span class="row-tail"><span id="homeVersion">—</span><span aria-hidden="true">›</span></span></a>
<a class="workrow" href="#shortcut">快捷指令 <span class="row-tail"><span id="homeShortcut">—</span><span aria-hidden="true">›</span></span></a>
<a class="workrow" href="#collection">应用集 <span class="row-tail"><span id="homeCollection">—</span><span aria-hidden="true">›</span></span></a>
<a class="workrow" href="#portals">后台入口 <span class="row-tail" aria-hidden="true">›</span></a>
</div>
</section>
<section class="stack" id="notices-page" hidden>
<div class="head"><h1 class="page-title">公告</h1><button type="button" class="primary" id="addNotice" disabled>新建公告</button></div>
<div id="notices" class="worklist"></div>
<form id="noticeEditor" class="card stack" hidden>
<label>标题<input name="title" maxlength="60" required></label>
<label>正文<textarea name="body" maxlength="1200" required></textarea></label>
<label>详情链接（选填）<input type="url" name="link" placeholder="https://"></label>
<div class="actions">
<button type="submit" id="publishNotice" class="primary">发布公告</button><button type="button" id="withdrawNotice">撤下</button>
<button type="button" id="removeNotice" class="quiet">删除</button><button type="button" id="cancelNotice" class="quiet">取消</button>
</div>
</form>
<p id="noticeStatus" class="section-status" role="status"></p>
</section>
<section class="stack" id="shortcut" hidden>
<h1 class="page-title">快捷指令</h1>
<form id="shortcutEditor" class="card stack">
<label>自动续签链接<input type="url" name="shortcut" placeholder="https://www.icloud.com/shortcuts/…" required disabled></label>
<div class="actions"><button type="submit" id="saveShortcut" class="primary" disabled>保存链接</button><a id="openShortcut" target="_blank" rel="noopener noreferrer" hidden>打开链接</a></div>
<p id="shortcutStatus" class="section-status" role="status"></p>
</form>
</section>
<section class="stack" id="collection" hidden>
<h1 class="page-title">应用集</h1>
<div class="worklist">
<label class="entry-switch workrow">显示应用集<input type="checkbox" role="switch" id="showAppCollection" disabled></label>
<div class="workrow">
<div><p>服务器升级</p><small id="maintenanceState" hidden></small></div>
<div class="row-actions">
<button type="button" id="editMaintenance" disabled>开启提示</button>
<button type="button" id="endMaintenance" class="quiet" hidden>结束升级</button>
</div>
</div>
</div>
<p id="collectionStatus" class="section-status" role="status"></p>
<dialog id="maintenanceDialog" aria-labelledby="maintenanceDialogTitle">
<form class="stack" id="maintenanceEditor">
<h2 id="maintenanceDialogTitle">开启升级提示</h2>
<label>预计恢复时间（北京时间）<input type="datetime-local" name="recovery" required></label>
<p id="maintenanceDialogStatus" class="section-status" role="status"></p>
<div class="actions"><button type="submit" id="saveMaintenance" class="primary">启用</button><button type="button" id="cancelMaintenance" class="quiet">取消</button></div>
</form>
</dialog>
</section>
<section class="stack" id="portals" hidden>
<h1 class="page-title">后台入口</h1>
<div class="worklist">
<a class="workrow" href="https://zs.mjorb.eu.cc/supporters.php?action=login" target="_blank" rel="noopener noreferrer">捐赠后台 <span class="row-tail" aria-label="在新标签页打开">↗</span></a>
<a class="workrow" href="https://apps.639745.xyz/?admin&amp;login" target="_blank" rel="noopener noreferrer">软件源后台 <span class="row-tail" aria-label="在新标签页打开">↗</span></a>
</div>
</section>
<section class="stack" id="password" hidden>
<h1 class="page-title">设置</h1>
<label class="appearance workrow worklist">外观<select id="appearance"><option value="system">跟随系统</option><option value="light">浅色</option><option value="dark">深色</option></select></label>
<form method="post" action="?action=change-password#password" class="stack card">
<h2>修改密码</h2>
<?php if ($passwordChanged): ?>
<p role="status">密码已修改，其他登录会话已退出。</p>
<?php endif; ?>
<input type="hidden" name="csrf" value="<?= sealEscape($csrf) ?>">
<label>当前密码<input type="password" name="current_password" autocomplete="current-password" required></label>
<label>新密码<input type="password" name="new_password" autocomplete="new-password" minlength="12" maxlength="72" required></label>
<label>确认新密码<input type="password" name="confirm_password" autocomplete="new-password" minlength="12" maxlength="72" required></label>
<?php if ($passwordError !== ''): ?>
<p class="error" role="alert"><?= sealEscape($passwordError) ?></p>
<?php endif; ?>
<div class="actions"><button type="submit" class="primary">保存新密码</button></div>
</form>
<details><summary>接口</summary><ul class="api-list">
<li><a href="?action=config" target="_blank" rel="noopener noreferrer">客户端配置</a></li>
<li><a href="uploads.php?action=policy" target="_blank" rel="noopener noreferrer">更新策略</a></li>
<li><a href="uploads.php?action=latest" target="_blank" rel="noopener noreferrer">旧版更新</a></li>
<li><a href="supporters.php?action=list" target="_blank" rel="noopener noreferrer">捐赠名单</a></li>
</ul></details>
</section>
<section class="stack" id="updates" hidden>
<h1 class="page-title">版本更新</h1>
<div class="worklist"><div class="workrow">当前发布版本 <span class="row-tail" id="policyCurrent" role="status">正在读取…</span></div></div>
<p class="error" id="policyEndpointStatus" role="status" hidden></p>
<form class="stack card" id="policyDraft">
<div class="columns">
<label>新版本<input name="latestVersion" placeholder="1.1.0" pattern="[0-9]{1,6}([.][0-9]{1,6}){1,3}" required></label>
<label>更新方式<select name="updateMode"><option value="normal">普通更新</option><option value="forced">强制更新</option></select></label>
</div>
<label>下载入口<input type="url" name="downloadURL" value="<?= sealEscape(SEAL_POLICY_DOWNLOAD_URL) ?>" required></label>
<label>更新说明<textarea name="releaseNotes" placeholder="支持 Markdown" maxlength="16000"></textarea></label>
<div class="actions"><button type="submit" id="downloadDraft" disabled>导出更新配置</button><span id="draftStatus" class="section-status" role="status"></span></div>
</form>
<form class="stack card" id="publishPolicy">
<label>签名配置<input type="file" name="policy" accept=".json,application/json" required></label>
<div class="actions"><button class="primary" id="publishPolicyButton" type="submit" disabled>发布更新提示</button><span id="policyStatus" class="section-status" role="status"></span></div>
</form>
</section>
</main>
</div>
<script nonce="<?= $nonce ?>">
'use strict';
const byId = id => document.getElementById(id);
const csrf = document.querySelector('[name=seal-csrf]').content;
const appearance = byId('appearance');
try {
    const savedTheme = localStorage.getItem('seal-admin-appearance');
    if (savedTheme === 'light' || savedTheme === 'dark') appearance.value = savedTheme;
} catch {}
function applyAppearance() {
    document.documentElement.dataset.theme = appearance.value;
}
appearance.addEventListener('change', () => {
    applyAppearance();
    try { localStorage.setItem('seal-admin-appearance', appearance.value); } catch {}
});
applyAppearance();
const panels = ['home', 'notices-page', 'updates', 'shortcut', 'collection', 'portals', 'password'];
const tabs = document.querySelectorAll('.tabs a');
const panelPicker = byId('panelPicker');
function selectPanel() {
    const target = location.hash.slice(1);
    const aliases = {settings:'notices-page', supporters:'portals', api:'password'};
    const fallback = new URLSearchParams(location.search).get('action') === 'change-password' ? 'password' : 'home';
    const candidate = Object.prototype.hasOwnProperty.call(aliases, target) ? aliases[target] : target;
    const selected = panels.includes(candidate) ? candidate : fallback;
    for (const panel of panels) byId(panel).hidden = panel !== selected;
    for (const tab of tabs) {
        if (tab.hash === '#' + selected) tab.setAttribute('aria-current', 'page');
        else tab.removeAttribute('aria-current');
    }
    panelPicker.value = selected;
}
panelPicker.addEventListener('change', () => { location.hash = panelPicker.value; });
window.addEventListener('hashchange', selectPanel);
selectPanel();

const notices = byId('notices');
const noticeEditor = byId('noticeEditor');
const shortcutEditor = byId('shortcutEditor');
const appCollectionSwitch = byId('showAppCollection');
const maintenanceDialog = byId('maintenanceDialog');
const maintenanceEditor = byId('maintenanceEditor');
const recoveryInput = maintenanceEditor.elements.recovery;
const pending = new Set();
let published = null;
let selectedNoticeID = null;

function message(id, text, error = false) {
    const label = byId(id);
    label.textContent = text;
    label.classList.toggle('error', error);
}
function controls() {
    byId('addNotice').disabled = !published || pending.has('announcements') || published.announcements.length >= 8;
    for (const field of noticeEditor.elements) field.disabled = !published || pending.has('announcements');
    shortcutEditor.elements.shortcut.disabled = !published || pending.has('shortcut');
    byId('saveShortcut').disabled = !published || pending.has('shortcut');
    appCollectionSwitch.disabled = !published || pending.has('collection');
    byId('editMaintenance').disabled = !published || pending.has('maintenance');
    byId('endMaintenance').disabled = !published || pending.has('maintenance');
    for (const field of maintenanceEditor.elements) field.disabled = !published || pending.has('maintenance');
    byId('reloadConfig').disabled = pending.size > 0;
}
function closeNoticeEditor() {
    noticeEditor.hidden = true;
    notices.hidden = false;
    selectedNoticeID = null;
}
function openNoticeEditor(item = null) {
    if (!published || pending.has('announcements')) return;
    selectedNoticeID = item?.id ?? null;
    for (const key of ['title', 'body', 'link']) noticeEditor.elements[key].value = item?.[key] || '';
    byId('withdrawNotice').hidden = !item?.enabled;
    byId('removeNotice').hidden = !item;
    notices.hidden = true;
    noticeEditor.hidden = false;
    message('noticeStatus', '');
    noticeEditor.elements.title.focus();
}
function renderNotices() {
    notices.replaceChildren();
    for (const notice of published.announcements) {
        const row = document.createElement('button');
        row.type = 'button';
        row.className = 'workrow';
        const title = document.createElement('span');
        title.textContent = notice.title;
        const status = document.createElement('span');
        status.className = 'row-tail';
        status.textContent = notice.enabled ? '已发布 ›' : '已撤下 ›';
        row.append(title, status);
        row.addEventListener('click', () => openNoticeEditor(notice));
        notices.append(row);
    }
    notices.hidden = published.announcements.length === 0;
    if (published.announcements.length === 0) message('noticeStatus', '暂无公告');
    byId('homeNotices').textContent = published.announcements.filter(item => item.enabled).length + ' 条已发布';
}
function renderShortcut() {
    const link = published.links.shortcut || '';
    shortcutEditor.elements.shortcut.value = link;
    const open = byId('openShortcut');
    open.hidden = !link;
    if (link) open.href = link;
    else open.removeAttribute('href');
    byId('homeShortcut').textContent = link ? '已设置' : '未设置';
}
function renderCollection() {
    appCollectionSwitch.checked = published.show_app_collection === true;
    const maintenance = published.app_collection_maintenance;
    const active = maintenance.enabled;
    byId('homeCollection').textContent = !appCollectionSwitch.checked ? '已隐藏' : active ? '升级中' : '已显示';
    renderMaintenanceCountdown(maintenance);
    byId('editMaintenance').textContent = active ? '修改时间' : '开启提示';
    byId('endMaintenance').hidden = !active;
}
function renderMaintenanceCountdown(maintenance) {
    const label = byId('maintenanceState');
    label.hidden = !maintenance.enabled;
    if (!maintenance.enabled) {
        label.textContent = '';
        return;
    }
    const seconds = maintenance.expected_recovery_at - Date.now() / 1000;
    if (seconds <= 0) {
        label.textContent = '已到预计恢复时间';
        return;
    }
    if (seconds < 60) {
        label.textContent = '预计 1 分钟内恢复';
        return;
    }
    const minutes = Math.ceil(seconds / 60);
    const days = Math.floor(minutes / 1440);
    const hours = Math.floor(minutes % 1440 / 60);
    const remaining = minutes % 60;
    const parts = [];
    if (days > 0) parts.push(days + ' 天');
    if (hours > 0) parts.push(hours + ' 小时');
    if (!days && remaining > 0) parts.push(remaining + ' 分钟');
    label.textContent = '预计 ' + parts.join(' ') + '后恢复';
}
setInterval(() => {
    if (published?.app_collection_maintenance.enabled && !document.hidden && !byId('collection').hidden) {
        renderMaintenanceCountdown(published.app_collection_maintenance);
    }
}, 15_000);
async function editor(options) {
    const response = await fetch('?action=editor', options);
    const result = await response.json();
    if (!response.ok) {
        const error = new Error(result.message || '服务器请求失败。');
        error.status = response.status;
        throw error;
    }
    return result;
}
function readProblem(text) {
    byId('configReadProblem').hidden = !text;
    byId('configReadError').textContent = text || '';
}
async function readConfig() {
    if (pending.size > 0) return;
    pending.add('read');
    controls();
    try {
        published = await editor();
        closeNoticeEditor();
        maintenanceDialog.close();
        renderNotices();
        renderShortcut();
        renderCollection();
        readProblem('');
    } catch (error) { readProblem(error.message); }
    finally { pending.delete('read'); controls(); }
}
function applyPublished(result, module) {
    published.module_revisions[module] = result.module_revisions[module];
    if (module === 'announcements') {
        published.announcements = result.announcements;
        closeNoticeEditor();
        renderNotices();
    } else if (module === 'shortcut') {
        published.links = result.links;
        renderShortcut();
    } else if (module === 'collection') {
        published.show_app_collection = result.show_app_collection;
        renderCollection();
    } else {
        published.app_collection_maintenance = result.app_collection_maintenance;
        renderCollection();
    }
}
async function saveModule(module, values, statusID, success) {
    if (!published || pending.has(module) || pending.has('read')) return false;
    pending.add(module);
    controls();
    message(statusID, '正在保存…');
    try {
        const result = await editor({method:'POST',
            headers:{'Content-Type':'application/json', 'X-Seal-CSRF':csrf},
            body:JSON.stringify({scope:module, revision:published.module_revisions[module], ...values})});
        applyPublished(result, module);
        message(statusID, success);
        return true;
    } catch (error) {
        message(statusID, error.message, true);
        if (error.status === 409) readProblem(error.message);
        return false;
    } finally {
        pending.delete(module);
        controls();
    }
}
byId('reloadConfig').addEventListener('click', () => {
    if (published && !confirm('重新读取会放弃未保存的修改，继续？')) return;
    readConfig();
});
byId('addNotice').addEventListener('click', () => openNoticeEditor());
byId('cancelNotice').addEventListener('click', () => {
    closeNoticeEditor();
    renderNotices();
    byId('addNotice').focus();
});
noticeEditor.addEventListener('submit', event => {
    event.preventDefault();
    const updated = Array.from(published.announcements);
    const item = {id:selectedNoticeID || '', title:noticeEditor.elements.title.value,
        body:noticeEditor.elements.body.value, link:noticeEditor.elements.link.value, enabled:true};
    const index = updated.findIndex(notice => notice.id === selectedNoticeID);
    if (index === -1) updated.push(item);
    else updated[index] = item;
    saveModule('announcements', {announcements:updated}, 'noticeStatus', '公告已发布');
});
byId('withdrawNotice').addEventListener('click', () => {
    const announcements = published.announcements.map(notice =>
        notice.id === selectedNoticeID ? {...notice, enabled:false} : notice);
    saveModule('announcements', {announcements}, 'noticeStatus', '公告已撤下');
});
byId('removeNotice').addEventListener('click', () => {
    if (!confirm('删除这条公告？')) return;
    const announcements = published.announcements.filter(notice => notice.id !== selectedNoticeID);
    saveModule('announcements', {announcements}, 'noticeStatus', '公告已删除');
});
shortcutEditor.addEventListener('submit', event => {
    event.preventDefault();
    saveModule('shortcut', {links:{shortcut:shortcutEditor.elements.shortcut.value}}, 'shortcutStatus', '链接已保存');
});
appCollectionSwitch.addEventListener('change', async () => {
    const saved = await saveModule('collection', {show_app_collection:appCollectionSwitch.checked},
        'collectionStatus', '应用集设置已保存');
    if (!saved && published) appCollectionSwitch.checked = published.show_app_collection;
});
function shanghaiDateTime(timestamp) {
    return new Date(timestamp * 1000 + 8 * 3600 * 1000).toISOString().slice(0, 16);
}
byId('editMaintenance').addEventListener('click', () => {
    const {enabled, expected_recovery_at: expected} = published.app_collection_maintenance;
    const now = Math.floor(Date.now() / 1000);
    recoveryInput.min = shanghaiDateTime((Math.floor(now / 60) + 1) * 60);
    recoveryInput.value = expected > now ? shanghaiDateTime(expected) : '';
    byId('maintenanceDialogTitle').textContent = enabled ? '修改预计恢复时间' : '开启升级提示';
    byId('saveMaintenance').textContent = enabled ? '保存' : '启用';
    message('maintenanceDialogStatus', '');
    maintenanceDialog.showModal();
});
byId('cancelMaintenance').addEventListener('click', () => maintenanceDialog.close());
maintenanceEditor.addEventListener('submit', async event => {
    event.preventDefault();
    const deadline = Date.parse(recoveryInput.value + ':00+08:00') / 1000;
    if (!Number.isSafeInteger(deadline) || deadline * 1000 <= Date.now()) {
        message('maintenanceDialogStatus', '请选择晚于当前时间的预计恢复时间。', true);
        return;
    }
    const saved = await saveModule('maintenance', {app_collection_maintenance:{enabled:true, expected_recovery_at:deadline}},
        'maintenanceDialogStatus', '升级提示已保存');
    if (saved) {
        maintenanceDialog.close();
        message('collectionStatus', '升级提示已保存');
    }
});
byId('endMaintenance').addEventListener('click', () => {
    saveModule('maintenance', {app_collection_maintenance:{enabled:false}}, 'collectionStatus', '已结束升级');
});
const policyDraft = byId('policyDraft');
const publishForm = byId('publishPolicy');
const policyButton = byId('publishPolicyButton');
let currentPolicy = null;
let policyLoaded = false;
let canVerifyPolicy = false;
const defaultDownloadURL = policyDraft.elements.downloadURL.defaultValue;
let publishingPolicy = false;
let draftEdited = false;
policyDraft.addEventListener('input', () => { draftEdited = true; });
function fillPolicyDraft() {
    if (draftEdited || !policyLoaded) return;
    const fields = policyDraft.elements;
    fields.latestVersion.value = currentPolicy?.latestVersion || '';
    const minimum = currentPolicy?.minimumSupportedVersion;
    fields.updateMode.value = minimum && minimum.split('.').some(part => Number(part) > 0) ? 'forced' : 'normal';
    fields.downloadURL.value = currentPolicy?.downloadURL || defaultDownloadURL;
    fields.releaseNotes.value = currentPolicy?.releaseNotes || '';
}
function showPolicy(value) {
    currentPolicy = value;
    policyLoaded = true;
    const expiry = value ? new Date(value.expiresAt) : null;
    byId('policyCurrent').textContent = value
        ? (expiry > new Date() ? '已发布 · ' : '更新提示已过期 · ') + value.latestVersion
          + ' · ' + expiry.toLocaleString('zh-CN', { timeZone: 'Asia/Shanghai' }) + ' 到期'
        : '尚未发布更新提示。';
    byId('homeVersion').textContent = value ? value.latestVersion : '未发布';
    byId('downloadDraft').disabled = false;
    policyButton.disabled = publishingPolicy || !canVerifyPolicy;
    fillPolicyDraft();
}
function setPolicyStatus(message, failed = false) {
    const label = byId('policyStatus');
    label.textContent = message;
    label.classList.toggle('error', failed);
}
async function policyRequest(options) {
    const response = await fetch('?action=update-policy', options);
    const result = await response.json();
    if (!response.ok) throw new Error(result.message || '更新策略请求失败。');
    return result;
}
async function checkPolicyEndpoint(expected = null) {
    const label = byId('policyEndpointStatus');
    try {
        const response = await fetch('uploads.php?action=policy', { cache: 'no-store' });
        const result = await response.json();
        const ready = (response.ok && typeof result.payload === 'string' && typeof result.signature === 'string')
            || (response.status === 404 && result.error === 'policy_not_found');
        const matches = expected === null || (result.payload === expected.payload && result.signature === expected.signature);
        label.hidden = ready && matches;
        if (!ready) label.textContent = '客户端策略接口暂不可用。请检查同目录的 uploads.php 是否已更新。';
        else if (!matches) label.textContent = '客户端接口暂未返回刚发布的策略，请检查站点缓存。';
        return response.ok && ready && matches;
    } catch {
        label.hidden = false;
        label.textContent = '暂时无法连接客户端策略接口。';
        return false;
    }
}
async function readPolicy() {
    try {
        const result = await policyRequest();
        canVerifyPolicy = result.canVerify === true;
        showPolicy(result.policy);
        if (!canVerifyPolicy) setPolicyStatus('服务器缺少支持 Ed25519 的签名验证组件。', true);
    } catch (error) {
        byId('policyCurrent').textContent = error.message;
    }
}
policyDraft.addEventListener('submit', event => {
    event.preventDefault();
    const fields = new FormData(policyDraft);
    const download = new URL(fields.get('downloadURL'));
    const label = byId('draftStatus');
    if (download.protocol !== 'https:' || download.username || download.password || /\.ipa$/i.test(download.pathname)) {
        label.textContent = '请填写 HTTPS 网盘分享页或资源站入口。';
        label.classList.add('error');
        return;
    }
    const issued = new Date();
    const expiry = new Date(issued.getTime() + 7 * 86400000);
    const utc = date => date.toISOString().replace(/\.\d{3}Z$/, 'Z');
    const draft = {
        schemaVersion: 1, revision: (currentPolicy?.revision ?? 0) + 1,
        issuedAt: utc(issued), expiresAt: utc(expiry), latestVersion: fields.get('latestVersion'),
        minimumSupportedVersion: fields.get('updateMode') === 'forced' ? fields.get('latestVersion') : '0.0.0',
        downloadURL: fields.get('downloadURL'), releaseNotes: fields.get('releaseNotes')
    };
    const file = new Blob([JSON.stringify(draft, null, 2) + '\n'], { type: 'application/json' });
    if (file.size > 64 * 1024) {
        label.textContent = '更新说明过长，请精简后重试。';
        label.classList.add('error');
        return;
    }
    const url = URL.createObjectURL(file);
    const link = document.createElement('a');
    link.href = url;
    link.download = 'policy.json';
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
    label.textContent = '已导出。请在 Mac 签名后，上传配置并发布。';
    label.classList.remove('error');
});
publishForm.addEventListener('submit', async event => {
    event.preventDefault();
    const file = publishForm.elements.policy.files[0];
    if (!file || publishingPolicy || !canVerifyPolicy) return;
    if (file.size > 96 * 1024) {
        setPolicyStatus('签名配置超过大小限制。', true);
        return;
    }
    if (!confirm('发布这个版本的更新提示？')) return;
    publishingPolicy = true;
    policyButton.disabled = true;
    setPolicyStatus('正在验证并发布…');
    try {
        const result = await policyRequest({
            method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Seal-CSRF': csrf }, body: file
        });
        draftEdited = false;
        showPolicy(result.policy);
        publishForm.reset();
        if (await checkPolicyEndpoint(JSON.parse(await file.text()))) setPolicyStatus('更新提示已发布，客户端接口已确认。');
        else setPolicyStatus('更新配置已保存，客户端接口暂未确认。', true);
    } catch (error) {
        setPolicyStatus(error.message, true);
        await readPolicy();
    } finally {
        publishingPolicy = false;
        policyButton.disabled = !canVerifyPolicy;
    }
});
readConfig();
readPolicy();
checkPolicyEndpoint();
</script>
<?php endif; ?>
</body>
</html>
