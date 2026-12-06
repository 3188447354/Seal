<?php
declare(strict_types=1);

/*
 * Seal update API
 *
 * GET  uploads.php?action=latest
 * GET  uploads.php?action=policy
 * POST uploads.php?action=upload (multipart fields: ipa, version, title, message)
 * Upload authentication: X-Upload-Password header.
 *
 * Keep this file on the server. Do not publish a real upload password in the app
 * repository or in the iOS client.
 */

const UPLOAD_PASSWORD = 'REPLACE_WITH_A_PRIVATE_RANDOM_PASSWORD';
const PUBLIC_BASE_URL = 'https://zs.mjorb.eu.cc';
const MAX_UPLOAD_BYTES = 1073741824; // 1 GiB

function respond(array $body, int $status = 200): void
{
    http_response_code($status);
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store, no-cache, must-revalidate, max-age=0');
    header('X-Content-Type-Options: nosniff');
    echo json_encode($body, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
    exit;
}

function fail(string $code, string $message, int $status): void
{
    respond(['ok' => false, 'error' => $code, 'message' => $message], $status);
}

function readManifest(string $path): ?array
{
    if (!is_file($path)) {
        return null;
    }
    $decoded = json_decode((string) file_get_contents($path), true);
    return is_array($decoded) ? $decoded : null;
}

function writeAtomically(string $path, string $contents): bool
{
    $directory = dirname($path);
    $temporary = tempnam($directory, '.write-');
    if ($temporary === false) {
        return false;
    }

    $written = file_put_contents($temporary, $contents, LOCK_EX);
    if ($written === false || !rename($temporary, $path)) {
        @unlink($temporary);
        return false;
    }
    @chmod($path, 0644);
    return true;
}

function isValidIPA(string $path): bool
{
    if (!class_exists(ZipArchive::class)) {
        return false;
    }

    $archive = new ZipArchive();
    if ($archive->open($path, ZipArchive::CHECKCONS) !== true) {
        return false;
    }

    $containsAppInfo = false;
    for ($index = 0; $index < $archive->numFiles; $index++) {
        $name = $archive->getNameIndex($index);
        if (is_string($name) && preg_match('~^Payload/[^/]+\.app/Info\.plist$~', $name) === 1) {
            $containsAppInfo = true;
            break;
        }
    }
    $archive->close();
    return $containsAppInfo;
}

function previousPackageName(?array $manifest): ?string
{
    $url = $manifest['download_url'] ?? null;
    if (!is_string($url)) {
        return null;
    }
    $path = parse_url($url, PHP_URL_PATH);
    if (!is_string($path)) {
        return null;
    }
    $name = basename($path);
    return preg_match('/^Seal-[0-9.]+-[a-f0-9]{12}\.ipa$/', $name) === 1 ? $name : null;
}

$dataDirectory = __DIR__ . '/data';
$manifestPath = $dataDirectory . '/latest.json';
$action = (string) ($_GET['action'] ?? '');

if ($action === 'policy') {
    if ($_SERVER['REQUEST_METHOD'] !== 'GET') {
        header('Allow: GET');
        fail('method_not_allowed', '更新配置接口只接受 GET 请求。', 405);
    }
    $policyPath = $dataDirectory . '/update-policy.json';
    if (!file_exists($policyPath)) {
        fail('policy_not_found', '暂无更新配置。', 404);
    }
    $size = is_file($policyPath) && is_readable($policyPath) ? filesize($policyPath) : false;
    $envelope = $size !== false && $size <= 96 * 1024 ? readManifest($policyPath) : null;
    if ($envelope === null || !is_string($envelope['payload'] ?? null)
        || !is_string($envelope['signature'] ?? null)) {
        fail('policy_unavailable', '更新配置暂不可用。', 503);
    }
    respond(['payload' => $envelope['payload'], 'signature' => $envelope['signature']]);
}

if ($action === 'latest' && $_SERVER['REQUEST_METHOD'] === 'GET') {
    // A server with no published update yet is a healthy "no update" state.
    // Keep it distinct from a present but unreadable or malformed manifest.
    if (!file_exists($manifestPath)) {
        respond(['schema_version' => 1, 'available' => false]);
    }
    if (!is_file($manifestPath) || !is_readable($manifestPath)) {
        fail('manifest_unavailable', '更新信息暂不可用。', 503);
    }
    $manifest = readManifest($manifestPath);
    if ($manifest === null) {
        fail('manifest_unavailable', '更新信息暂不可用。', 503);
    }
    respond($manifest);
}

if ($action !== 'upload') {
    fail('not_found', '接口不存在。', 404);
}

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    header('Allow: POST');
    fail('method_not_allowed', '上传接口只接受 POST 请求。', 405);
}

$uploadHash = getenv('SEAL_UPLOAD_PASSWORD_HASH');
if (!$uploadHash) {
    $privatePath = dirname(__DIR__) . '/seal-admin-config.php';
    if (is_file($privatePath)) {
        $private = require $privatePath;
        $uploadHash = is_array($private) ? ($private['upload_password_hash'] ?? '') : '';
    }
}
$hasUploadHash = is_string($uploadHash) && (password_get_info($uploadHash)['algoName'] ?? 'unknown') !== 'unknown';
$hasLegacyPassword = strpos(UPLOAD_PASSWORD, 'REPLACE_') !== 0;
if (!$hasUploadHash && !$hasLegacyPassword) {
    fail('server_not_configured', '请先在服务器端设置上传口令。', 503);
}

$providedPassword = (string) ($_SERVER['HTTP_X_UPLOAD_PASSWORD'] ?? '');
$authorized = $providedPassword !== '' && strlen($providedPassword) <= 512
    && ($hasUploadHash ? password_verify($providedPassword, $uploadHash) : hash_equals(UPLOAD_PASSWORD, $providedPassword));
if (!$authorized) {
    fail('unauthorized', '上传口令错误。', 401);
}

if ((int) ($_SERVER['CONTENT_LENGTH'] ?? 0) > MAX_UPLOAD_BYTES) {
    fail('file_too_large', 'IPA 超过服务器允许的大小。', 413);
}

$baseParts = parse_url(PUBLIC_BASE_URL);
if (!is_array($baseParts)
    || ($baseParts['scheme'] ?? '') !== 'https'
    || empty($baseParts['host'])
    || strpos((string) ($baseParts['host'] ?? ''), 'REPLACE_') !== false) {
    fail('server_not_configured', '请先在服务器端设置更新服务的 HTTPS 地址。', 503);
}

$versionInput = trim((string) ($_POST['version'] ?? ''));
if (preg_match('/^v?(\d{1,3}\.\d{1,3}\.\d{1,3})$/D', $versionInput, $versionMatch) !== 1) {
    fail('invalid_version', '版本号请使用三段格式，例如 0.1.55。', 422);
}
$version = $versionMatch[1];

$title = trim((string) ($_POST['title'] ?? '发现新版本'));
$message = trim((string) ($_POST['message'] ?? ''));
if (preg_match('//u', $title) !== 1 || preg_match('//u', $message) !== 1
    || strlen($title) > 240 || strlen($message) > 8000) {
    fail('invalid_text', '标题或更新说明格式不正确，或内容过长。', 422);
}
$title = preg_replace('/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u', '', $title) ?? '';
$message = preg_replace('/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/u', '', $message) ?? '';
if ($title === '') {
    $title = '发现新版本';
}

$upload = $_FILES['ipa'] ?? null;
if (!is_array($upload)) {
    fail('missing_ipa', '请添加 Seal 的 IPA 文件。', 422);
}
if ((int) ($upload['error'] ?? UPLOAD_ERR_NO_FILE) !== UPLOAD_ERR_OK) {
    $uploadError = (int) ($upload['error'] ?? UPLOAD_ERR_NO_FILE);
    $status = $uploadError === UPLOAD_ERR_INI_SIZE || $uploadError === UPLOAD_ERR_FORM_SIZE ? 413 : 422;
    fail('upload_failed', 'IPA 上传失败，请检查服务器上传大小限制后重试。', $status);
}

$temporaryUpload = (string) ($upload['tmp_name'] ?? '');
$originalName = basename((string) ($upload['name'] ?? ''));
$uploadSize = (int) ($upload['size'] ?? 0);
if (!is_uploaded_file($temporaryUpload)
    || strtolower(pathinfo($originalName, PATHINFO_EXTENSION)) !== 'ipa'
    || $uploadSize < 1
    || $uploadSize > MAX_UPLOAD_BYTES) {
    fail('invalid_ipa', '文件无效；请选择未损坏的 .ipa 安装包。', 422);
}

if (!class_exists(ZipArchive::class)) {
    fail('zip_extension_missing', '服务器尚未启用 ZIP 扩展，暂时无法校验 IPA。', 503);
}
if (!isValidIPA($temporaryUpload)) {
    fail('invalid_ipa', '这个文件不是包含 Seal 应用的有效 IPA。', 422);
}

if (!is_dir($dataDirectory) && !mkdir($dataDirectory, 0755, true) && !is_dir($dataDirectory)) {
    fail('storage_unavailable', '服务器数据目录不可写。', 500);
}
$packageDirectory = $dataDirectory . '/packages';
if (!is_dir($packageDirectory) && !mkdir($packageDirectory, 0755, true) && !is_dir($packageDirectory)) {
    fail('storage_unavailable', '服务器安装包目录不可写。', 500);
}
if (!is_writable($packageDirectory) || !is_writable($dataDirectory)) {
    fail('storage_unavailable', '请为服务器 PHP 进程开放数据目录写入权限。', 500);
}

$lockPath = sys_get_temp_dir() . '/seal-update-' . hash('sha256', __DIR__) . '.lock';
$lock = fopen($lockPath, 'c');
if ($lock === false || !flock($lock, LOCK_EX)) {
    fail('storage_busy', '更新服务正在处理另一个上传，请稍后重试。', 503);
}

$previousManifest = readManifest($manifestPath);
$previousPackage = previousPackageName($previousManifest);
$sha256 = hash_file('sha256', $temporaryUpload);
if (!is_string($sha256)) {
    flock($lock, LOCK_UN);
    fclose($lock);
    fail('checksum_failed', '无法校验上传文件。', 500);
}

$packageName = 'Seal-' . $version . '-' . substr($sha256, 0, 12) . '.ipa';
$packagePath = $packageDirectory . '/' . $packageName;
$checksumName = $packageName . '.sha256';
$checksumPath = $packageDirectory . '/' . $checksumName;
$stagingPath = $packageDirectory . '/.' . bin2hex(random_bytes(12)) . '.upload';

if (!move_uploaded_file($temporaryUpload, $stagingPath)
    || !rename($stagingPath, $packagePath)) {
    @unlink($stagingPath);
    flock($lock, LOCK_UN);
    fclose($lock);
    fail('storage_unavailable', '保存 IPA 失败，请检查服务器空间和目录权限。', 500);
}
@chmod($packagePath, 0644);

$checksumText = $sha256 . '  ' . $packageName . "\n";
if (!writeAtomically($checksumPath, $checksumText)) {
    flock($lock, LOCK_UN);
    fclose($lock);
    fail('storage_unavailable', '保存校验文件失败。', 500);
}

$baseURL = rtrim(PUBLIC_BASE_URL, '/');
$manifest = [
    'schema_version' => 1,
    'available' => true,
    'version' => $version,
    'title' => $title,
    'message' => $message,
    'download_url' => $baseURL . '/data/packages/' . rawurlencode($packageName),
    'sha256_url' => $baseURL . '/data/packages/' . rawurlencode($checksumName),
    'size' => filesize($packagePath),
    'sha256' => $sha256,
    'published_at' => gmdate('c'),
];
$manifestJSON = json_encode($manifest, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT);
if (!is_string($manifestJSON) || !writeAtomically($manifestPath, $manifestJSON . "\n")) {
    @unlink($packagePath);
    @unlink($checksumPath);
    flock($lock, LOCK_UN);
    fclose($lock);
    fail('manifest_write_failed', '更新信息写入失败，未发布本次版本。', 500);
}

// Retain only the current and immediately previous release package to limit disk use.
foreach (glob($packageDirectory . '/Seal-*.ipa') ?: [] as $existingPackage) {
    $existingName = basename($existingPackage);
    if ($existingName !== $packageName && $existingName !== $previousPackage) {
        @unlink($existingPackage);
        @unlink($existingPackage . '.sha256');
    }
}

flock($lock, LOCK_UN);
fclose($lock);
respond(['ok' => true, 'message' => 'Seal 更新包已发布。', 'latest' => $manifest]);
