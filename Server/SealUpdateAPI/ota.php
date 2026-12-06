<?php
declare(strict_types=1);

// Configure these in the PHP runtime. Use a private directory outside the web root.
const MAX_IPA_BYTES = 1073741824;
const LINK_TTL = 3600;

function reject(int $status, string $message): void {
    http_response_code($status);
    header('Content-Type: application/json');
    echo json_encode(['error' => $message]);
    exit;
}

// Shared hosting panels may only expose a file manager and URL-based cron.
$configPath = dirname(__DIR__) . '/seal-ota-config.php';
$config = is_readable($configPath) ? require $configPath : [];
$config = is_array($config) ? $config : [];
$base = getenv('SEAL_OTA_URL') ?: ($config['url'] ?? '');
$storage = getenv('SEAL_OTA_STORAGE') ?: ($config['storage'] ?? '');
$root = $storage !== '' ? realpath($storage) : false;
$secret = getenv('SEAL_OTA_UPLOAD_TOKEN') ?: ($config['upload_token'] ?? '');
$cleanupToken = getenv('SEAL_OTA_CLEANUP_TOKEN') ?: ($config['cleanup_token'] ?? '');
$webRoot = realpath($_SERVER['DOCUMENT_ROOT'] ?? '');
if (parse_url($base, PHP_URL_SCHEME) !== 'https' || !filter_var($base, FILTER_VALIDATE_URL)
    || $root === false || !is_dir($root) || !is_writable($root) || $webRoot === false
    || $root === $webRoot || strpos($root, $webRoot . DIRECTORY_SEPARATOR) === 0
    || strlen($secret) < 32) {
    reject(503, 'OTA is not configured');
}

$method = $_SERVER['REQUEST_METHOD'] ?? '';
header('Cache-Control: private, no-store');
header('Referrer-Policy: no-referrer');

if ($method === 'GET' && ($_GET['type'] ?? '') === 'cleanup') {
    $provided = $_GET['key'] ?? '';
    if (strlen($cleanupToken) < 32 || hash_equals($secret, $cleanupToken)
        || !is_string($provided) || !hash_equals($cleanupToken, $provided)) {
        reject(404, 'Not found');
    }
    $removed = 0;
    foreach (new DirectoryIterator($root) as $entry) {
        if ($entry->isLink() || !$entry->isDir()
            || !preg_match('/^[a-f0-9]{48}$/D', $entry->getFilename())
            || $entry->getMTime() > time() - 2 * LINK_TTL) {
            continue;
        }
        $directory = $entry->getPathname();
        $metadata = json_decode(@file_get_contents($directory . '/metadata.json') ?: '', true);
        if (is_array($metadata) && ($metadata['expires'] ?? 0) > time()) { continue; }
        @unlink($directory . '/app.ipa');
        @unlink($directory . '/metadata.json');
        if (@rmdir($directory)) { $removed++; }
    }
    header('Content-Type: application/json');
    echo json_encode(['removed' => $removed]);
    exit;
}

// Issuance and consumption use the same lock so a ticket cannot be used twice.
function uploadAdmission(string $root, string $operation, string $ticket = '', int $bytes = 0): string {
    $handle = @fopen($root . '/.admission.json', 'c+');
    if ($handle === false || !flock($handle, LOCK_EX)) { reject(503, 'Upload service unavailable'); }
    $raw = stream_get_contents($handle);
    $records = $raw === '' ? [] : json_decode($raw, true);
    if (!is_array($records)) { reject(503, 'Upload service unavailable'); }
    $now = time();
    $records = array_filter($records, static function ($record) use ($now) {
        return ($record['issued'] ?? 0) > $now - LINK_TTL;
    });
    if ($operation === 'issue') {
        // REMOTE_ADDR comes from the host. Do not trust arbitrary forwarded headers.
        $origin = hash('sha256', $_SERVER['REMOTE_ADDR'] ?? 'unknown');
        $originCount = 0;
        foreach ($records as $record) {
            if ($record['origin'] === $origin) { $originCount++; }
        }
        if ($originCount >= 12 || count($records) >= 80) { reject(429, 'Upload quota reached'); }
        $ticket = bin2hex(random_bytes(32));
        $records[hash('sha256', $ticket)] = ['issued' => $now, 'origin' => $origin, 'used' => false];
    } else {
        $key = hash('sha256', $ticket);
        $record = $records[$key] ?? null;
        if ($record === null || $record['used'] || $record['issued'] < $now - 900) {
            reject(401, 'Upload ticket expired or already used');
        }
        $usedBytes = 0;
        foreach (new DirectoryIterator($root) as $entry) {
            if ($entry->isLink() || !$entry->isDir() || !preg_match('/^[a-f0-9]{48}$/D', $entry->getFilename())) {
                continue;
            }
            $usedBytes += @filesize($entry->getPathname() . '/app.ipa') ?: 0;
        }
        foreach ($records as $previous) {
            if (($previous['reserved_until'] ?? 0) > $now) { $usedBytes += $previous['bytes']; }
        }
        if ($usedBytes + $bytes > 2 * MAX_IPA_BYTES) { reject(429, 'Temporary storage is full'); }
        $records[$key]['used'] = true;
        $records[$key]['bytes'] = $bytes;
        $records[$key]['reserved_until'] = $now + 30;
    }
    $json = json_encode($records);
    if ($json === false || !rewind($handle) || !ftruncate($handle, 0)
        || fwrite($handle, $json) !== strlen($json) || !fflush($handle)) {
        reject(503, 'Cannot record upload authorization');
    }
    fclose($handle);
    return $ticket;
}

if ($method === 'POST' && ($_GET['type'] ?? '') === 'ticket') {
    $ticket = uploadAdmission($root, 'issue');
    header('Content-Type: application/json');
    http_response_code(201);
    echo json_encode(['ticket' => $ticket]);
    exit;
}

if ($method === 'POST') {
    $authorization = $_SERVER['HTTP_AUTHORIZATION'] ?? '';
    $operator = hash_equals('Bearer ' . $secret, $authorization);
    if (!$operator && !preg_match('/^Bearer ([a-f0-9]{64})$/D', $authorization, $matches)) {
        reject(401, 'Unauthorized');
    }
    $upload = $_FILES['ipa'] ?? [];
    $bundle = $_POST['bundle_id'] ?? '';
    $version = $_POST['version'] ?? '';
    $title = $_POST['title'] ?? '';
    if (!is_string($bundle) || !preg_match('/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/D', $bundle)
        || strlen($bundle) > 255 || !is_string($version) || !preg_match('/^[0-9]+(?:\.[0-9]+){0,3}$/D', $version)
        || strlen($version) > 40 || !is_string($title) || $title === '' || strlen($title) > 255
        || !preg_match('//u', $title)) {
        reject(400, 'Invalid app metadata');
    }
    if (($upload['error'] ?? null) !== UPLOAD_ERR_OK || ($upload['size'] ?? 0) < 1
        || $upload['size'] > MAX_IPA_BYTES || !is_uploaded_file($upload['tmp_name'] ?? '')) {
        reject(422, 'Invalid upload or server upload limit exceeded');
    }
    if (!$operator) {
        $handle = @fopen($upload['tmp_name'], 'rb');
        if ($handle === false) { reject(422, 'Cannot read package'); }
        $signature = fread($handle, 4);
        fclose($handle);
        if ($signature !== "PK\x03\x04") { reject(422, 'Invalid IPA archive'); }
        uploadAdmission($root, 'consume', $matches[1], (int) $upload['size']);
    }
    $id = bin2hex(random_bytes(24));
    $directory = $root . '/' . $id;
    $expires = time() + LINK_TTL;
    if (!mkdir($directory, 0700)) { reject(500, 'Cannot allocate upload'); }
    $metadataJSON = json_encode([
        'bundle' => $bundle, 'version' => $version, 'title' => $title, 'expires' => $expires
    ]);
    if ($metadataJSON === false
        || !move_uploaded_file($upload['tmp_name'], $directory . '/app.ipa')
        || file_put_contents($directory . '/metadata.json', $metadataJSON, LOCK_EX) === false) {
        @unlink($directory . '/app.ipa');
        @unlink($directory . '/metadata.json');
        @rmdir($directory);
        reject(500, 'Cannot save upload');
    }
    header('Content-Type: application/json');
    http_response_code(201);
    echo json_encode(['manifest_url' => $base . '?type=manifest&id=' . $id, 'expires_at' => $expires]);
    exit;
}

if ($method !== 'GET' && $method !== 'HEAD') { reject(405, 'Method not allowed'); }
$id = $_GET['id'] ?? '';
$type = $_GET['type'] ?? '';
if (!is_string($id) || !preg_match('/^[a-f0-9]{48}$/D', $id)
    || !in_array($type, ['manifest', 'ipa'], true)) { reject(404, 'Not found'); }

$directory = $root . '/' . $id;
$metadata = json_decode(@file_get_contents($directory . '/metadata.json') ?: '', true);
if (!is_array($metadata) || ($metadata['expires'] ?? 0) <= time()) { reject(404, 'Link expired or missing'); }

if ($type === 'ipa') {
    $file = $directory . '/app.ipa';
    $handle = @fopen($file, 'rb');
    if ($handle === false) { reject(404, 'IPA unavailable'); }
    $size = fstat($handle)['size'];
    header('Content-Type: application/octet-stream');
    header('Content-Length: ' . $size);
    if ($method === 'GET') { fpassthru($handle); }
    fclose($handle);
    exit;
}

function xml(string $value): string {
    return htmlspecialchars($value, ENT_XML1 | ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
}

header('Content-Type: text/xml; charset=utf-8');
if ($method === 'HEAD') { exit; }
$url = xml($base . '?type=ipa&id=' . $id);
$bundle = xml($metadata['bundle']);
$version = xml($metadata['version']);
$title = xml($metadata['title']);
echo '<?xml version="1.0" encoding="UTF-8"?>';
echo <<<XML
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array><dict><key>kind</key><string>software-package</string><key>url</key><string>$url</string></dict></array>
<key>metadata</key><dict><key>bundle-identifier</key><string>$bundle</string><key>bundle-version</key><string>$version</string><key>kind</key><string>software</string><key>title</key><string>$title</string></dict>
</dict></array></dict></plist>
XML;
