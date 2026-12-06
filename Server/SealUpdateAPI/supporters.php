<?php
declare(strict_types=1);

/*
 * Seal 支持者名单 · 管理面板 + 公开接口（单文件，无需数据库）
 *
 * 部署：把本文件放到站点根目录，确保该目录 PHP 可写。
 * 数据：优先读 supporters-private.php，旧站点首次保存前从 supporters.json 读取。
 *
 * 公开接口（App 读取）：
 *   GET  supporters.php                  → 名单 JSON
 *   GET  supporters.php?action=list      → 同上
 *
 * 管理面板：
 *   GET  supporters.php?action=admin     → 登录后可见的增删界面
 *   POST supporters.php?action=setup     → 首次设置管理口令
 *   GET  supporters.php?action=login     → 打开登录页
 *   POST supporters.php?action=login     → 提交登录
 *   POST supporters.php?action=logout    → 退出
 *   POST supporters.php?action=add       → 新增（昵称 / 金额 / 时间 / 头像）
 *   POST supporters.php?action=delete    → 按 id 删除
 *   POST supporters.php?action=clear-avatar → 清除某条头像
 *   POST supporters.php?action=toggle    → 切换 App 内展示开关（金额 / 昵称打码）
 *
 * 脚本上传（无需登录态）：
 *   POST supporters.php?action=save
 *        Header: X-Admin-Password: <口令>
 *        Body:   application/json {"supporters":[...]}
 */

const ADMIN_PASSWORD = 'REPLACE_WITH_A_PRIVATE_RANDOM_PASSWORD';
const DATA_FILE_NAME = 'supporters.json';
const AVATAR_DIR_NAME = 'supporters-avatars';
const MAX_ENTRIES = 500;
const MAX_NAME_LENGTH = 40;
const MAX_AVATAR_BYTES = 2097152;
const QQ_AVATAR_REFRESH_SECONDS = 21600;
const QQ_AVATAR_RETRY_SECONDS = 900;
const REMEMBER_COOKIE = 'seal_supporters_remember';
const REMEMBER_SECONDS = 2592000;

function dataFilePath(): string
{
    return __DIR__ . '/' . DATA_FILE_NAME;
}

// Keep QQ bindings in executable PHP storage, not in the legacy public JSON.
function privateDataFilePath(): string
{
    return __DIR__ . '/supporters-private.php';
}

function readStoredPayload(): ?array
{
    $private = privateDataFilePath();
    if (is_file($private)) {
        $raw = (string) file_get_contents($private);
        $body = preg_match('/^<\?php http_response_code\(404\); exit; \/\/ ([A-Za-z0-9+\/=]+)\s*$/D', $raw, $match)
            ? base64_decode($match[1], true) : false;
        return $body === false ? null : json_decode($body, true);
    }
    $legacy = dataFilePath();
    return is_file($legacy) ? json_decode((string) file_get_contents($legacy), true) : null;
}

function avatarDirectory(): string
{
    return __DIR__ . '/' . AVATAR_DIR_NAME;
}

function respondJSON(array $body, int $status = 200): void
{
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
    header('X-Content-Type-Options: nosniff');
    echo json_encode($body, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRESERVE_ZERO_FRACTION);
    exit;
}

function failJSON(string $code, string $message, int $status): void
{
    respondJSON(['ok' => false, 'error' => $code, 'message' => $message], $status);
}

function isConfigured(): bool
{
    return storedPasswordHash() !== null
        || (ADMIN_PASSWORD !== '' && strpos(ADMIN_PASSWORD, 'REPLACE_') !== 0);
}

function adminKeyPath(): string
{
    return __DIR__ . '/supporters-admin-key.php';
}

/// 口令哈希存放在 .php 文件里，直接访问会被 Web 服务器执行而不会泄露内容。
function storedPasswordHash(): ?string
{
    $path = adminKeyPath();
    if (!is_file($path)) {
        return null;
    }
    $contents = (string) file_get_contents($path);
    if (preg_match('/password_hash:\s*(\S+)/', $contents, $match) !== 1) {
        return null;
    }
    return $match[1];
}

function storePasswordHash(string $hash): bool
{
    $path = adminKeyPath();
    $contents = "<?php\n// password_hash: " . $hash . "\nhttp_response_code(404);\nexit;\n";
    $temporary = tempnam(__DIR__, '.seal-key-');
    if ($temporary === false) {
        return false;
    }
    if (file_put_contents($temporary, $contents, LOCK_EX) === false) {
        @unlink($temporary);
        return false;
    }
    if (!rename($temporary, $path)) {
        @unlink($temporary);
        return false;
    }
    @chmod($path, 0600);
    return true;
}

function startSession(): void
{
    if (session_status() === PHP_SESSION_ACTIVE) {
        return;
    }
    $secure = requestIsHTTPS();
    if (PHP_VERSION_ID >= 70300) {
        session_set_cookie_params([
            'lifetime' => 0, 'path' => '/', 'httponly' => true, 'secure' => $secure, 'samesite' => 'Lax',
        ]);
    } else {
        session_set_cookie_params(0, '/', '', $secure, true);
    }
    session_name('seal_supporters_admin');
    session_start();
}

function requestIsHTTPS(): bool
{
    return (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off')
        || strtolower((string) ($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '')) === 'https';
}

function rememberPath(string $token): ?string
{
    if (!isConfigured() || preg_match('/^[a-f0-9]{64}$/D', $token) !== 1) {
        return null;
    }
    return __DIR__ . '/.seal-supporters-remember-'
        . hash_hmac('sha256', $token, storedPasswordHash() ?? ADMIN_PASSWORD) . '.php';
}

function rememberCookie(string $token, int $expires): void
{
    if (PHP_VERSION_ID >= 70300) {
        setcookie(REMEMBER_COOKIE, $token, [
            'expires' => $expires, 'path' => '/', 'secure' => true, 'httponly' => true, 'samesite' => 'Lax',
        ]);
    } else {
        setcookie(REMEMBER_COOKIE, $token, $expires, '/', '', true, true);
    }
}

function forgetAdminLogin(): void
{
    $path = rememberPath((string) ($_COOKIE[REMEMBER_COOKIE] ?? ''));
    if ($path !== null && is_file($path)) { @unlink($path); }
    rememberCookie('', time() - 3600);
}

function rememberAdminLogin(): void
{
    if (!requestIsHTTPS()) { return; }
    forgetAdminLogin();
    foreach (glob(__DIR__ . '/.seal-supporters-remember-*.php') ?: [] as $expired) {
        if ((int) @filemtime($expired) + REMEMBER_SECONDS < time()) { @unlink($expired); }
    }
    $token = bin2hex(random_bytes(32));
    $file = rememberPath($token);
    if ($file !== null && @file_put_contents($file, '<?php http_response_code(404); exit;', LOCK_EX) !== false) {
        @chmod($file, 0600);
        rememberCookie($token, time() + REMEMBER_SECONDS);
    }
}

function isAuthenticated(): bool
{
    startSession();
    if (($_SESSION['admin'] ?? false) === true) { return true; }
    if (!requestIsHTTPS()) { return false; }
    $file = rememberPath((string) ($_COOKIE[REMEMBER_COOKIE] ?? ''));
    if ($file === null || !is_file($file) || (int) @filemtime($file) + REMEMBER_SECONDS <= time()) { return false; }
    session_regenerate_id(true);
    $_SESSION['admin'] = true;
    return true;
}

function suppliedPassword(): string
{
    $header = (string) ($_SERVER['HTTP_X_ADMIN_PASSWORD'] ?? '');
    if ($header !== '') {
        return $header;
    }
    return (string) ($_POST['password'] ?? '');
}

function passwordMatches(string $value): bool
{
    if ($value === '') {
        return false;
    }
    $hash = storedPasswordHash();
    if ($hash !== null) {
        return password_verify($value, $hash);
    }
    return ADMIN_PASSWORD !== ''
        && strpos(ADMIN_PASSWORD, 'REPLACE_') !== 0
        && hash_equals(ADMIN_PASSWORD, $value);
}

function csrfToken(): string
{
    startSession();
    if (empty($_SESSION['csrf']) || !is_string($_SESSION['csrf'])) {
        $_SESSION['csrf'] = bin2hex(random_bytes(16));
    }
    return $_SESSION['csrf'];
}

function requireCsrf(): void
{
    $provided = (string) ($_POST['csrf'] ?? '');
    if ($provided === '' || !hash_equals(csrfToken(), $provided)) {
        http_response_code(400);
        header('Content-Type: text/plain; charset=utf-8');
        echo 'CSRF 校验失败，请刷新页面后重试。';
        exit;
    }
}

function textLength(string $value): int
{
    return function_exists('mb_strlen') ? (int) mb_strlen($value) : strlen($value);
}

function normalizeId($raw): ?string
{
    if (!is_string($raw)) {
        return null;
    }
    $value = strtolower(trim($raw));
    return preg_match('/^[a-f0-9]{8,32}$/D', $value) === 1 ? $value : null;
}

function newEntryId(): string
{
    return bin2hex(random_bytes(6));
}

function normalizeTimestamp($raw): ?int
{
    if (is_int($raw) || is_float($raw)) {
        $value = (int) $raw;
        return $value > 0 ? $value : null;
    }
    if (!is_string($raw) || trim($raw) === '') {
        return null;
    }
    $parsed = strtotime(trim($raw));
    return $parsed === false ? null : $parsed;
}

function normalizeAvatar($raw): ?string
{
    if (!is_string($raw)) {
        return null;
    }
    $value = trim($raw);
    if ($value === '') {
        return null;
    }
    if (preg_match('~^https://[^\s]+$~i', $value) === 1) {
        return $value;
    }
    return null;
}

function normalizeQQNumber($raw): ?string
{
    if (!is_string($raw) && !is_int($raw)) {
        return null;
    }
    $value = trim((string) $raw);
    return preg_match('/^\d{5,12}$/D', $value) === 1 ? $value : null;
}

function contributionCents($raw): ?int
{
    if (!is_string($raw) && !is_numeric($raw)) { return null; }
    $value = trim((string) $raw);
    if (preg_match('/^[0-9]{1,7}(?:\.[0-9]{1,2})?$/D', $value) !== 1) { return null; }
    $parts = explode('.', $value, 2);
    $cents = ((int) $parts[0]) * 100 + (int) str_pad($parts[1] ?? '', 2, '0');
    return $cents >= 1 && $cents <= 100000000 ? $cents : null;
}

function normalizeContributions($raw): array
{
    if (!is_array($raw)) { return []; }
    $history = [];
    foreach ($raw as $payment) {
        if (!is_array($payment)) { continue; }
        $id = normalizeId($payment['id'] ?? null);
        $cents = $payment['cents'] ?? null;
        $time = normalizeTimestamp($payment['received_at'] ?? null);
        if ($id !== null && is_int($cents) && $cents >= 1 && $cents <= 100000000 && $time !== null) {
            $history[$id] = ['id' => $id, 'cents' => $cents, 'received_at' => date('c', $time)];
        }
    }
    return array_values($history);
}

function normalizeEntry($raw): ?array
{
    if (!is_array($raw)) {
        return null;
    }
    $rawName = trim((string) ($raw['name'] ?? ''));
    // 昵称留空（或调用方显式标记 anonymous）即匿名：公开数据统一写「匿名」，且不带头像。
    // 管理表单始终提交 anonymous 字段：显式提交「非匿名」时，昵称「匿名」按用户输入尊重之，
    // 不再强制吞回匿名（旧脚本调用不带该字段，历史行为不变）。
    $anonymousFlag = filter_var($raw['anonymous'] ?? false, FILTER_VALIDATE_BOOLEAN) === true;
    $explicitlyPublic = array_key_exists('anonymous', $raw) && $anonymousFlag === false;
    $anonymous = $rawName === ''
        || $anonymousFlag
        || ($rawName === '匿名支持者' && $explicitlyPublic === false)
        || ($rawName === '匿名' && $explicitlyPublic === false);
    // 头像可以单独匿名：保留昵称，但用随机匿名头像替代真实头像。
    $anonymousAvatar = $anonymous
        || filter_var($raw['anonymous_avatar'] ?? false, FILTER_VALIDATE_BOOLEAN) === true;
    if ($anonymous) {
        $name = '匿名';
    } else {
        if (textLength($rawName) > MAX_NAME_LENGTH) {
            return null;
        }
        $name = preg_replace('/[\x00-\x1F\x7F]/u', '', $rawName) ?? '';
    }

    $amount = null;
    $rawAmount = $raw['amount'] ?? null;
    if ($rawAmount !== null && $rawAmount !== '') {
        // 允许「¥13.50」「13,50」「1,234.5」这类写法，只在取值时剥掉货币符号与千分位。
        if (is_string($rawAmount)) {
            $rawAmount = str_replace([',', '，'], '', $rawAmount);
            $rawAmount = preg_replace('/[^0-9.\-]/', '', $rawAmount) ?? '';
        }
        if ($rawAmount === '' || !is_numeric($rawAmount)) {
            return null;
        }
        $amount = round((float) $rawAmount, 2);
        if ($amount < 0 || $amount > 1000000) {
            return null;
        }
    }

    // 时间只有一个来源：created_at；date 由它派生，避免两份数据不一致。
    $timestamp = normalizeTimestamp($raw['created_at'] ?? null);
    if ($timestamp === null) {
        $legacyDate = trim((string) ($raw['date'] ?? ''));
        if ($legacyDate !== '') {
            if (preg_match('/^\d{4}-\d{2}-\d{2}( \d{2}:\d{2}(:\d{2})?)?$/D', $legacyDate) === 1) {
                $parsed = strtotime($legacyDate);
                $timestamp = $parsed === false ? null : $parsed;
            }
        }
    }
    if ($timestamp === null) {
        $timestamp = time();
    }

    $id = normalizeId($raw['id'] ?? null) ?? newEntryId();

    $entry = [
        'id' => $id,
        'name' => $name,
        'date' => date('Y-m-d H:i:s', $timestamp),
        'created_at' => date('c', $timestamp),
    ];
    if ($amount !== null) {
        $entry['amount'] = $amount;
    }
    // 匿名记录不保存头像，避免公开数据里出现可识别信息。
    if ($anonymousAvatar) {
        if ($anonymous) {
            $entry['anonymous'] = true;
        }
        $entry['anonymous_avatar'] = true;
        // 12 种匿名头像组合；编辑时保留原组合，旧数据按 id 稳定推导。
        $variant = $raw['avatar_variant'] ?? null;
        $entry['avatar_variant'] = is_numeric($variant)
            ? max(0, min(11, (int) $variant))
            : abs((int) crc32($id)) % 12;
    } else {
        $avatar = normalizeAvatar($raw['avatar'] ?? null);
        if ($avatar !== null) {
            $entry['avatar'] = $avatar;
        }
        $qq = normalizeQQNumber($raw['qq_number'] ?? null);
        $key = normalizeId($raw['qq_avatar_key'] ?? null);
        if ($qq !== null && $key !== null) {
            $entry['qq_number'] = $qq;
            $entry['qq_avatar_key'] = $key;
        }
    }
    // 单条覆盖：不填则跟随全局开关。
    if (array_key_exists('hide_amount', $raw) && $raw['hide_amount'] !== null && $raw['hide_amount'] !== '') {
        $entry['hide_amount'] = (bool) $raw['hide_amount'];
    }
    if (array_key_exists('mask_name', $raw) && $raw['mask_name'] !== null && $raw['mask_name'] !== '') {
        $entry['mask_name'] = (bool) $raw['mask_name'];
    }
    $contributions = normalizeContributions($raw['contributions'] ?? null);
    if ($contributions !== []) { $entry['contributions'] = $contributions; }
    return $entry;
}

function carouselSpeed($value): float
{
    if (!is_numeric($value) || !is_finite((float) $value)) {
        return 1.0;
    }
    return round(max(0.5, min(2.0, (float) $value)), 2);
}

/// 展示开关由服务端控制。
function readFlags(): array
{
    $defaults = ['show_date' => false, 'show_amount' => true, 'mask_names' => false, 'carousel_style' => 'step', 'carousel_speed' => 1.0];
    $decoded = readStoredPayload();
    if (!is_array($decoded)) {
        return $defaults;
    }
    // 轮播方案：step=步进轮播（默认），marquee=连续跑马灯，sequential=上下排交替逐格；非法值回落到步进。
    $carouselStyle = (string) ($decoded['carousel_style'] ?? 'step');
    if (!in_array($carouselStyle, ['step', 'marquee', 'sequential'], true)) {
        $carouselStyle = 'step';
    }
    return [
        'show_date' => ($decoded['show_date'] ?? false) === true,
        'show_amount' => ($decoded['show_amount'] ?? true) === true,
        'mask_names' => ($decoded['mask_names'] ?? false) === true,
        'carousel_style' => $carouselStyle,
        'carousel_speed' => carouselSpeed($decoded['carousel_speed'] ?? 1),
    ];
}

/// 最近一条匿名记录使用的色系（0-5），用于新增时避免相邻撞色。
function latestAnonymousFamily(array $entries): ?int
{
    $latest = null;
    $latestTime = -1;
    foreach ($entries as $entry) {
        if (empty($entry['anonymous'])) {
            continue;
        }
        $time = strtotime((string) ($entry['created_at'] ?? '')) ?: 0;
        if ($time >= $latestTime) {
            $latestTime = $time;
            $latest = $entry;
        }
    }
    if ($latest === null || !isset($latest['avatar_variant'])) {
        return null;
    }
    return intdiv((int) $latest['avatar_variant'], 2);
}

/// 随机取一种匿名头像组合；可避开指定色系。
function randomAnonymousVariant(?int $avoidFamily = null): int
{
    $slots = [];
    foreach (range(0, 11) as $slot) {
        if ($avoidFamily === null || intdiv($slot, 2) !== $avoidFamily) {
            $slots[] = $slot;
        }
    }
    return $slots[array_rand($slots)];
}

function readEntries(): array
{
    $decoded = readStoredPayload();
    if (!is_array($decoded)) {
        return [];
    }
    $items = $decoded['supporters'] ?? $decoded;
    if (!is_array($items)) {
        return [];
    }
    $entries = [];
    $seenIds = [];
    foreach ($items as $item) {
        $entry = normalizeEntry($item);
        if ($entry === null) {
            continue;
        }
        // id 冲突时重新生成，避免面板删除时误伤。
        if (isset($seenIds[$entry['id']])) {
            $entry['id'] = newEntryId();
        }
        $seenIds[$entry['id']] = true;
        $entries[] = $entry;
    }
    return $entries;
}

function sortEntries(array $entries): array
{
    usort($entries, static function (array $left, array $right): int {
        return strtotime((string) $right['created_at']) <=> strtotime((string) $left['created_at']);
    });
    return $entries;
}

/// 后台列表的紧凑时间：当年只显示「月-日 时:分」，跨年显示「YY-月-日 时:分」。
function compactDateLabel(string $dateTime): string
{
    if (strlen($dateTime) < 16) {
        return $dateTime;
    }
    $year = substr($dateTime, 0, 4);
    $monthDay = substr($dateTime, 5, 5);
    $clock = substr($dateTime, 11, 5);
    if ($year === date('Y')) {
        return $monthDay . ' ' . $clock;
    }
    return substr($year, 2, 2) . '-' . $monthDay . ' ' . $clock;
}

/// 后台列表筛选：日期范围（含首尾两天）＋ 昵称关键词。
function filterEntries(array $entries, string $from, string $to, string $keyword): array
{
    $lower = static function (string $value): string {
        return function_exists('mb_strtolower') ? mb_strtolower($value) : strtolower($value);
    };
    $needle = $lower(trim($keyword));
    $filtered = [];
    foreach ($entries as $entry) {
        $day = substr((string) $entry['date'], 0, 10);
        if ($from !== '' && $day < $from) {
            continue;
        }
        if ($to !== '' && $day > $to) {
            continue;
        }
        if ($needle !== '' && strpos($lower((string) $entry['name']), $needle) === false) {
            continue;
        }
        $filtered[] = $entry;
    }
    return $filtered;
}

/// 后台列表排序：time_desc（默认）/ time_asc / amount_desc。
function sortFilteredEntries(array $entries, string $sort): array
{
    usort($entries, static function (array $left, array $right) use ($sort): int {
        if ($sort === 'amount_desc') {
            return ((float) ($right['amount'] ?? 0)) <=> ((float) ($left['amount'] ?? 0));
        }
        $comparison = strtotime((string) $right['created_at']) <=> strtotime((string) $left['created_at']);
        return $sort === 'time_asc' ? -$comparison : $comparison;
    });
    return $entries;
}

/// 读取后台列表的日期 / 关键词 / 排序参数，非法值直接忽略。
function adminListFilters(): array
{
    $from = trim((string) ($_GET['from'] ?? ''));
    $to = trim((string) ($_GET['to'] ?? ''));
    $keyword = trim((string) ($_GET['q'] ?? ''));
    $sort = (string) ($_GET['sort'] ?? 'time_desc');
    if (preg_match('/^\d{4}-\d{2}-\d{2}$/D', $from) !== 1) {
        $from = '';
    }
    if (preg_match('/^\d{4}-\d{2}-\d{2}$/D', $to) !== 1) {
        $to = '';
    }
    if ($from !== '' && $to !== '' && $from > $to) {
        [$from, $to] = [$to, $from];
    }
    if (!in_array($sort, ['time_desc', 'time_asc', 'amount_desc'], true)) {
        $sort = 'time_desc';
    }
    if (textLength($keyword) > 40) {
        $keyword = function_exists('mb_substr') ? mb_substr($keyword, 0, 40) : substr($keyword, 0, 40);
    }
    return ['from' => $from, 'to' => $to, 'q' => $keyword, 'sort' => $sort];
}

function totalAmount(array $entries): float
{
    $total = 0.0;
    foreach ($entries as $entry) {
        if (isset($entry['amount'])) {
            $total += (float) $entry['amount'];
        }
    }
    return round($total, 2);
}

function writeEntries(array $entries, ?array $flags = null): bool
{
    $entries = array_slice(sortEntries($entries), 0, MAX_ENTRIES);
    $flags = $flags ?? readFlags();
    // Keep a strictly advancing timestamp for older clients comparing only updated_at.
    $previous = readStoredPayload();
    $previousStamp = normalizeTimestamp($previous['updated_at'] ?? null) ?? 0;
    $payload = [
        'schema_version' => 1,
        'updated_at' => gmdate('c', max(time(), $previousStamp + 1)),
        'show_date' => $flags['show_date'],
        'show_amount' => $flags['show_amount'],
        'mask_names' => $flags['mask_names'],
        'carousel_style' => $flags['carousel_style'],
        'carousel_speed' => $flags['carousel_speed'],
        'count' => count($entries),
        'total_amount' => totalAmount($entries),
        'supporters' => array_values($entries),
    ];
    $json = json_encode($payload, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT | JSON_PRESERVE_ZERO_FRACTION);
    if (!is_string($json)) {
        return false;
    }
    $path = privateDataFilePath();
    $temporary = __DIR__ . '/.supporters-' . bin2hex(random_bytes(12)) . '.php';
    $protected = "<?php http_response_code(404); exit; // " . base64_encode($json) . "\n";
    if (file_put_contents($temporary, $protected, LOCK_EX) === false) {
        @unlink($temporary);
        return false;
    }
    if (!rename($temporary, $path)) {
        @unlink($temporary);
        return false;
    }
    @chmod($path, 0600);
    return true;
}

/// 头像统一走 PHP 代理并加长缓存：文件名带随机后缀，换头像才会换 URL。
function avatarProxyURL(string $avatarURL): string
{
    $path = parse_url($avatarURL, PHP_URL_PATH);
    $name = is_string($path) ? basename($path) : '';
    if ($name === '') {
        return $avatarURL;
    }
    $https = (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off')
        || strtolower((string) ($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '')) === 'https';
    $host = (string) ($_SERVER['HTTP_HOST'] ?? 'zs.mjorb.eu.cc');
    return ($https ? 'https' : 'http') . '://' . $host
        . '/supporters.php?action=avatar&file=' . rawurlencode($name);
}

function qqAvatarSlot(): int
{
    return intdiv(time(), QQ_AVATAR_REFRESH_SECONDS);
}

function entryAvatarURL(array $entry): ?string
{
    if (isset($entry['qq_number'], $entry['qq_avatar_key'])) {
        $scheme = requestIsHTTPS() ? 'https' : 'http';
        $host = (string) ($_SERVER['HTTP_HOST'] ?? 'zs.mjorb.eu.cc');
        return $scheme . '://' . $host . '/supporters.php?action=qq-avatar&id='
            . rawurlencode($entry['id']) . '&key=' . rawurlencode($entry['qq_avatar_key']) . '&v=' . qqAvatarSlot();
    }
    return isset($entry['avatar']) ? avatarProxyURL((string) $entry['avatar']) : null;
}

function publicPayload(): array
{
    $entries = sortEntries(readEntries());
    $hasQQ = false;
    foreach ($entries as &$entry) {
        $hasQQ = $hasQQ || isset($entry['qq_number']);
        $avatar = entryAvatarURL($entry);
        if ($avatar !== null) { $entry['avatar'] = $avatar; }
        unset($entry['qq_number'], $entry['qq_avatar_key'], $entry['contributions']);
    }
    unset($entry);
    $path = is_file(privateDataFilePath()) ? privateDataFilePath() : dataFilePath();
    $stamp = is_file($path) ? (int) filemtime($path) : 0;
    $stored = readStoredPayload();
    $stamp = max($stamp, normalizeTimestamp($stored['updated_at'] ?? null) ?? 0);
    if ($hasQQ) { $stamp = max($stamp, qqAvatarSlot() * QQ_AVATAR_REFRESH_SECONDS); }
    $flags = readFlags();
    return [
        'schema_version' => 1,
        'updated_at' => $stamp > 0 ? gmdate('c', $stamp) : null,
        'show_date' => $flags['show_date'],
        'show_amount' => $flags['show_amount'],
        'mask_names' => $flags['mask_names'],
        'carousel_style' => $flags['carousel_style'],
        'carousel_speed' => $flags['carousel_speed'],
        'count' => count($entries),
        'total_amount' => totalAmount($entries),
        'supporters' => array_values($entries),
    ];
}

function decodePayload(): ?array
{
    $raw = (string) file_get_contents('php://input');
    $trimmed = trim($raw);
    if ($trimmed !== '' && ($trimmed[0] === '{' || $trimmed[0] === '[')) {
        $decoded = json_decode($trimmed, true);
        if (is_array($decoded)) {
            return $decoded;
        }
    }
    $payload = (string) ($_POST['payload'] ?? '');
    if ($payload !== '') {
        $decoded = json_decode($payload, true);
        if (is_array($decoded)) {
            return $decoded;
        }
    }
    return null;
}

function entriesFromPayload(array $decoded): ?array
{
    $items = $decoded['supporters'] ?? $decoded;
    if (!is_array($items)) {
        return null;
    }
    $entries = [];
    foreach ($items as $item) {
        $entry = normalizeEntry($item);
        if ($entry === null) {
            return null;
        }
        $entries[] = $entry;
    }
    return $entries;
}

/// 把上传的头像落到 supporters-avatars/<id>.<ext>，返回可公开访问的 https 地址。
function storeAvatarUpload(string $entryId): array
{
    if (!isset($_FILES['avatar_file']) || !is_array($_FILES['avatar_file'])) {
        return [null, null];
    }
    $file = $_FILES['avatar_file'];
    $error = (int) ($file['error'] ?? UPLOAD_ERR_NO_FILE);
    if ($error === UPLOAD_ERR_NO_FILE) {
        return [null, null];
    }
    if ($error !== UPLOAD_ERR_OK) {
        return [null, '头像上传失败，请检查服务器上传限制。'];
    }
    $temporary = (string) ($file['tmp_name'] ?? '');
    $size = (int) ($file['size'] ?? 0);
    if ($size < 1 || $size > MAX_AVATAR_BYTES) {
        return [null, '头像不能超过 2 MB。'];
    }
    $info = @getimagesize($temporary);
    $allowed = [IMAGETYPE_JPEG => 'jpg', IMAGETYPE_PNG => 'png', IMAGETYPE_WEBP => 'webp'];
    if (!is_array($info) || !isset($allowed[$info[2]])) {
        return [null, '头像只支持 jpg / png / webp。'];
    }
    $directory = avatarDirectory();
    if (!is_dir($directory) && !mkdir($directory, 0755, true) && !is_dir($directory)) {
        return [null, '头像目录创建失败，请检查站点目录权限。'];
    }
    $extension = $allowed[$info[2]];
    // 文件名带随机后缀：替换头像时旧文件不会再被同名覆盖误删，
    // URL 每次替换都会变，CDN 与 App 的本地缓存也不会继续返回旧图。
    $fileName = $entryId . '-' . bin2hex(random_bytes(4)) . '.' . $extension;
    $destination = $directory . '/' . $fileName;
    if (!move_uploaded_file($temporary, $destination)) {
        return [null, '保存头像失败，请检查目录权限。'];
    }
    @chmod($destination, 0644);
    $host = (string) ($_SERVER['HTTP_HOST'] ?? '');
    if ($host === '') {
        return [null, '无法确定站点地址。'];
    }
    return ['https://' . $host . '/' . AVATAR_DIR_NAME . '/' . $fileName, null];
}

/// 只请求固定的腾讯头像地址；限制响应大小、超时和重定向，避免把后台代理变成任意 URL 下载器。
function fetchQQEndpoint(string $url, int $maxBytes, int $timeoutSeconds = 7): ?string
{
    $timeoutSeconds = max(1, min(7, $timeoutSeconds));
    if (function_exists('curl_init')) {
        $body = '';
        $curl = curl_init($url);
        if ($curl === false) {
            return null;
        }
        curl_setopt_array($curl, [
            CURLOPT_RETURNTRANSFER => false,
            CURLOPT_FOLLOWLOCATION => false,
            CURLOPT_CONNECTTIMEOUT => min(3, $timeoutSeconds),
            CURLOPT_TIMEOUT => $timeoutSeconds,
            CURLOPT_SSL_VERIFYPEER => true,
            CURLOPT_SSL_VERIFYHOST => 2,
            CURLOPT_USERAGENT => 'Seal-Supporters/1.0',
            CURLOPT_WRITEFUNCTION => static function ($handle, string $chunk) use (&$body, $maxBytes): int {
                if (strlen($body) + strlen($chunk) > $maxBytes) {
                    return 0;
                }
                $body .= $chunk;
                return strlen($chunk);
            },
        ]);
        $ok = curl_exec($curl);
        $status = (int) curl_getinfo($curl, CURLINFO_RESPONSE_CODE);
        curl_close($curl);
        return $ok !== false && $status === 200 && $body !== '' ? $body : null;
    }

    $context = stream_context_create([
        'http' => [
            'method' => 'GET',
            'timeout' => $timeoutSeconds,
            'follow_location' => 0,
            'max_redirects' => 0,
            'header' => "User-Agent: Seal-Supporters/1.0\r\n",
        ],
        'ssl' => ['verify_peer' => true, 'verify_peer_name' => true],
    ]);
    $stream = @fopen($url, 'rb', false, $context);
    if ($stream === false) {
        return null;
    }
    $body = stream_get_contents($stream, $maxBytes + 1);
    fclose($stream);
    if (!is_string($body) || $body === '' || strlen($body) > $maxBytes) {
        return null;
    }
    return $body;
}

function qqCachePrefix(array $entry): ?string
{
    $key = normalizeId($entry['qq_avatar_key'] ?? null);
    return $key === null ? null : avatarDirectory() . '/qq-' . $key;
}

function deleteQQAvatarCache(array $entry): void
{
    $prefix = qqCachePrefix($entry);
    if ($prefix !== null) {
        @unlink($prefix . '.image');
        @unlink($prefix . '.lock');
    }
}

function serveQQAvatar(array $entry): void
{
    $prefix = qqCachePrefix($entry);
    if ($prefix === null) { http_response_code(404); return; }
    $path = $prefix . '.image';
    $lockPath = $prefix . '.lock';
    if (!is_dir(avatarDirectory())) { @mkdir(avatarDirectory(), 0755, true); }
    $lock = @fopen($lockPath, 'c+b');
    if ($lock !== false && flock($lock, LOCK_EX | LOCK_NB)) {
        clearstatcache(true, $path);
        $fresh = is_file($path) && (int) filemtime($path) >= qqAvatarSlot() * QQ_AVATAR_REFRESH_SECONDS;
        $lastAttempt = (int) stream_get_contents($lock);
        if (!$fresh && time() - $lastAttempt >= QQ_AVATAR_RETRY_SECONDS) {
            rewind($lock);
            ftruncate($lock, 0);
            fwrite($lock, (string) time());
            fflush($lock);
            $url = 'https://q1.qlogo.cn/g?b=qq&nk=' . rawurlencode($entry['qq_number'])
                . '&s=640&t=' . qqAvatarSlot();
            $bytes = fetchQQEndpoint($url, MAX_AVATAR_BYTES, 3);
            $info = $bytes === null ? false : @getimagesizefromstring($bytes);
            if (is_array($info) && in_array($info[2], [IMAGETYPE_JPEG, IMAGETYPE_PNG, IMAGETYPE_WEBP], true)) {
                $temp = tempnam(avatarDirectory(), '.qq-');
                if ($temp !== false) {
                    if (file_put_contents($temp, $bytes) !== strlen($bytes) || !rename($temp, $path)) {
                        @unlink($temp);
                    }
                }
            }
        }
        flock($lock, LOCK_UN);
    }
    if ($lock !== false) { fclose($lock); }
    clearstatcache(true, $path);
    $fresh = is_file($path) && (int) filemtime($path) >= qqAvatarSlot() * QQ_AVATAR_REFRESH_SECONDS;
    if (!is_file($path)) {
        $legacy = isset($entry['avatar']) ? parse_url($entry['avatar'], PHP_URL_PATH) : null;
        if (is_string($legacy)) { $path = avatarDirectory() . '/' . basename($legacy); }
    }
    if (!is_file($path)) {
        header('Cache-Control: no-store');
        http_response_code(404);
        return;
    }
    $info = @getimagesize($path);
    header('Content-Type: ' . ($info['mime'] ?? 'image/jpeg'));
    header('Cache-Control: public, max-age=' . ($fresh ? '300' : '30'));
    readfile($path);
}

function deleteAvatarFile(string $avatarURL): void
{
    $path = parse_url($avatarURL, PHP_URL_PATH);
    if (!is_string($path)) {
        return;
    }
    $name = basename($path);
    if ($name === '' || $name === '.' || $name === '..') {
        return;
    }
    $file = avatarDirectory() . '/' . $name;
    if (is_file($file)) {
        @unlink($file);
    }
}

function redirectToPanel(): void
{
    header('Location: ' . strtok((string) ($_SERVER['REQUEST_URI'] ?? 'supporters.php'), '?') . '?action=admin');
    exit;
}

$action = (string) ($_GET['action'] ?? '');
$method = (string) ($_SERVER['REQUEST_METHOD'] ?? 'GET');

// Serialize record read/modify/write operations across admin sessions.
if ($method === 'POST' && in_array($action, ['save', 'add', 'update', 'delete', 'clear-avatar', 'toggle', 'append-contribution', 'remove-contribution'], true)) {
    $recordsLock = @fopen(__DIR__ . '/.supporters-write.lock', 'c');
    if ($recordsLock === false || !flock($recordsLock, LOCK_EX)) {
        failJSON('storage_unavailable', '记录暂时无法写入，请重试。', 503);
    }
}

if ($method === 'POST' && $action === 'lookup-qq') {
    if (!isAuthenticated()) {
        failJSON('unauthorized', '请先登录后台。', 401);
    }
    requireCsrf();
    $qqRaw = trim((string) ($_POST['qq_number'] ?? ''));
    $qq = normalizeQQNumber($qqRaw);
    if ($qq === null) {
        failJSON('invalid_qq', '请输入 5–12 位数字 QQ 号。', 400);
    }
    respondJSON([
        'ok' => true,
        'qq_number' => $qq,
        'avatar_url' => 'https://q1.qlogo.cn/g?b=qq&nk=' . rawurlencode($qq) . '&s=640',
        'message' => '保存后自动跟随 QQ 头像更新。',
    ]);
}

if ($method === 'GET' && $action === 'qq-avatar') {
    $id = normalizeId($_GET['id'] ?? null);
    $key = normalizeId($_GET['key'] ?? null);
    foreach (readEntries() as $entry) {
        if ($id === $entry['id'] && $key !== null && $key === ($entry['qq_avatar_key'] ?? null)) {
            serveQQAvatar($entry);
            exit;
        }
    }
    header('Cache-Control: no-store');
    http_response_code(404);
    exit;
}

if ($method === 'GET' && $action === 'avatar') {
    $name = basename((string) ($_GET['file'] ?? ''));
    if (preg_match('/^[A-Za-z0-9._-]+\.(?:jpg|jpeg|png|webp)$/i', $name) !== 1) {
        http_response_code(404);
        exit;
    }
    $path = avatarDirectory() . '/' . $name;
    if (!is_file($path)) {
        http_response_code(404);
        exit;
    }
    $mime = function_exists('mime_content_type') ? (mime_content_type($path) ?: 'image/jpeg') : 'image/jpeg';
    header('Content-Type: ' . $mime);
    header('Cache-Control: public, max-age=31536000, immutable');
    header('Content-Length: ' . (string) filesize($path));
    readfile($path);
    exit;
}

if ($method === 'GET' && ($action === '' || $action === 'list')) {
    respondJSON(publicPayload());
}

if ($method === 'POST' && $action === 'save') {
    if (!isAuthenticated() && !passwordMatches(suppliedPassword())) {
        failJSON('unauthorized', '口令错误。', 401);
    }
    $decoded = decodePayload();
    if ($decoded === null) {
        failJSON('invalid_payload', '请求体不是有效 JSON。', 422);
    }
    $entries = entriesFromPayload($decoded);
    if ($entries === null) {
        failJSON('invalid_entry', '存在格式不正确的记录：name 必填，日期需为 yyyy-MM-dd HH:mm:ss 或 ISO8601。', 422);
    }
    // Older sync callers only know the public schema. Preserve an existing binding
    // when the incoming record refers to the same entry and has no replacement avatar.
    $existingByID = array_column(readEntries(), null, 'id');
    foreach ($entries as &$entry) {
        $existing = $existingByID[$entry['id']] ?? null;
        if (isset($existing['contributions'])) { $entry['contributions'] = $existing['contributions']; }
        if (!empty($entry['anonymous_avatar']) || !isset($existing['qq_number'])) { continue; }
        $incomingAvatar = $entry['avatar'] ?? null;
        if ($incomingAvatar !== null && $incomingAvatar !== ($existing['avatar'] ?? null)
            && $incomingAvatar !== entryAvatarURL($existing)) { continue; }
        $entry['qq_number'] = $existing['qq_number'];
        $entry['qq_avatar_key'] = $existing['qq_avatar_key'];
        if (isset($existing['avatar'])) {
            $entry['avatar'] = $existing['avatar'];
        } else {
            unset($entry['avatar']);
        }
    }
    unset($entry);
    $flags = readFlags();
    if (isset($decoded['show_date'])) {
        $flags['show_date'] = (bool) $decoded['show_date'];
    }
    if (isset($decoded['show_amount'])) {
        $flags['show_amount'] = (bool) $decoded['show_amount'];
    }
    if (isset($decoded['mask_names'])) {
        $flags['mask_names'] = (bool) $decoded['mask_names'];
    }
    if (!writeEntries($entries, $flags)) {
        failJSON('storage_unavailable', '写入 supporters.json 失败，请检查目录权限。', 500);
    }
    respondJSON(['ok' => true, 'count' => count($entries)] + publicPayload());
}

if ($method === 'POST' && $action === 'setup') {
    if (isConfigured()) {
        redirectToPanel();
    }
    $password = (string) ($_POST['password'] ?? '');
    $confirm = (string) ($_POST['confirm'] ?? '');
    if (strlen($password) < 8 || $password !== $confirm) {
        header('Location: ?action=admin&error=setup');
        exit;
    }
    if (!storePasswordHash(password_hash($password, PASSWORD_DEFAULT))) {
        http_response_code(500);
        header('Content-Type: text/plain; charset=utf-8');
        echo '写入口令文件失败，请检查站点根目录是否可写。';
        exit;
    }
    startSession();
    session_regenerate_id(true);
    $_SESSION['admin'] = true;
    rememberAdminLogin();
    redirectToPanel();
}

if ($method === 'POST' && $action === 'login') {
    if (!isConfigured()) {
        http_response_code(503);
        echo '请先完成口令设置。';
        exit;
    }
    if (!passwordMatches((string) ($_POST['password'] ?? ''))) {
        header('Location: ?action=admin&error=1');
        exit;
    }
    startSession();
    session_regenerate_id(true);
    $_SESSION['admin'] = true;
    rememberAdminLogin();
    redirectToPanel();
}

if ($method === 'POST' && $action === 'logout') {
    startSession();
    requireCsrf();
    forgetAdminLogin();
    $_SESSION = [];
    session_destroy();
    redirectToPanel();
}

if ($method === 'POST' && $action === 'append-contribution' && isAuthenticated()) {
    requireCsrf();
    $id = normalizeId($_POST['id'] ?? null);
    $payment = normalizeId($_POST['payment_id'] ?? null);
    $cents = contributionCents($_POST['additional_amount'] ?? null);
    $rawTime = is_string($_POST['received_at'] ?? null) ? $_POST['received_at'] : '';
    $beijing = new DateTimeZone('Asia/Shanghai');
    $format = strlen($rawTime) === 16 ? 'Y-m-d\TH:i' : 'Y-m-d\TH:i:s';
    $matchesTime = preg_match('/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2})?$/D', $rawTime) === 1;
    $received = $matchesTime ? DateTimeImmutable::createFromFormat('!' . $format, $rawTime, $beijing) : false;
    $validTime = $received !== false && $received->format($format) === $rawTime && $received->getTimestamp() > 0;
    if ($id === null || $payment === null || $cents === null || !$validTime) {
        header('Location: ?action=admin&append=' . rawurlencode($id ?? '') . '&error=contribution');
        exit;
    }
    if (is_file(privateDataFilePath()) && readStoredPayload() === null) {
        header('Location: ?action=admin&append=' . $id . '&error=save');
        exit;
    }
    $entries = readEntries();
    foreach ($entries as $index => $entry) {
        if ($entry['id'] !== $id) { continue; }
        $history = $entry['contributions'] ?? [];
        if (in_array($payment, array_column($history, 'id'), true)) {
            header('Location: ?action=admin&append=' . $id . '&added=1');
            exit;
        }
        $totalCents = (int) round((float) ($entry['amount'] ?? 0) * 100) + $cents;
        if ($totalCents > 100000000) {
            header('Location: ?action=admin&append=' . $id . '&error=contribution-limit');
            exit;
        }
        $history[] = ['id' => $payment, 'cents' => $cents, 'received_at' => $received->format('c')];
        $entries[$index]['amount'] = $totalCents / 100;
        $entries[$index]['contributions'] = $history;
        header('Location: ?action=admin&append=' . $id . (writeEntries($entries) ? '&added=1' : '&error=save'));
        exit;
    }
    header('Location: ?action=admin&error=entry');
    exit;
}

if ($method === 'POST' && $action === 'remove-contribution' && isAuthenticated()) {
    requireCsrf();
    $id = normalizeId($_POST['id'] ?? null);
    $paymentId = normalizeId($_POST['remove_payment_id'] ?? null);
    if ($id === null || $paymentId === null) {
        header('Location: ?action=admin&error=entry');
        exit;
    }
    $returnTo = '?action=admin&append=' . $id;
    if (is_file(privateDataFilePath()) && readStoredPayload() === null) {
        header('Location: ' . $returnTo . '&error=save');
        exit;
    }
    $entries = readEntries();
    foreach ($entries as $index => $entry) {
        if ($entry['id'] !== $id) { continue; }
        $history = array_column($entry['contributions'] ?? [], null, 'id');
        if (!isset($history[$paymentId])) {
            header('Location: ' . $returnTo . '&error=contribution-missing');
            exit;
        }
        $remainingCents = (int) round((float) ($entry['amount'] ?? 0) * 100) - $history[$paymentId]['cents'];
        if ($remainingCents < 0) {
            header('Location: ' . $returnTo . '&error=contribution-total');
            exit;
        }
        unset($history[$paymentId]);
        $entries[$index]['amount'] = $remainingCents / 100;
        $entries[$index]['contributions'] = array_values($history);
        header('Location: ' . $returnTo . (writeEntries($entries) ? '&removed=1' : '&error=save'));
        exit;
    }
    header('Location: ?action=admin&error=entry');
    exit;
}

if ($method === 'POST' && $action === 'update' && isAuthenticated()) {
    requireCsrf();
    $qqRaw = trim((string) ($_POST['qq_number'] ?? ''));
    $qq = $qqRaw === '' ? null : normalizeQQNumber($qqRaw);
    if ($qqRaw !== '' && $qq === null) {
        header('Location: ?action=admin&error=qq');
        exit;
    }
    $targetId = normalizeId($_POST['id'] ?? null);
    if ($targetId === null) {
        header('Location: ?action=admin&error=entry');
        exit;
    }
    $entries = readEntries();
    $index = null;
    foreach ($entries as $position => $entry) {
        if ($entry['id'] === $targetId) {
            $index = $position;
            break;
        }
    }
    if ($index === null) {
        header('Location: ?action=admin&error=entry');
        exit;
    }
    $existing = $entries[$index];
    $createdAtInput = trim((string) ($_POST['created_at'] ?? ''));
    $updated = normalizeEntry([
        'id' => $targetId,
        'name' => $_POST['name'] ?? '',
        'amount' => $_POST['amount'] ?? ($existing['amount'] ?? null),
        'created_at' => $createdAtInput === '' ? ($existing['created_at'] ?? null) : $createdAtInput,
        'avatar' => $_POST['avatar_url'] ?? null,
        'hide_amount' => isset($_POST['hide_amount']) ? '1' : '',
        'mask_name' => $_POST['mask_name'] ?? '',
        // 隐藏开关未开启时提交的是空字符串（key 仍存在），必须按值判断而不是 isset。
        'anonymous' => !empty($_POST['anonymous']) ? '1' : '',
        'anonymous_avatar' => !empty($_POST['anonymous_avatar']) ? '1' : '',
        'avatar_variant' => $_POST['avatar_variant'] ?? null,
    ]);
    if ($updated === null) {
        header('Location: ?action=admin&error=entry');
        exit;
    }
    // 从公开改为匿名/匿名头像且没有旧组合时随机换一个；编辑已有记录则保留原组合。
    if ((!empty($updated['anonymous']) || !empty($updated['anonymous_avatar']))
        && !isset($_POST['avatar_variant'])) {
        $others = $entries;
        unset($others[$index]);
        $updated['avatar_variant'] = randomAnonymousVariant(latestAnonymousFamily($others));
    }
    $hiddenAvatar = !empty($updated['anonymous_avatar']) || !empty($updated['anonymous']);
    $removeAvatar = isset($_POST['remove_avatar']);
    $uploaded = null;
    if (!$hiddenAvatar && !$removeAvatar) {
        [$uploaded, $avatarError] = storeAvatarUpload($targetId);
        if ($avatarError !== null) {
            header('Location: ?action=admin&error=avatar');
            exit;
        }
    }
    unset($updated['avatar']);
    if ($hiddenAvatar || $removeAvatar) {
        // Removing the avatar also removes its QQ binding.
    } elseif ($uploaded !== null) {
        $updated['avatar'] = $uploaded;
    } elseif ($qq !== null) {
        $sameQQ = ($existing['qq_number'] ?? null) === $qq;
        $updated['qq_number'] = $qq;
        $updated['qq_avatar_key'] = $sameQQ ? $existing['qq_avatar_key'] : bin2hex(random_bytes(16));
        if (isset($existing['avatar'])) { $updated['avatar'] = $existing['avatar']; }
    } elseif (!isset($existing['qq_number']) && isset($existing['avatar'])) {
        $updated['avatar'] = $existing['avatar'];
    }
    if (isset($existing['contributions'])) { $updated['contributions'] = $existing['contributions']; }
    $entries[$index] = $updated;
    if (!writeEntries($entries)) {
        if ($uploaded !== null) { deleteAvatarFile($uploaded); }
        header('Location: ?action=admin&error=save');
        exit;
    }
    if (isset($existing['avatar']) && ($updated['avatar'] ?? null) !== $existing['avatar']) {
        deleteAvatarFile((string) $existing['avatar']);
    }
    if (($existing['qq_avatar_key'] ?? null) !== ($updated['qq_avatar_key'] ?? null)) {
        deleteQQAvatarCache($existing);
    }
    redirectToPanel();
}

if ($method === 'POST' && $action === 'add' && isAuthenticated()) {
    requireCsrf();
    $qqRaw = trim((string) ($_POST['qq_number'] ?? ''));
    $qq = $qqRaw === '' ? null : normalizeQQNumber($qqRaw);
    if ($qqRaw !== '' && $qq === null) {
        header('Location: ?action=admin&error=qq');
        exit;
    }
    $createdAtInput = trim((string) ($_POST['created_at'] ?? ''));
    $entry = normalizeEntry([
        'name' => $_POST['name'] ?? '',
        'amount' => $_POST['amount'] ?? null,
        'created_at' => $createdAtInput === '' ? null : $createdAtInput,
        'avatar' => $_POST['avatar_url'] ?? null,
        'hide_amount' => isset($_POST['hide_amount']) ? '1' : '',
        'mask_name' => $_POST['mask_name'] ?? '',
        'anonymous' => !empty($_POST['anonymous']) ? '1' : '',
        'anonymous_avatar' => !empty($_POST['anonymous_avatar']) ? '1' : '',
    ]);
    if ($entry === null) {
        header('Location: ?action=admin&error=entry');
        exit;
    }
    $entries = readEntries();
    $avatarURL = null;
    if (!empty($entry['anonymous_avatar']) || !empty($entry['anonymous'])) {
        $entry['avatar_variant'] = randomAnonymousVariant(latestAnonymousFamily($entries));
    } else {
        [$avatarURL, $avatarError] = storeAvatarUpload($entry['id']);
        if ($avatarError !== null) {
            header('Location: ?action=admin&error=avatar');
            exit;
        }
        if ($avatarURL !== null) {
            $entry['avatar'] = $avatarURL;
        } elseif ($qq !== null) {
            $entry['qq_number'] = $qq;
            $entry['qq_avatar_key'] = bin2hex(random_bytes(16));
        }
    }
    $entries[] = $entry;
    if (!writeEntries($entries)) {
        if ($avatarURL !== null) { deleteAvatarFile($avatarURL); }
        header('Location: ?action=admin&error=save');
        exit;
    }
    redirectToPanel();
}

if ($method === 'POST' && $action === 'delete' && isAuthenticated()) {
    requireCsrf();
    $targetId = normalizeId($_POST['id'] ?? null);
    if ($targetId === null) {
        header('Location: ?action=admin&error=entry');
        exit;
    }
    $entries = readEntries();
    $remaining = [];
    foreach ($entries as $entry) {
        if ($entry['id'] === $targetId) {
            if (isset($entry['avatar'])) {
                deleteAvatarFile((string) $entry['avatar']);
            }
            deleteQQAvatarCache($entry);
            continue;
        }
        $remaining[] = $entry;
    }
    if (!writeEntries($remaining)) { header('Location: ?action=admin&error=save'); exit; }
    redirectToPanel();
}

if ($method === 'POST' && $action === 'clear-avatar' && isAuthenticated()) {
    requireCsrf();
    $targetId = normalizeId($_POST['id'] ?? null);
    $entries = readEntries();
    foreach ($entries as $index => $entry) {
        if ($entry['id'] !== $targetId) {
            continue;
        }
        if (isset($entry['avatar'])) {
            deleteAvatarFile((string) $entry['avatar']);
            unset($entries[$index]['avatar']);
        }
        unset($entries[$index]['qq_number'], $entries[$index]['qq_avatar_key']);
        deleteQQAvatarCache($entry);
        break;
    }
    if (!writeEntries(array_values($entries))) { header('Location: ?action=admin&error=save'); exit; }
    redirectToPanel();
}

if ($method === 'POST' && $action === 'toggle' && isAuthenticated()) {
    requireCsrf();
    $field = (string) ($_POST['field'] ?? '');
    $flags = readFlags();
    if (array_key_exists($field, $flags)) {
        if ($field === 'carousel_style') {
            // 轮播方式是多选一，不是布尔开关。
            $value = (string) ($_POST['value'] ?? 'step');
            $flags[$field] = in_array($value, ['step', 'marquee', 'sequential'], true) ? $value : 'step';
        } elseif ($field === 'carousel_speed') {
            $flags[$field] = carouselSpeed($_POST['value'] ?? $flags[$field]);
        } else {
            $flags[$field] = !$flags[$field];
        }
    }
    $saved = writeEntries(readEntries(), $flags);
    if ($field === 'carousel_speed' && strpos((string) ($_SERVER['HTTP_ACCEPT'] ?? ''), 'application/json') !== false) {
        http_response_code($saved ? 200 : 500);
        header('Content-Type: application/json; charset=utf-8');
        header('Cache-Control: no-store');
        echo json_encode(['ok' => $saved, 'carousel_speed' => $flags['carousel_speed']]);
        exit;
    }
    if (!$saved) { header('Location: ?action=admin&error=save'); exit; }
    redirectToPanel();
}

if ($method === 'GET' && $action === 'export' && isAuthenticated()) {
    $exportFilters = adminListFilters();
    $exportEntries = sortFilteredEntries(
        filterEntries(readEntries(), $exportFilters['from'], $exportFilters['to'], $exportFilters['q']),
        $exportFilters['sort']
    );
    header('Content-Type: text/csv; charset=utf-8');
    header('Content-Disposition: attachment; filename="seal-supporters-' . date('Ymd-His') . '.csv"');
    header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
    $handle = fopen('php://output', 'w');
    if ($handle !== false) {
        // BOM：让 Excel 直接按 UTF-8 打开中文。
        fwrite($handle, "\xEF\xBB\xBF");
        $csvEscape = PHP_VERSION_ID >= 70400 ? '' : chr(92);
        fputcsv($handle, ['时间', '昵称', '金额', '隐藏金额', '昵称打码'], ',', '"', $csvEscape);
        foreach ($exportEntries as $entry) {
            // 与 App/后台列表一致：旧匿名值「匿名支持者」在导出时也统一为「匿名」。
            $exportName = (string) $entry['name'];
            if ($exportName === '匿名支持者') { $exportName = '匿名'; }
            fputcsv($handle, [
                (string) $entry['date'],
                $exportName,
                isset($entry['amount']) ? number_format((float) $entry['amount'], 2, '.', '') : '',
                empty($entry['hide_amount']) ? '' : '是',
                empty($entry['mask_name']) ? '' : '是',
            ], ',', '"', $csvEscape);
        }
        fclose($handle);
    }
    exit;
}

if ($method === 'GET' && ($action === 'admin' || $action === 'login')) {
    header("Content-Security-Policy: frame-ancestors 'self'");
    header('X-Frame-Options: SAMEORIGIN');
    header('Cache-Control: no-store');
    if (!isConfigured()) {
        header('Content-Type: text/html; charset=utf-8');
        $error = isset($_GET['error']) ? '<p class="err">口令至少 8 位，且两次输入要一致。</p>' : '';
        echo <<<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Seal 支持者名单 · 初始化</title>
<style>
:root{color-scheme:light dark;--bg:#f2f2f7;--surface:#fff;--surface-2:#f2f2f7;--text:#1c1c1e;--muted:#8e8e93;--line:rgba(60,60,67,.13);--brand:#0fdc78;--brand-ink:#04432a;--danger:#e8463a}
@media (prefers-color-scheme:dark){:root{--bg:#000;--surface:#1c1c1e;--surface-2:#2c2c2e;--text:#f2f2f7;--muted:#8e8e93;--line:rgba(255,255,255,.1);--brand:#32f08c;--brand-ink:#04321f;--danger:#ff6b5e}}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;min-height:100dvh;display:flex;align-items:center;justify-content:center;padding:calc(20px + env(safe-area-inset-top)) 20px calc(20px + env(safe-area-inset-bottom));background:var(--bg);color:var(--text);font:15px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}
.card{background:var(--surface);border:1px solid var(--line);border-radius:14px;padding:24px;width:min(92vw,360px);box-shadow:0 8px 30px rgba(0,0,0,.06)}
.brand{display:flex;align-items:center;gap:10px;margin-bottom:14px}
.logo{width:30px;height:30px;border-radius:9px;background:var(--brand);color:var(--brand-ink);display:flex;align-items:center;justify-content:center;font-weight:800;font-size:14px}
h1{font-size:17px;margin:0 0 6px}
p.tip{font-size:13px;color:var(--muted);margin:0 0 16px}
input{width:100%;padding:12px 14px;border:0;border-radius:10px;font-size:16px;margin-bottom:10px;background:var(--surface-2);color:var(--text)}
button{width:100%;padding:11px;border:0;border-radius:10px;background:var(--brand);color:var(--brand-ink);font-weight:700;font-size:15px;cursor:pointer}
.err{color:var(--danger);font-size:13px;margin:0 0 12px}
</style></head>
<body><form class="card" method="post" action="?action=setup">
<div class="brand"><div class="logo">S</div><h1>设置管理口令</h1></div>
<p class="tip">首次使用：给这个面板设一个口令，之后用它登录。</p>
{$error}
<input type="password" name="password" placeholder="新口令（至少 8 位）" autocomplete="new-password" autofocus>
<input type="password" name="confirm" placeholder="再输一次">
<button type="submit">创建并进入</button>
</form></body></html>
HTML;
        exit;
    }
    if (!isAuthenticated()) {
        header('Content-Type: text/html; charset=utf-8');
        $error = isset($_GET['error']) ? '<p class="err">口令不正确。</p>' : '';
        echo <<<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Seal 支持者名单 · 登录</title>
<style>
:root{color-scheme:light dark;--bg:#f2f2f7;--surface:#fff;--surface-2:#f2f2f7;--text:#1c1c1e;--muted:#8e8e93;--line:rgba(60,60,67,.13);--brand:#0fdc78;--brand-ink:#04432a;--danger:#e8463a}
@media (prefers-color-scheme:dark){:root{--bg:#000;--surface:#1c1c1e;--surface-2:#2c2c2e;--text:#f2f2f7;--muted:#8e8e93;--line:rgba(255,255,255,.1);--brand:#32f08c;--brand-ink:#04321f;--danger:#ff6b5e}}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;min-height:100dvh;display:flex;align-items:center;justify-content:center;padding:calc(20px + env(safe-area-inset-top)) 20px calc(20px + env(safe-area-inset-bottom));background:var(--bg);color:var(--text);font:15px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}
.card{background:var(--surface);border:1px solid var(--line);border-radius:14px;padding:24px;width:min(92vw,340px);box-shadow:0 8px 30px rgba(0,0,0,.06)}
.brand{display:flex;align-items:center;gap:10px;margin-bottom:14px}
.logo{width:30px;height:30px;border-radius:9px;background:var(--brand);color:var(--brand-ink);display:flex;align-items:center;justify-content:center;font-weight:800;font-size:14px}
h1{font-size:17px;margin:0}
input{width:100%;padding:12px 14px;border:0;border-radius:10px;font-size:16px;margin-bottom:10px;background:var(--surface-2);color:var(--text)}
button{width:100%;padding:11px;border:0;border-radius:10px;background:var(--brand);color:var(--brand-ink);font-weight:700;font-size:15px;cursor:pointer}
.err{color:var(--danger);font-size:13px;margin:0 0 12px}
</style></head>
<body><form class="card" method="post" action="?action=login">
<div class="brand"><div class="logo">S</div><h1>支持者名单</h1></div>
{$error}
<input type="password" name="password" placeholder="管理口令" autocomplete="current-password" autofocus>
<button type="submit">登录</button>
</form></body></html>
HTML;
        exit;
    }

    $entries = sortEntries(readEntries());
    $flags = readFlags();
    $token = csrfToken();
    $notice = '';
    $errorCode = (string) ($_GET['error'] ?? '');
    if ($errorCode === 'entry') {
        $notice = '<div class="notice">保存失败：昵称必填；金额只能是数字（可带小数）。</div>';
    } elseif ($errorCode === 'avatar') {
        $notice = '<div class="notice">头像上传失败：只支持 jpg / png / webp，且不超过 2 MB。</div>';
    } elseif ($errorCode === 'qq') {
        $notice = '<div class="notice">QQ 号格式不正确：请输入 5–12 位数字。</div>';
    } elseif ($errorCode === 'save') {
        $notice = '<div class="notice">记录保存失败，请检查站点写入权限。</div>';
    } elseif ($errorCode === 'qq-avatar') {
        $notice = '<div class="notice">QQ 头像获取或保存失败，请重试或手动上传头像。</div>';
    } elseif ($errorCode !== '') {
        $notice = '<div class="notice">操作未完成，请重试。</div>';
    }

    // —— 订单记录：日期筛选 / 昵称搜索 / 排序 / 分页 ——
    $filters = adminListFilters();
    $filteredEntries = sortFilteredEntries(
        filterEntries($entries, $filters['from'], $filters['to'], $filters['q']),
        $filters['sort']
    );
    $currentSort = htmlspecialchars($filters['sort'], ENT_QUOTES, 'UTF-8');
    $filteredCount = count($filteredEntries);
    $filteredAmount = totalAmount($filteredEntries);
    $perPage = 5;
    $pageCount = max(1, (int) ceil($filteredCount / $perPage));
    $currentPage = min(max(1, (int) ($_GET['page'] ?? 1)), $pageCount);
    $pageEntries = array_slice($filteredEntries, ($currentPage - 1) * $perPage, $perPage);

    // 保留当前筛选条件的链接构造器，供快捷范围、翻页、导出复用。
    $listQuery = static function (array $overrides = []) use ($filters): string {
        $params = ['action' => 'admin'];
        foreach (['from' => $filters['from'], 'to' => $filters['to'], 'q' => $filters['q']] as $key => $value) {
            if ($value !== '') {
                $params[$key] = $value;
            }
        }
        if ($filters['sort'] !== 'time_desc') {
            $params['sort'] = $filters['sort'];
        }
        foreach ($overrides as $key => $value) {
            if ($value === null || $value === '') {
                unset($params[$key]);
            } else {
                $params[$key] = $value;
            }
        }
        return '?' . http_build_query($params);
    };

    $quickRanges = [
        '今天' => [date('Y-m-d'), date('Y-m-d')],
        '近 7 天' => [date('Y-m-d', strtotime('-6 days')), date('Y-m-d')],
        '本月' => [date('Y-m-01'), date('Y-m-d')],
        '上月' => [date('Y-m-01', strtotime('first day of last month')), date('Y-m-t', strtotime('last day of last month'))],
    ];
    $quickHTML = '';
    foreach ($quickRanges as $label => $range) {
        $active = $filters['from'] === $range[0] && $filters['to'] === $range[1];
        $quickHTML .= '<a class="chip' . ($active ? ' active' : '') . '" href="'
            . htmlspecialchars($listQuery(['from' => $range[0], 'to' => $range[1]]), ENT_QUOTES, 'UTF-8') . '">'
            . $label . '</a>';
    }

    $sortMenuHTML = '';
    foreach (['time_desc' => '时间：最新在前', 'time_asc' => '时间：最早在前', 'amount_desc' => '金额：从高到低'] as $value => $label) {
        $sortURL = htmlspecialchars($listQuery(['sort' => $value === 'time_desc' ? '' : $value]), ENT_QUOTES, 'UTF-8');
        $sortMenuHTML .= '<a href="' . $sortURL . '"' . ($filters['sort'] === $value ? ' class="active"' : '') . '>' . $label . '</a>';
    }

    $filteredAmountText = number_format($filteredAmount, 2);
    $fromValue = htmlspecialchars($filters['from'], ENT_QUOTES, 'UTF-8');
    $toValue = htmlspecialchars($filters['to'], ENT_QUOTES, 'UTF-8');
    $queryValue = htmlspecialchars($filters['q'], ENT_QUOTES, 'UTF-8');
    $exportURL = htmlspecialchars($listQuery(['action' => 'export']), ENT_QUOTES, 'UTF-8');
    $resetURL = '?action=admin';
    $hasFilter = $filters['from'] !== '' || $filters['to'] !== '' || $filters['q'] !== '';

    $pagerHTML = '';
    if ($pageCount > 1) {
        $previousLink = $currentPage > 1
            ? '<a class="pager-btn" href="' . htmlspecialchars($listQuery(['page' => $currentPage - 1]), ENT_QUOTES, 'UTF-8') . '">‹</a>'
            : '<span class="pager-btn disabled">‹</span>';
        $nextLink = $currentPage < $pageCount
            ? '<a class="pager-btn" href="' . htmlspecialchars($listQuery(['page' => $currentPage + 1]), ENT_QUOTES, 'UTF-8') . '">›</a>'
            : '<span class="pager-btn disabled">›</span>';
        $pagerHTML = '<div class="pager">' . $previousLink . '<span class="pager-label">' . $currentPage . ' / ' . $pageCount . '</span>' . $nextLink . '</div>';
    }

    $rows = '';
    foreach ($pageEntries as $entry) {
        // 与 App 端展示对齐：匿名记录统一显示为「匿名」。
        $rawEntryName = (string) $entry['name'];
        $isAnonymousRecord = !empty($entry['anonymous'])
            || !empty($entry['anonymous_avatar'])
            || ($rawEntryName === '匿名支持者' && !isset($entry['avatar']));
        $displayName = $rawEntryName === '匿名支持者' ? '匿名' : $rawEntryName;
        $name = htmlspecialchars($displayName, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
        $entryId = htmlspecialchars((string) $entry['id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
        $createdAt = htmlspecialchars(compactDateLabel((string) $entry['date']), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
        $amount = isset($entry['amount']) ? '¥' . number_format((float) $entry['amount'], 2) : '—';
        $initialRaw = function_exists('mb_substr')
            ? mb_substr($displayName, 0, 1)
            : substr($displayName, 0, 1);
        $initial = htmlspecialchars($initialRaw, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
        $avatarHTML = '<span class="av">' . $initial . '</span>';
        if ($isAnonymousRecord) {
            // 匿名头像：与 App 相同的 6 组低饱和色 × 2 档模糊。
            $variant = isset($entry['avatar_variant'])
                ? (int) $entry['avatar_variant']
                : abs((int) crc32((string) $entry['id'])) % 12;
            $variant = max(0, min(11, $variant));
            $avatarHTML = '<span class="av anon-av" data-family="' . intdiv($variant, 2)
                . '" data-tier="' . ($variant % 2) . '" aria-hidden="true"><span class="anon-blob"></span></span>';
        } elseif (($entryAvatar = entryAvatarURL($entry)) !== null) {
            $avatarURL = htmlspecialchars($entryAvatar, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
            // 头像加载失败（文件缺失/网络问题）时移除 img，露出下面的首字母，避免破图。
            $avatarHTML = '<span class="av">' . $initial
                . '<img src="' . $avatarURL . '" alt="" loading="lazy" onerror="this.remove()"></span>';
        }
        $rows .= '<div class="item">'
            . $avatarHTML
            . '<span class="item-main">'
            . '<span class="item-title">' . $name . '</span>'
            . '<span class="item-date">' . $createdAt . '</span>'
            . '<span class="item-amount">' . $amount . '</span></span>'
            . '<span class="item-ops">'
            . '<a class="op" href="' . htmlspecialchars($listQuery(['append' => $entry['id'], 'page' => $currentPage]), ENT_QUOTES, 'UTF-8') . '">追加</a>'
            . '<a class="op" href="' . htmlspecialchars($listQuery(['edit' => $entry['id'], 'page' => $currentPage]), ENT_QUOTES, 'UTF-8') . '">编辑</a>'
            . '<form method="post" action="?action=delete" onsubmit="return confirm(\'删除这条记录？此操作不可撤销。\')">'
            . '<input type="hidden" name="csrf" value="' . $token . '">'
            . '<input type="hidden" name="id" value="' . $entryId . '">'
            . '<button class="op del" type="submit">删除</button></form>'
            . '</span></div>';
    }
    if ($rows === '') {
        $rows = '<div class="empty">' . ($hasFilter ? '当前筛选条件下没有记录' : '还没有记录') . '</div>';
    }

    $editing = null;
    $editId = normalizeId($_GET['edit'] ?? null);
    if ($editId !== null) {
        foreach ($entries as $entry) {
            if ($entry['id'] === $editId) {
                $editing = $entry;
                break;
            }
        }
    }
    // 匿名记录的公开名是「匿名」：编辑抽屉回填空值而不是「匿名」，
    // 避免用户只改头像没动昵称时，把「匿名」当昵称存回去又落回匿名。
    $formName = ($editing === null || !empty($editing['anonymous']))
        ? ''
        : htmlspecialchars((string) $editing['name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
    $formAmount = ($editing !== null && isset($editing['amount']))
        ? number_format((float) $editing['amount'], 2, '.', '')
        : '';
    $formTime = $editing === null
        ? date('Y-m-d\TH:i:s')
        : date('Y-m-d\TH:i:s', (int) strtotime((string) $editing['created_at']));
    $formQQ = htmlspecialchars((string) ($editing['qq_number'] ?? ''), ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
    $formAvatar = htmlspecialchars($editing === null ? '' : (entryAvatarURL($editing) ?? ''),
        ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
    $formAvatarHidden = $formAvatar === '' ? ' hidden' : '';
    $formAvatarStatus = $formQQ !== '' ? '已绑定 QQ · 自动更新'
        : ($formAvatar === '' ? '输入 QQ 号自动跟随头像，或上传固定头像' : '当前为固定头像');
    $formHiddenId = $editing === null
        ? ''
        : '<input type="hidden" name="id" value="' . htmlspecialchars((string) $editing['id'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8') . '">';
    $formRemove = ($editing !== null && (isset($editing['avatar']) || isset($editing['qq_number'])))
        ? '<div class="field"><span class="label">现有头像</span><label class="check"><input type="checkbox" name="remove_avatar" value="1"> 清除</label></div>'
        : '';
    $amountChecked = ($editing !== null && ($editing['hide_amount'] ?? false) === true) ? ' checked' : '';
    $maskValue = 'follow';
    if ($editing !== null && array_key_exists('mask_name', $editing)) {
        $maskValue = $editing['mask_name'] === true ? 'on' : 'off';
    }
    $maskFollowSelected = $maskValue === 'follow' ? ' selected' : '';
    $maskOnSelected = $maskValue === 'on' ? ' selected' : '';
    $maskOffSelected = $maskValue === 'off' ? ' selected' : '';
    $count = count($entries);
    $total = number_format(totalAmount($entries), 2);
    // App 内不再显示日期，后台对应开关一并移除；保留的开关与 App 实际展示一致。
    $amountOn = $flags['show_amount'] ? ' on' : '';
    $maskOn = $flags['mask_names'] ? ' on' : '';
    $amountAria = $flags['show_amount'] ? 'true' : 'false';
    $maskAria = $flags['mask_names'] ? 'true' : 'false';
    // 轮播方式：步进（默认）/ 连续跑马灯 / 上下排交替逐格。
    $currentSpeed = (int) round($flags['carousel_speed'] * 100);
    $carouselSpeedValue = number_format($currentSpeed / 100, 2, '.', '');
    $carouselStepSelected = ($flags['carousel_style'] ?? 'step') === 'step' ? ' selected' : '';
    $carouselMarqueeSelected = ($flags['carousel_style'] ?? 'step') === 'marquee' ? ' selected' : '';
    $carouselSequentialSelected = ($flags['carousel_style'] ?? 'step') === 'sequential' ? ' selected' : '';
    $anonymousOn = $editing !== null && !empty($editing['anonymous']);
    $anonymousAvatarOn = $anonymousOn
        || ($editing !== null && !empty($editing['anonymous_avatar']));
    $anonToggleClass = $anonymousOn ? ' on' : '';
    $anonAvatarToggleClass = $anonymousAvatarOn ? ' on' : '';
    $anonPressed = $anonymousOn ? 'true' : 'false';
    $anonAvatarPressed = $anonymousAvatarOn ? 'true' : 'false';
    $anonHiddenValue = $anonymousOn ? '1' : '';
    $anonAvatarHiddenValue = $anonymousAvatarOn ? '1' : '';
    $anonIdentityHidden = $anonymousOn ? ' hidden' : '';
    $anonAvatarFieldsHidden = $anonymousAvatarOn ? ' hidden' : '';
    $anonymousVariantHidden = ($anonymousAvatarOn && $editing !== null && isset($editing['avatar_variant']))
        ? '<input type="hidden" name="avatar_variant" value="' . (int) $editing['avatar_variant'] . '">'
        : '';

    // 编辑字段块在「新增抽屉」和「编辑抽屉」两种形态里复用。
    // 「匿名支持者」隐藏昵称与头像；「匿名头像」只隐藏头像，保留昵称。
    $editorFields = '<input type="hidden" name="csrf" value="' . $token . '">'
        . $formHiddenId
        . '<div class="field"><span class="label">展示身份</span>'
        . '<button class="anon-toggle' . $anonToggleClass . '" type="button" data-anon-toggle aria-pressed="' . $anonPressed . '">匿名支持者</button>'
        . '</div>'
        . '<input type="hidden" name="anonymous" value="' . $anonHiddenValue . '" data-anon-input>'
        . '<div class="field"><span class="label">头像</span>'
        . '<button class="anon-toggle' . $anonAvatarToggleClass . '" type="button" data-anon-avatar-toggle aria-pressed="' . $anonAvatarPressed . '">匿名头像</button>'
        . '</div>'
        . '<div class="field qq-lookup-field"' . $anonAvatarFieldsHidden . ' data-avatar-fields>'
        . '<label for="f-qq">QQ 号</label><input id="f-qq" name="qq_number" inputmode="numeric" autocomplete="off" maxlength="12" placeholder="输入 QQ 号" value="' . $formQQ . '">'
        . '<button class="btn small" type="button" data-qq-lookup>获取头像</button>'
        . '</div>'
        . '<div class="field qq-preview-field"' . $anonAvatarFieldsHidden . ' data-avatar-fields>'
        . '<span class="label">头像预览</span><span class="qq-preview"><img data-qq-preview src="' . $formAvatar . '" alt=""' . $formAvatarHidden . '><span data-qq-status role="status">' . $formAvatarStatus . '</span></span>'
        . '</div>'
        . '<div class="field"' . $anonAvatarFieldsHidden . ' data-avatar-fields><span class="label">上传头像</span><span class="avatar-picker">'
        . '<label class="file-picker">'
        . '<input id="f-file" type="file" name="avatar_file" accept="image/jpeg,image/png,image/webp" aria-label="选择头像图片">'
        . '<span class="file-picker-text">选择头像</span>'
        . '</label>'
        . '</span>'
        . '</div>'
        . '<input type="hidden" name="anonymous_avatar" value="' . $anonAvatarHiddenValue . '" data-anon-avatar-input>'
        . $anonymousVariantHidden
        . '<div class="avatar-actions"' . $anonAvatarFieldsHidden . ' data-avatar-fields>' . $formRemove . '</div>'
        . '<div class="identity-fields"' . $anonIdentityHidden . ' data-identity-fields>'
        . '<div class="field"><label for="f-name">昵称</label><input id="f-name" name="name" placeholder="必填" maxlength="40" required value="' . $formName . '"></div>'
        . '<div class="field"><label for="f-mask">昵称显示</label><select id="f-mask" name="mask_name" style="text-align:left">'
        . '<option value=""' . $maskFollowSelected . '>跟随全局</option>'
        . '<option value="1"' . $maskOnSelected . '>强制打码</option>'
        . '<option value="0"' . $maskOffSelected . '>完整显示</option>'
        . '</select></div>'
        . '</div>'
        . '<div class="field"><label for="f-amount">金额</label><input id="f-amount" name="amount" placeholder="0.00" inputmode="decimal" value="' . $formAmount . '"></div>'
        . '<div class="field"><label for="f-time">时间</label><input id="f-time" name="created_at" type="datetime-local" step="1" value="' . $formTime . '"></div>'
        . '<div class="field"><span class="label">隐藏金额</span><input class="switch" type="checkbox" name="hide_amount" value="1"' . $amountChecked . '></div>';

    if ($editing === null) {
        $editorHTML = '<dialog id="add-sheet" class="sheet" onclick="if(event.target===this)this.close()">'
            . '<form class="sheet-inner" method="post" action="?action=add" enctype="multipart/form-data">'
            . '<div class="sheet-head"><h2>新增记录</h2>'
            . '<button class="sheet-cancel" type="button" onclick="document.getElementById(\'add-sheet\').close()">取消</button></div>'
            . '<div class="group form-group">' . $editorFields . '</div>'
            . '<div class="sheet-actions"><button class="btn" type="submit">添加</button></div>'
            . '</form></dialog>';
        $addButton = '<button class="link-btn" type="button" onclick="sealOpenSheet(document.getElementById(\'add-sheet\'))">新增</button>';
    } else {
        $editorHTML = '<dialog id="edit-sheet" class="sheet" onclick="if(event.target===this)sealCloseEditor(this)">'
            . '<form class="sheet-inner" method="post" action="?action=update" enctype="multipart/form-data">'
            . '<div class="sheet-head"><h2>编辑记录</h2>'
            . '<button class="sheet-cancel" type="button" onclick="sealCloseEditor(this.closest(\'dialog\'))">取消</button></div>'
            . '<div class="group form-group">' . $editorFields . '</div>'
            . '<div class="sheet-actions">'
            . '<button class="btn" type="submit">保存修改</button>'
            . '<button class="danger-btn" type="submit" formaction="?action=delete" formnovalidate onclick="return confirm(\'删除这条记录？此操作不可撤销。\')">删除这条记录</button>'
            . '</div>'
            . '</form>'
            . '</dialog>';
        $addButton = '';
    }
    $contributionHTML = '';
    $appendId = normalizeId($_GET['append'] ?? null);
    foreach ($entries as $entry) {
        if ($appendId !== $entry['id']) { continue; }
        $appendName = htmlspecialchars($entry['name'], ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
        $appendTotal = number_format((float) ($entry['amount'] ?? 0), 2);
        $beijing = new DateTimeZone('Asia/Shanghai');
        $appendTime = (new DateTimeImmutable('now', $beijing))->format('Y-m-d\TH:i:s');
        $returnURL = htmlspecialchars($listQuery(['page' => $currentPage]), ENT_QUOTES, 'UTF-8');
        $paymentId = newEntryId();
        $history = $entry['contributions'] ?? [];
        usort($history, static function (array $a, array $b): int {
            return strtotime($b['received_at']) <=> strtotime($a['received_at']);
        });
        $historyHTML = '';
        foreach ($history as $payment) {
            $received = (new DateTimeImmutable($payment['received_at']))->setTimezone($beijing)->format('Y-m-d H:i:s');
            $amount = number_format($payment['cents'] / 100, 2);
            $historyHTML .= '<div class="field"><span>' . $received . '</span><span>+¥' . $amount . '</span>'
                . '<form class="contribution-remove" method="post" action="?action=remove-contribution" '
                . "onsubmit=\"return confirm('移除这笔追加赞赏？累计金额会扣回这笔。')\">"
                . '<input type="hidden" name="csrf" value="' . $token . '">'
                . '<input type="hidden" name="id" value="' . $appendId . '">'
                . '<input type="hidden" name="remove_payment_id" value="' . $payment['id'] . '">'
                . '<button class="op del" type="submit" aria-label="移除 ' . $received . ' 的 ¥' . $amount . '">移除</button>'
                . '</form></div>';
        }
        $historyCount = count($history);
        if ($historyHTML === '') {
            $historyHTML = '<div class="field">暂无追加明细</div>';
        }
        $appendErrors = [
            'contribution' => '请输入大于 0 的金额（最多两位小数）和有效的到账时间。',
            'contribution-limit' => '累计金额不能超过 ¥1,000,000。',
            'contribution-missing' => '这笔追加已不存在，累计金额没有变动。',
            'contribution-total' => '当前累计金额小于这笔追加。请先核对原记录金额。',
            'save' => '保存失败，请重试。',
        ];
        $appendFeedback = $appendErrors[$errorCode] ?? (isset($_GET['removed']) ? '已移除这笔追加，并更新累计金额。'
            : (isset($_GET['added']) ? '已追加到原记录。' : ''));
        $feedbackHTML = $appendFeedback === '' ? '' : '<p class="footnote" role="status">' . $appendFeedback . '</p>';
        $contributionHTML = <<<DIALOG
<dialog id="contribution-sheet" class="sheet">
  <div class="sheet-inner">
    <div class="sheet-head"><h2>追加赞赏</h2><a class="sheet-cancel" href="{$returnURL}">完成</a></div>
    <form method="post" action="?action=append-contribution">
    <input type="hidden" name="csrf" value="{$token}">
    <input type="hidden" name="id" value="{$appendId}">
    <input type="hidden" name="payment_id" value="{$paymentId}">
    <div class="group form-group">
      <div class="field"><span>{$appendName}</span><span>累计 ¥{$appendTotal}</span></div>
      <div class="field"><label for="additional-amount">本次金额</label><input id="additional-amount" name="additional_amount" inputmode="decimal" required placeholder="0.00"></div>
      <div class="field"><label for="received-at">到账时间</label><input id="received-at" name="received_at" type="datetime-local" step="1" value="{$appendTime}" required></div>
    </div>
    <div class="sheet-actions"><button class="btn" type="submit">确认追加</button></div>
    </form>
    {$feedbackHTML}
    <p class="footnote">追加明细（{$historyCount} 笔）</p>
    <div class="group contribution-history">{$historyHTML}</div>
  </div>
</dialog>
DIALOG;
        break;
    }
    // 不再服务端强制展开（否则每次筛选提交后重载都会重新张开，看起来「收不起来」）；
    // 筛选生效时给胶囊加高亮，收起后也能看出日期筛选还在。
    $chipActive = ($filters['from'] !== '' || $filters['to'] !== '') ? ' active' : '';

    // 仪表盘统计：今日新增。
    $today = date('Y-m-d');
    $todayCount = 0;
    foreach ($entries as $entry) {
        if (substr((string) $entry['date'], 0, 10) === $today) {
            $todayCount++;
        }
    }
    // 管理页禁止缓存，避免改动后浏览器还拿旧页面。
    header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
    echo <<<HTML
<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Seal 支持者名单 · 管理</title>
<style>
:root{color-scheme:light dark;--bg:#f2f2f7;--surface:#fff;--surface-2:#f2f2f7;--text:#1c1c1e;--muted:#8e8e93;--line:rgba(60,60,67,.13);--brand:#0fdc78;--brand-ink:#04432a;--danger:#e8463a;--notice-bg:#fff4e5;--notice-line:#f0b429;--notice-text:#8a5a00}
@media (prefers-color-scheme:dark){:root{--bg:#000;--surface:#1c1c1e;--surface-2:#2c2c2e;--text:#f2f2f7;--muted:#8e8e93;--line:rgba(255,255,255,.1);--brand:#32f08c;--brand-ink:#04321f;--danger:#ff6b5e;--notice-bg:#2a2213;--notice-line:#7a5a12;--notice-text:#f4c76a}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);font:15px/1.5 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;-webkit-font-smoothing:antialiased}
html,body{max-width:100%;overflow-x:hidden}
.wrap{max-width:640px;margin:0 auto;padding:28px 16px 64px}
.page-head{display:flex;align-items:flex-start;justify-content:space-between;gap:12px;margin:0 4px 20px}
.page-head h1{font-size:28px;line-height:1.15;letter-spacing:-.4px;margin:0}
.page-head .sub{font-size:13px;color:var(--muted);margin-top:4px}
.logout{background:var(--brand);border:0;color:var(--brand-ink);border-radius:999px;padding:7px 14px;font-size:13px;font-weight:600;cursor:pointer}
.metrics{display:flex;background:var(--surface);border-radius:14px;padding:12px 0;margin-bottom:18px}
.metric{flex:1;text-align:center;position:relative}
.metric+.metric::before{content:"";position:absolute;left:0;top:8px;bottom:8px;width:1px;background:var(--line)}
.metric-v{display:block;font-size:20px;font-weight:700;font-variant-numeric:tabular-nums;letter-spacing:-.3px}
.metric-k{display:block;font-size:11px;color:var(--muted);margin-top:2px}
.section{margin-bottom:18px}
.section-head{display:flex;align-items:center;justify-content:space-between;gap:10px;margin:0 4px 8px}
.section-head h2{font-size:13px;font-weight:600;color:var(--muted);margin:0}
.link-btn{display:inline-flex;align-items:center;justify-content:center;height:32px;box-sizing:border-box;background:var(--brand);border:0;padding:0 12px;font-size:13px;font-family:inherit;line-height:1;color:var(--brand-ink);border-radius:999px;text-decoration:none;font-weight:600;white-space:nowrap;cursor:pointer}
.group{background:var(--surface);border-radius:14px;overflow:hidden}
.field{display:flex;align-items:center;gap:12px;padding:12px 16px;border-top:1px solid var(--line)}
.group>.field:first-child,.field:first-of-type{border-top:0}
.field>label:not(.check),.field .label{flex:0 0 76px;font-size:14px;color:var(--muted)}
.field input:not([type=checkbox]),.field select{flex:1;min-width:0;max-width:100%;border:0;background:transparent;padding:0;font-size:15px;color:var(--text);width:auto}
.field input::placeholder{color:var(--muted)}
.field input[type=file]{font-size:13px;color:var(--muted)}
.field select{appearance:none;-webkit-appearance:none;text-align:right;padding-right:22px;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='12' height='8' viewBox='0 0 12 8'%3E%3Cpath d='M1 1.5 6 6.5 11 1.5' fill='none' stroke='%238e8e93' stroke-width='1.6' stroke-linecap='round' stroke-linejoin='round'/%3E%3C/svg%3E");background-repeat:no-repeat;background-position:right center;background-size:12px}
/* Native picker menus can use a light surface even when the panel is in dark mode. */
.field select,.field select option{color-scheme:light;color:#1c1c1e;background-color:#fff}
.field select{padding-inline-start:6px;border-radius:6px}
.speed-stepper{display:inline-flex;align-items:center;gap:8px;background:var(--surface-2);color:var(--text);border-radius:10px}
.speed-stepper button{width:44px;height:44px;border:0;background:transparent;color:var(--text);font-size:20px;cursor:pointer;touch-action:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none}
.speed-stepper button:disabled{opacity:.35;cursor:default}
.speed-stepper output{min-width:4em;text-align:center;font-variant-numeric:tabular-nums}
.speed-status{color:var(--danger);font-size:12px;padding:0 12px 8px}



.form-group input[type=date],.form-group input[type=datetime-local]{width:100%;text-align:left}
/* iOS Safari 的值文本由内部伪元素渲染，默认居中，需要单独压成左对齐。 */
.form-group input[type=date]::-webkit-date-and-time-value,
.form-group input[type=datetime-local]::-webkit-date-and-time-value{text-align:left}
.form-group input[type=date]::-webkit-datetime-edit,
.form-group input[type=datetime-local]::-webkit-datetime-edit{text-align:left}
.field-actions{display:flex;gap:10px;padding:14px 16px;border-top:1px solid var(--line)}
.field-actions .btn{flex:1}
.check{display:inline-flex;align-items:center;gap:6px;font-size:14px;color:var(--text);cursor:pointer}
.check input{width:auto;flex:none}
.switch{appearance:none;-webkit-appearance:none;flex:0 0 auto;width:50px;height:30px;border-radius:15px;background:var(--surface-2);border:1px solid var(--line);position:relative;cursor:pointer;transition:background .2s;margin:0;padding:0}
.switch::after{content:"";position:absolute;top:2px;left:2px;width:24px;height:24px;border-radius:50%;background:#fff;box-shadow:0 1px 3px rgba(0,0,0,.25);transition:transform .2s}
.switch:checked{background:var(--brand);border-color:var(--brand)}
.switch:checked::after{transform:translateX(20px)}
.anon-toggle,.file-picker-text{min-width:98px;box-sizing:border-box;text-align:center;justify-content:center;line-height:1.2}
.anon-toggle{appearance:none;-webkit-appearance:none;border:0;border-radius:999px;padding:8px 14px;font-size:14px;font-weight:600;background:var(--surface-2);color:var(--muted);cursor:pointer;transition:background .18s,color .18s}
.anon-toggle.on{background:var(--brand);color:var(--brand-ink)}
.identity-fields[hidden],[data-avatar-fields][hidden]{display:none!important}
.avatar-picker{display:inline-flex;align-items:center}
.qq-lookup-field input[name="qq_number"]{text-align:left}
.qq-preview{display:flex;align-items:center;gap:10px;flex:1;min-width:0;color:var(--muted);font-size:13px}
.qq-preview img{width:38px;height:38px;flex:none;object-fit:cover;border-radius:10px;background:var(--surface-2)}
.qq-preview img[hidden]{display:none}
.qq-lookup-field .btn.small{flex:none}
.file-picker{position:relative;display:inline-flex;align-items:center;flex:0 0 auto;margin-left:0}
.file-picker input{position:absolute;inset:0;width:100%;height:100%;opacity:0;cursor:pointer}
.file-picker-text{display:inline-flex;align-items:center;border-radius:999px;background:var(--surface-2);color:var(--text);font-size:14px;font-weight:500;padding:8px 14px;cursor:pointer;white-space:nowrap}
.switch-btn{appearance:none;-webkit-appearance:none;flex:0 0 auto;width:50px;height:30px;border-radius:15px;background:var(--surface-2);border:1px solid var(--line);position:relative;cursor:pointer;transition:background .2s;padding:0;margin:0}
.switch-btn::after{content:"";position:absolute;top:2px;left:2px;width:24px;height:24px;border-radius:50%;background:#fff;box-shadow:0 1px 3px rgba(0,0,0,.25);transition:transform .2s}
.switch-btn.on{background:var(--brand);border-color:var(--brand)}
.switch-btn.on::after{transform:translateX(20px)}
.btn{border:0;border-radius:12px;background:var(--brand);color:var(--brand-ink);font-size:15px;font-weight:600;padding:12px 20px;cursor:pointer;white-space:nowrap}
.btn.small{padding:9px 14px;font-size:13px;border-radius:10px}
.ghost{background:var(--surface-2);border:1px solid var(--line);color:var(--text);border-radius:12px;padding:12px 18px;font-size:15px;text-decoration:none;display:inline-flex;align-items:center;justify-content:center;cursor:pointer}
.danger-btn{width:100%;margin-top:10px;background:none;border:1px solid var(--line);color:var(--danger);border-radius:12px;padding:11px 16px;font-size:14px;cursor:pointer}
.search{display:flex;align-items:center;gap:8px;background:var(--surface);border-radius:10px;padding:9px 12px;margin-bottom:8px}
.search svg{opacity:.4;flex:none}
.search input{flex:1;min-width:0;border:0;background:transparent;padding:0;font-size:15px;color:var(--text);width:auto}
.filter-group{margin-bottom:10px}
.filter-group .field{padding:11px 16px}
.filter-group .field>label,.filter-group .label{flex:0 0 auto;min-width:64px;font-size:14px;color:var(--text)}
.filter-group input,.filter-group select{flex:1;text-align:right;font-size:15px}
.filter-group .range{display:flex;align-items:center;gap:6px;flex:1;min-width:0}
.filter-group .range input[type=date]{flex:1 1 0;width:0;min-width:0;text-align:center;font-size:13px}
.range-sep{flex:none;color:var(--muted);font-size:12px}
.filter-group input[type=date]::-webkit-calendar-picker-indicator{opacity:.45}
.filter-apply{width:100%;margin-bottom:12px}
.head-actions{display:flex;align-items:center;gap:8px}
.menu{position:relative}
.menu>summary{list-style:none;cursor:pointer}
.menu>summary::-webkit-details-marker{display:none}
.menu-list{position:absolute;right:0;top:calc(100% + 6px);z-index:20;min-width:150px;background:var(--surface);border-radius:12px;box-shadow:0 10px 30px rgba(0,0,0,.18);padding:6px}
.menu-list a{display:block;padding:9px 12px;border-radius:8px;font-size:13px;color:var(--text);text-decoration:none;white-space:nowrap}
.menu-list a.active{background:var(--surface-2);font-weight:600}
.filter-details{position:relative;margin-bottom:10px}
.date-chip{appearance:none;-webkit-appearance:none;display:inline-flex;align-items:center;gap:6px;height:32px;padding:0 12px;border-radius:999px;background:var(--surface);border:1px solid var(--line);font-family:inherit;font-size:13px;line-height:1;color:var(--text);box-sizing:border-box;cursor:pointer}
.date-chip svg{opacity:.55;flex:none}
.date-chip-arrow{display:flex;align-items:center;justify-content:center;width:10px;height:10px;color:var(--muted);flex:none;transition:transform .2s}
.date-chip-arrow svg{display:block;opacity:1}
.filter-details.open .date-chip{background:var(--surface-2)}
.filter-details.open .date-chip-arrow{transform:rotate(180deg)}
.date-chip.active{background:var(--brand);border-color:var(--brand);color:#fff}
.date-chip.active svg{opacity:.9}
.date-chip.active .date-chip-arrow{color:rgba(255,255,255,.85)}
.filter-details.open .date-chip.active{background:var(--brand)}
.filter-details.open .filter-group{position:absolute;left:0;top:calc(100% + 6px);z-index:20;margin:0;width:max-content;max-width:min(420px,calc(100vw - 32px));box-shadow:0 10px 30px rgba(0,0,0,.18)}
.filter-details .filter-group{margin-bottom:0}
.filter-details .filter-group .range input[type=date]{flex:1 1 118px;width:118px;min-width:0}
.filter-details .filter-group[hidden]{display:none}
.sheet{position:fixed;left:0;right:0;top:auto;bottom:0;margin:0 auto;width:100%;max-width:520px;border:0;padding:0;background:transparent;color:var(--text)}
.sheet::backdrop{background:rgba(0,0,0,.35)}
.sheet-inner{background:var(--surface);border-radius:18px 18px 0 0;padding-bottom:calc(12px + env(safe-area-inset-bottom));max-height:86vh;overflow:auto}
.sheet-head{display:flex;align-items:center;justify-content:space-between;padding:16px 16px 4px}
.sheet-head h2{font-size:17px;font-weight:600;margin:0;color:var(--text)}
.sheet-cancel{background:none;border:0;color:var(--muted);font-size:15px;cursor:pointer;padding:4px}
.sheet-inner .group{background:transparent;border-radius:0}
.contribution-history{max-height:32vh;overflow:auto}
.contribution-history .field{flex-wrap:wrap}
.contribution-remove{margin:0}
.sheet-actions{display:flex;flex-direction:column;gap:8px;padding:14px 16px 0}
.sheet-actions .btn{width:100%}
.sheet-actions .danger-btn{margin-top:0}
.chips{display:flex;gap:6px;flex-wrap:wrap;margin-bottom:12px}
.chip{font-size:12px;padding:6px 12px;border-radius:999px;background:var(--surface);color:var(--text);text-decoration:none;border:1px solid var(--line)}
.chip.active{background:var(--brand);border-color:var(--brand);color:var(--brand-ink);font-weight:600}
.list{background:var(--surface);border-radius:14px;overflow:hidden}
.item{display:flex;align-items:center;gap:12px;padding:9px 16px;text-decoration:none;color:inherit;border-top:1px solid var(--line)}
.item:first-child{border-top:0}
.item:active{background:var(--surface-2)}
.av{flex:none;width:30px;height:30px;border-radius:50%;background:var(--surface-2);color:var(--muted);display:flex;align-items:center;justify-content:center;font-weight:600;font-size:12px;object-fit:cover;margin:0;position:relative;overflow:hidden}
.av img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}
.av.anon-av{--av-size:30px;background:var(--anon-base)}
.av.anon-av .anon-blob{position:absolute;inset:-50%;transform:scale(1.02);filter:blur(calc(var(--av-size) * var(--anon-blur,.22)));background:radial-gradient(circle at 32% 26%,var(--anon-light),transparent 60%),radial-gradient(circle at 70% 78%,var(--anon-dark),transparent 62%),linear-gradient(150deg,var(--anon-base),var(--anon-base))}
.av.anon-av[data-tier="0"]{--anon-blur:.22}
.av.anon-av[data-tier="1"]{--anon-blur:.32}
.av.anon-av[data-family="0"]{--anon-light:#E6EDF9;--anon-base:#D5E1F3;--anon-dark:#C3D2EA}
.av.anon-av[data-family="1"]{--anon-light:#F3EDE2;--anon-base:#E9E0D0;--anon-dark:#DCD0BC}
.av.anon-av[data-family="2"]{--anon-light:#E5EFE9;--anon-base:#D5E4DB;--anon-dark:#C3D6CB}
.av.anon-av[data-family="3"]{--anon-light:#EFE8F5;--anon-base:#E2D7EC;--anon-dark:#D2C4E0}
.av.anon-av[data-family="4"]{--anon-light:#F6EAE1;--anon-base:#EBD9CC;--anon-dark:#DEC6B6}
.av.anon-av[data-family="5"]{--anon-light:#EEF0F3;--anon-base:#E0E3E7;--anon-dark:#D0D4D9}
.item-main{flex:1;min-width:0;display:flex;align-items:baseline;gap:6px}
.item-title{flex:0 1 auto;max-width:45%;min-width:0;font-size:15px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.item-date{flex:1 1 0;min-width:0;font-size:12px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-variant-numeric:tabular-nums}
.item-ops{display:flex;align-items:center;gap:6px;flex:none}
.item-ops form{display:inline-flex;margin:0}
.op{font-size:12px;line-height:1;padding:6px 9px;border-radius:8px;border:1px solid var(--line);background:var(--surface-2);color:var(--text);text-decoration:none;cursor:pointer;white-space:nowrap}
.op.del{color:var(--danger)}
.item-amount{flex:none;margin-left:auto;font-size:12px;font-weight:600;font-variant-numeric:tabular-nums;color:var(--brand-ink)}
@media (min-width:560px){
  .item-title{max-width:42%}
  .item-amount{font-size:13px}
}
@media (prefers-color-scheme:dark){.item-amount{color:var(--brand)}}
.chev{color:var(--muted);font-size:18px;line-height:1;opacity:.45}
.empty{padding:32px 16px;text-align:center;color:var(--muted);font-size:14px}
.summary-row{margin:10px 4px 0;font-size:12px;color:var(--muted)}
.pager{display:flex;align-items:center;justify-content:center;gap:14px;margin-top:12px}
.pager-btn{width:32px;height:32px;border-radius:50%;background:var(--surface);border:1px solid var(--line);display:inline-flex;align-items:center;justify-content:center;text-decoration:none;color:var(--text);font-size:16px}
.pager-btn.disabled{opacity:.35;pointer-events:none}
.pager-label{font-size:12px;color:var(--muted);font-variant-numeric:tabular-nums}
.notice{background:var(--notice-bg);border:1px solid var(--notice-line);color:var(--notice-text);border-radius:12px;padding:11px 14px;font-size:13px;margin-bottom:16px}
.footnote{font-size:12px;color:var(--muted);margin:8px 4px 0}
.item-amount{flex:none}
@supports(padding:env(safe-area-inset-bottom)){
  .wrap{padding-top:calc(28px + env(safe-area-inset-top));padding-bottom:calc(64px + env(safe-area-inset-bottom))}
}
@media (max-width:430px){
  .wrap{padding-left:14px;padding-right:14px}
  .page-head h1{font-size:24px}
  /* iOS Safari 会在输入框字号小于 16px 时自动放大页面。 */
  .field input:not([type=checkbox]),.field select,.search input{font-size:16px}
  .filter-group input,.filter-group select{font-size:16px}
  .item{gap:10px;padding:8px 14px}
  .op{padding:5px 8px;font-size:11px}
  .chips{flex-wrap:nowrap;overflow-x:auto;-webkit-overflow-scrolling:touch;padding-bottom:2px}
  .chip{flex:none;padding:8px 14px;font-size:13px}
  .pager-btn{width:36px;height:36px;font-size:18px}
  .link-btn{padding:0 12px}
  .logout{padding:8px 16px}
}
@media (min-width:768px){
  .wrap{max-width:760px;padding-left:28px;padding-right:28px}
  .page-head h1{font-size:32px}
  .op{font-size:13px;padding:7px 12px}
}
</style></head>
<body>
<script>
// 抽屉统一入口：showModal 后用 Web Animations 播一段从底部滑入的动画。
// 用命令式动画而不是 CSS 过渡 —— 不依赖样式计算时机；浏览器不支持时抽屉直接出现在位，不会藏起来。
function sealOpenSheet(el) {
  if (!el || !el.showModal) { return; }
  el.showModal();
  if (el.animate) {
    el.animate(
      [{ transform: 'translateY(100%)' }, { transform: 'translateY(0)' }],
      { duration: 320, easing: 'cubic-bezier(.32,.72,0,1)' }
    );
  }
}
</script>
<div class="wrap">
  <header class="page-head">
    <div>
      <h1>支持者名单</h1>
      <div class="sub">赞赏记录与展示设置</div>
    </div>
    <form method="post" action="?action=logout"><input type="hidden" name="csrf" value="{$token}"><button class="logout" type="submit">退出</button></form>
  </header>

  <div id="admin-notice" role="status" hidden></div>
  <div id="initial-notice">{$notice}</div>

  <div class="metrics">
    <div class="metric"><span class="metric-v">{$count}</span><span class="metric-k">支持人数</span></div>
    <div class="metric"><span class="metric-v">¥{$total}</span><span class="metric-k">累计金额</span></div>
    <div class="metric"><span class="metric-v">+{$todayCount}</span><span class="metric-k">今日新增</span></div>
  </div>

  <div id="supporter-dialogs">{$editorHTML}{$contributionHTML}</div>

  <section id="supporter-list" class="section">
    <div class="section-head">
      <h2>订单记录</h2>
      <div class="head-actions">{$addButton}<details class="menu"><summary class="link-btn">排序</summary><div class="menu-list">{$sortMenuHTML}</div></details><a class="link-btn" href="{$exportURL}">导出</a></div>
    </div>
    <form id="supporter-filters" method="get" action="supporters.php">
      <input type="hidden" name="action" value="admin">
      <input type="hidden" name="sort" value="{$currentSort}">
      <div class="search">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><circle cx="11" cy="11" r="7"></circle><path d="m20 20-3.6-3.6"></path></svg>
        <input name="q" placeholder="搜索昵称" maxlength="40" value="{$queryValue}">
      </div>
      <div class="filter-details">
        <button class="date-chip{$chipActive}" type="button" id="date-toggle" aria-expanded="false"><svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="3" y="5" width="18" height="16" rx="3"></rect><path d="M8 3v4M16 3v4M3 10h18"></path></svg>日期<span class="date-chip-arrow"><svg width="10" height="6" viewBox="0 0 10 6" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M1 1.5 5 5 9 1.5"></path></svg></span></button>
        <div class="group filter-group" id="date-panel" hidden>
          <div class="field"><span class="label">范围</span>
            <span class="range">
              <input type="date" name="from" value="{$fromValue}" aria-label="开始日期" onchange="this.form.requestSubmit()">
              <span class="range-sep">–</span>
              <input type="date" name="to" value="{$toValue}" aria-label="结束日期" onchange="this.form.requestSubmit()">
            </span>
          </div>
        </div>
      </div>
      <div class="chips">{$quickHTML}<a class="chip" href="{$resetURL}">全部</a></div>
      <noscript><button class="btn filter-apply" type="submit">应用筛选</button></noscript>
    </form>
    <div id="supporter-results"><div class="list">{$rows}</div>
    <div class="summary-row">共 {$filteredCount} 条 · 合计 ¥{$filteredAmountText}</div>
    {$pagerHTML}</div>
  </section>

  <section class="section">
    <div class="section-head"><h2>App 展示</h2></div>
    <div class="group">
      <form class="field" method="post" action="?action=toggle">
        <input type="hidden" name="csrf" value="{$token}">
        <input type="hidden" name="field" value="show_amount">
        <span class="label" style="flex:1">显示金额</span>
        <button class="switch-btn{$amountOn}" type="submit" role="switch" aria-checked="{$amountAria}" aria-label="显示金额"></button>
      </form>
      <form class="field" method="post" action="?action=toggle">
        <input type="hidden" name="csrf" value="{$token}">
        <input type="hidden" name="field" value="mask_names">
        <span class="label" style="flex:1">昵称打码</span>
        <button class="switch-btn{$maskOn}" type="submit" role="switch" aria-checked="{$maskAria}" aria-label="昵称打码"></button>
      </form>
      <form class="field" method="post" action="?action=toggle">
        <input type="hidden" name="csrf" value="{$token}">
        <input type="hidden" name="field" value="carousel_style">
        <span class="label" style="flex:1">轮播方式</span>
        <select name="value" onchange="this.form.requestSubmit()" aria-label="轮播方式">
          <option value="step"{$carouselStepSelected}>步进轮播</option>
          <option value="marquee"{$carouselMarqueeSelected}>连续跑马灯</option>
          <option value="sequential"{$carouselSequentialSelected}>顺序轮播（上下排交替）</option>
        </select>
      </form>
      <form id="carousel-speed" class="field" method="post" action="?action=toggle">
        <input type="hidden" name="csrf" value="{$token}">
        <input type="hidden" name="field" value="carousel_speed">
        <span id="carousel-speed-label" class="label" style="flex:1">轮播速度</span>
        <div class="speed-stepper" role="group" aria-labelledby="carousel-speed-label">
          <button type="button" data-speed-change="-5" aria-label="降低轮播速度">−</button>
          <output id="carousel-speed-value" aria-live="polite" data-speed="{$currentSpeed}">{$carouselSpeedValue}×</output>
          <button type="button" data-speed-change="5" aria-label="提高轮播速度">＋</button>
        </div>
      </form>
      <div id="carousel-speed-status" class="speed-status" role="status" hidden></div>
    </div>
    <div class="footnote">速度适用于三种轮播，1× 为默认速度。仅影响 Seal App 内的展示，公开接口始终返回完整数据。</div>
  </section>
</div>
<script>
(function () {
  var speedForm = document.getElementById('carousel-speed');
  if (speedForm) {
    var speedValue = document.getElementById('carousel-speed-value');
    var speedStatus = document.getElementById('carousel-speed-status');
    var decrease = speedForm.querySelector('[data-speed-change="-5"]');
    var increase = speedForm.querySelector('[data-speed-change="5"]');
    var saved = Number(speedValue.dataset.speed);
    var selected = saved;
    var saving = false;
    var saveTimer = null;
    var suppressClick = false;
    var suppressClickTimer = null;

    function renderSpeed() {
      speedValue.textContent = (selected / 100).toFixed(2) + '×';
      decrease.disabled = selected <= 50;
      increase.disabled = selected >= 200;
    }

    function scheduleSave(delay) {
      window.clearTimeout(saveTimer);
      saveTimer = window.setTimeout(function () {
        saveTimer = null;
        saveSpeed();
      }, delay);
    }

    async function saveSpeed() {
      if (saving || selected === saved) return;
      saving = true;
      speedStatus.hidden = true;
      try {
        var pending = selected;
        var form = new FormData(speedForm);
        form.set('value', (pending / 100).toFixed(2));
        var response = await fetch(speedForm.action, {
          method: 'POST', body: form, headers: { Accept: 'application/json' }, keepalive: true
        });
        if (!response.ok) throw new Error('save failed');
        var result = await response.json();
        if (!result.ok || Math.round(result.carousel_speed * 100) !== pending) throw new Error('save failed');
        saved = pending;
      } catch (error) {
        if (selected === pending) {
          selected = saved;
          renderSpeed();
        }
        speedStatus.textContent = '轮播速度保存失败，请重试。';
        speedStatus.hidden = false;
      } finally {
        saving = false;
        if (selected !== saved && speedStatus.hidden) scheduleSave(180);
      }
    }

    function stepSpeed(button) {
      var next = Math.max(50, Math.min(200, selected + Number(button.dataset.speedChange)));
      if (next === selected) return;
      selected = next;
      renderSpeed();
      scheduleSave(450);
    }

    function bindSpeedButton(button) {
      var holdTimer = null;
      var repeatTimer = null;
      var holdStartedAt = 0;
      var didHold = false;

      function clearHold() {
        window.clearTimeout(holdTimer);
        window.clearTimeout(repeatTimer);
        holdTimer = null;
        repeatTimer = null;
      }

      function stopHold(suppressReleaseClick) {
        clearHold();
        if (didHold && suppressReleaseClick) {
          suppressClick = true;
          window.clearTimeout(suppressClickTimer);
          suppressClickTimer = window.setTimeout(function () { suppressClick = false; }, 500);
        }
        didHold = false;
      }

      button.addEventListener('pointerdown', function (event) {
        if (button.disabled || event.button !== 0) return;
        holdStartedAt = Date.now();
        didHold = false;
        clearHold();
        holdTimer = window.setTimeout(function repeatSpeed() {
          didHold = true;
          stepSpeed(button);
          var heldFor = Date.now() - holdStartedAt;
          var nextDelay = heldFor >= 2200 ? 45 : (heldFor >= 1000 ? 75 : 120);
          repeatTimer = window.setTimeout(repeatSpeed, nextDelay);
        }, 380);
      });
      button.addEventListener('pointerup', function () { stopHold(true); });
      button.addEventListener('pointercancel', function () { stopHold(false); });
      button.addEventListener('lostpointercapture', function () { stopHold(false); });
      button.addEventListener('contextmenu', function (event) { event.preventDefault(); });
      button.addEventListener('click', function (event) {
        if (suppressClick) {
          event.preventDefault();
          suppressClick = false;
          window.clearTimeout(suppressClickTimer);
          return;
        }
        stepSpeed(button);
      });
      window.addEventListener('blur', function () { stopHold(false); });
    }

    bindSpeedButton(decrease);
    bindSpeedButton(increase);
    renderSpeed();
  }

  var Y_KEY = 'seal.admin.scrollY';
  var P_KEY = 'seal.admin.scrollPath';
  var path = location.pathname;
  // 编辑页是独立视图，不参与位置记忆；列表页之间的所有跳转（翻页、筛选、提交）都恢复位置。
  var isEdit = /[?&]edit=/.test(location.search);

  if (!isEdit) {
    var savedPath = sessionStorage.getItem(P_KEY);
    var savedY = parseInt(sessionStorage.getItem(Y_KEY) || '0', 10);
    if (savedPath === path && savedY > 0) {
      var restore = function () { window.scrollTo(0, savedY); };
      restore();
      requestAnimationFrame(restore);
      window.addEventListener('load', restore);
      sessionStorage.removeItem(Y_KEY);
      sessionStorage.removeItem(P_KEY);
    }
    var save = function () {
      sessionStorage.setItem(Y_KEY, String(window.scrollY));
      sessionStorage.setItem(P_KEY, path);
    };
    window.addEventListener('pagehide', save);
    window.addEventListener('beforeunload', save);
  }

  // 日期浮层：不依赖 details/summary（iOS Safari 上原生开合不可靠），全部显式控制。
  var filterWrap = document.querySelector('.filter-details');
  var dateToggle = document.getElementById('date-toggle');
  var datePanel = document.getElementById('date-panel');
  function setFilterOpen(open) {
    if (!filterWrap || !datePanel || !dateToggle) { return; }
    filterWrap.classList.toggle('open', open);
    datePanel.hidden = !open;
    dateToggle.setAttribute('aria-expanded', open ? 'true' : 'false');
  }
  if (dateToggle) {
    dateToggle.addEventListener('click', function () {
      setFilterOpen(!filterWrap.classList.contains('open'));
    });
  }
  // 点击面板外部或按 Esc 收起。
  document.addEventListener('click', function (event) {
    if (filterWrap && filterWrap.classList.contains('open') && !filterWrap.contains(event.target)) {
      setFilterOpen(false);
    }
  });
  document.addEventListener('keydown', function (event) {
    if (event.key !== 'Escape') { return; }
    if (filterWrap && filterWrap.classList.contains('open')) { setFilterOpen(false); }
  });
})();
</script>
<script>
function sealBindAvatarForms(root) {
  root.querySelectorAll('form').forEach(function (form) {
    var qqInput = form.querySelector('[name="qq_number"]');
    var lookupButton = form.querySelector('[data-qq-lookup]');
    var status = form.querySelector('[data-qq-status]');
    var preview = form.querySelector('[data-qq-preview]');
    if (!qqInput || !lookupButton || !status || !preview) { return; }

    var fileInput = form.querySelector('[name="avatar_file"]');
    var removeAvatar = form.querySelector('[name="remove_avatar"]');
    var localPreviewURL = null;

    lookupButton.addEventListener('click', async function () {
      var qqNumber = qqInput.value.trim();
      if (!/^\d{5,12}$/.test(qqNumber)) {
        status.textContent = '请输入 5–12 位数字 QQ 号。';
        return;
      }
      lookupButton.disabled = true;
      status.textContent = '正在获取…';
      try {
        var body = new URLSearchParams();
        body.set('qq_number', qqNumber);
        body.set('csrf', (form.querySelector('[name="csrf"]') || {}).value || '');
        var url = new URL(window.location.href);
        url.searchParams.set('action', 'lookup-qq');
        var response = await fetch(url.toString(), {
          method: 'POST',
          credentials: 'same-origin',
          headers: {'Content-Type': 'application/x-www-form-urlencoded;charset=UTF-8'},
          body: body.toString()
        });
        var result = await response.json();
        if (!response.ok || !result.ok) {
          throw new Error(result.message || '获取失败，请稍后重试。');
        }
        if (localPreviewURL) {
          URL.revokeObjectURL(localPreviewURL);
          localPreviewURL = null;
        }
        preview.onerror = function () {
          status.textContent = '头像预览加载失败，可手动上传图片。';
        };
        preview.onload = function () {
          status.textContent = result.message || '头像已获取。';
        };
        preview.src = result.avatar_url;
        preview.hidden = false;
        if (removeAvatar) { removeAvatar.checked = false; }
        status.textContent = result.message || '头像已获取。';
      } catch (error) {
        status.textContent = error && error.message ? error.message : '获取失败，请稍后重试。';
      } finally {
        lookupButton.disabled = false;
      }
    });

    if (fileInput) {
      fileInput.addEventListener('change', function () {
        var file = fileInput.files && fileInput.files[0];
        if (!file) { return; }
        if (localPreviewURL) { URL.revokeObjectURL(localPreviewURL); }
        localPreviewURL = URL.createObjectURL(file);
        preview.src = localPreviewURL;
        preview.hidden = false;
        status.textContent = '已选择本地图片，保存时会上传到服务器。';
        if (removeAvatar) { removeAvatar.checked = false; }
      });
    }
  });
}

function sealBindIdentityForms(root) {
  root.querySelectorAll('[data-anon-toggle]').forEach(function (anonButton) {
    var form = anonButton.closest('form');
    if (!form) { return; }
    var anonInput = form.querySelector('[data-anon-input]');
    var identity = form.querySelector('[data-identity-fields]');
    var avatarButton = form.querySelector('[data-anon-avatar-toggle]');
    var avatarInput = form.querySelector('[data-anon-avatar-input]');
    var avatarGroups = form.querySelectorAll('[data-avatar-fields]');
    if (!anonInput || !identity || !avatarButton || !avatarInput || avatarGroups.length === 0) { return; }

    function setGroups(groups, hidden) {
      groups.forEach(function (group) {
        group.hidden = hidden;
        // 隐藏的同时禁用，避免表单校验/提交再要求昵称与头像。
        group.querySelectorAll('input, select, button').forEach(function (control) {
          control.disabled = hidden;
        });
      });
    }

    function paintAvatar(on, locked) {
      avatarButton.classList.toggle('on', on);
      avatarButton.setAttribute('aria-pressed', on ? 'true' : 'false');
      avatarInput.value = on ? '1' : '';
      setGroups(avatarGroups, on);
      avatarButton.disabled = locked;
    }

    function paintIdentity(on) {
      anonButton.classList.toggle('on', on);
      anonButton.setAttribute('aria-pressed', on ? 'true' : 'false');
      anonInput.value = on ? '1' : '';
      // 身份组只有一个，直接隐藏/禁用。
      identity.hidden = on;
      identity.querySelectorAll('input, select, button').forEach(function (control) {
        control.disabled = on;
      });
      // 完全匿名时头像必然匿名；取消后保留原来的头像匿名状态。
      paintAvatar(on ? true : avatarInput.value === '1', on);
    }

    anonButton.addEventListener('click', function () {
      paintIdentity(anonButton.classList.contains('on') === false);
    });
    avatarButton.addEventListener('click', function () {
      if (anonButton.classList.contains('on')) { return; }
      paintAvatar(avatarButton.classList.contains('on') === false, false);
    });

    paintIdentity(anonInput.value === '1');
  });
}
</script>
<script>
(function () {
  var dialogs = document.getElementById('supporter-dialogs');
  var filters = document.getElementById('supporter-filters');
  var status = document.getElementById('admin-notice');
  if (!dialogs || !filters || !status) return;
  var listURL = new URL(location.href);
  ['edit', 'append', 'added', 'removed', 'error'].forEach(function (key) { listURL.searchParams.delete(key); });
  listURL.searchParams.set('action', 'admin');
  var busy = false;
  var querySequence = 0;
  var filterTimer;
  var dialogSequence = 0;

  function notice(message, dialog) {
    var target = status;
    if (dialog && dialog.open) {
      target = dialog.querySelector('[data-inline-feedback]');
      if (!target) {
        target = document.createElement('div');
        target.dataset.inlineFeedback = '';
        target.setAttribute('role', 'status');
        dialog.querySelector('.sheet-head').after(target);
      }
    }
    target.textContent = message;
    target.className = 'notice';
    target.hidden = !message;
  }

  async function request(url, options) {
    var response = await fetch(url, Object.assign({credentials:'same-origin', cache:'no-store'}, options));
    var html = await response.text();
    var page = new DOMParser().parseFromString(html, 'text/html');
    if (!response.ok || !page.querySelector('#supporter-results')) {
      var auth = page.querySelector('form[action="?action=login"]');
      throw new Error(auth ? '登录已失效，请重新登录。' : '请求未能确认，请先查看当前记录再重试。');
    }
    return {page:page, url:new URL(response.url || url, location.href)};
  }

  function copy(selector, page) {
    var current = document.querySelector(selector);
    var next = page.querySelector(selector);
    if (current && next) current.replaceWith(document.importNode(next, true));
  }

  function renderList(page, includeMetrics) {
    copy('#supporter-results', page);
    copy('#supporter-list .head-actions', page);
    copy('#supporter-filters .chips', page);
    document.querySelectorAll('#supporter-filters input[name]').forEach(function (control) {
      var next = page.querySelector('#supporter-filters [name="' + control.name + '"]');
      if (next && control.value !== next.value) control.value = next.value;
    });
    var toggle = document.getElementById('date-toggle');
    var nextToggle = page.querySelector('#date-toggle');
    if (toggle && nextToggle) toggle.classList.toggle('active', nextToggle.classList.contains('active'));
    if (includeMetrics) copy('.metrics', page);
  }

  function bindDialogs(root) {
    sealBindAvatarForms(root);
    sealBindIdentityForms(root);
    var selector = '#edit-sheet, #contribution-sheet';
    var sheets = root.matches(selector) ? [root] : root.querySelectorAll(selector);
    sheets.forEach(function (dialog) {
      dialog.addEventListener('cancel', function (event) {
        event.preventDefault();
        sealCloseEditor(dialog);
      });
    });
  }

  window.sealCloseEditor = function (dialog) {
    if (busy) return;
    dialog.close();
    dialog.remove();
  };

  function showDialog(page, selector, replacing) {
    var next = page.querySelector(selector);
    if (!next) return false;
    if (replacing && replacing.open && selector === '#contribution-sheet') {
      var currentBody = replacing.querySelector('.sheet-inner');
      var oldScroll = currentBody.scrollTop;
      var oldHistory = currentBody.querySelector('.contribution-history');
      var historyScroll = oldHistory.scrollTop;
      currentBody.replaceWith(document.importNode(next.querySelector('.sheet-inner'), true));
      replacing.querySelector('.sheet-inner').scrollTop = oldScroll;
      replacing.querySelector('.contribution-history').scrollTop = historyScroll;
    } else {
      dialogs.querySelectorAll('#edit-sheet, #contribution-sheet').forEach(function (old) { old.remove(); });
      var dialog = document.importNode(next, true);
      dialogs.appendChild(dialog);
      bindDialogs(dialog);
      sealOpenSheet(dialog);
    }
    return true;
  }

  async function loadList(url, remember) {
    if (busy) return;
    var generation = ++querySequence;
    try {
      var result = await request(url);
      if (generation !== querySequence || busy) return;
      renderList(result.page, false);
      listURL = url;
      if (remember) history.replaceState(null, '', url);
      notice('');
    } catch (error) {
      if (generation === querySequence && !busy) notice(error.message);
    }
  }

  document.addEventListener('click', async function (event) {
    var link = event.target.closest('a[href]');
    if (!link || event.button !== 0 || event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    var url = new URL(link.href);
    if (url.origin !== location.origin || url.pathname !== location.pathname || url.searchParams.get('action') !== 'admin') return;
    if (link.closest('#contribution-sheet') && link.matches('.sheet-cancel')) {
      event.preventDefault();
      sealCloseEditor(link.closest('dialog'));
      return;
    }
    if (!link.closest('#supporter-list')) return;
    event.preventDefault();
    if (busy) return;
    clearTimeout(filterTimer);
    var selector = url.searchParams.has('edit') ? '#edit-sheet' : url.searchParams.has('append') ? '#contribution-sheet' : '';
    if (!selector) {
      dialogSequence++;
      loadList(url, true);
      return;
    }
    var generation = ++dialogSequence;
    try {
      var result = await request(url);
      if (generation === dialogSequence && !busy && !showDialog(result.page, selector)) notice('这条记录已不存在。');
    } catch (error) {
      if (generation === dialogSequence) notice(error.message);
    }
  });

  function filterURL() {
    var url = new URL(listURL);
    url.search = new URLSearchParams(new FormData(filters)).toString();
    return url;
  }
  filters.addEventListener('input', function (event) {
    if (event.target.name !== 'q') return;
    clearTimeout(filterTimer);
    ++querySequence;
    filterTimer = setTimeout(function () { loadList(filterURL(), true); }, 260);
  });

  document.addEventListener('submit', async function (event) {
    var form = event.target;
    if (!(form instanceof HTMLFormElement) || event.defaultPrevented) return;
    if (form === filters) {
      event.preventDefault();
      clearTimeout(filterTimer);
      loadList(filterURL(), true);
      return;
    }
    var button = event.submitter;
    var url = new URL(button && button.hasAttribute('formaction') ? button.formAction : form.action, location.href);
    var action = url.searchParams.get('action');
    if (!['add','update','delete','clear-avatar','append-contribution','remove-contribution','toggle'].includes(action)) return;
    if (form.id === 'carousel-speed') return;
    event.preventDefault();
    if (busy) return;
    busy = true;
    ++querySequence;
    ++dialogSequence;
    clearTimeout(filterTimer);
    var dialog = form.closest('dialog');
    var data = new FormData(form);
    var inlineToggle = action === 'toggle';
    var select = inlineToggle ? form.querySelector('select') : null;
    var previousSelection = select ? Array.from(select.options).find(function (option) { return option.defaultSelected; }) : null;
    form.setAttribute('aria-busy', 'true');
    if (button) button.disabled = true;
    if (select) select.disabled = true;
    notice('', dialog);
    var saved = false;
    try {
      var result = await request(url, {method:'POST', body:data});
      if (result.url.searchParams.has('error')) {
        var reason = result.page.querySelector('#contribution-sheet [role="status"], #initial-notice .notice');
        throw new Error(reason ? reason.textContent : '操作未完成，请检查输入。');
      }
      saved = true;
      if (inlineToggle) {
        var field = data.get('field');
        var next = Array.from(result.page.querySelectorAll('form[action="?action=toggle"]')).find(function (candidate) {
          var name = candidate.querySelector('[name="field"]');
          return name && name.value === field;
        });
        if (next) form.replaceWith(document.importNode(next, true));
        return;
      }
      if (dialog && dialog.id === 'contribution-sheet') {
        showDialog(result.page, '#contribution-sheet', dialog);
      } else if (dialog) {
        dialog.close();
        if (dialog.id === 'edit-sheet') dialog.remove();
        if (action === 'add') {
          var newAdd = result.page.querySelector('#add-sheet');
          if (newAdd) { dialog.replaceWith(document.importNode(newAdd, true)); bindDialogs(dialogs.querySelector('#add-sheet')); }
        }
      }
      var refreshed = await request(listURL);
      renderList(refreshed.page, true);
      if (!dialog && action !== 'remove-contribution') notice(action === 'delete' ? '已删除。' : '已保存。');
    } catch (error) {
      if (!saved && select && previousSelection) select.value = previousSelection.value;
      notice(saved ? '已保存，但列表未能刷新。可重新查询。' : error.message, dialog);
    } finally {
      form.removeAttribute('aria-busy');
      if (button) button.disabled = false;
      if (select) select.disabled = false;
      busy = false;
    }
  });

  bindDialogs(dialogs);
  var initial = dialogs.querySelector('#edit-sheet, #contribution-sheet');
  if (initial) sealOpenSheet(initial);
})();
</script>
</body></html>
HTML;
    exit;
}

failJSON('not_found', '接口不存在。', 404);
