<?php
declare(strict_types=1);

// This endpoint only publishes the TLS identity for Seal's dedicated localhost domain.
const LOOPBACK_NAME = 'install-loop.mjorb.eu.cc';
const MAX_BODY = 65536;

function result(int $status, string $message): void {
    http_response_code($status);
    header('Content-Type: application/json');
    header('Cache-Control: no-store');
    echo json_encode(['message' => $message]);
    exit;
}

if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'PUT') {
    result(405, 'Method not allowed');
}
$configPath = dirname(__DIR__) . '/seal-ota-config.php';
$config = is_readable($configPath) ? require $configPath : [];
$token = is_array($config) ? ($config['upload_token'] ?? '') : '';
if (!is_string($token) || strlen($token) < 32
    || !hash_equals('Bearer ' . $token, $_SERVER['HTTP_AUTHORIZATION'] ?? '')) {
    result(401, 'Unauthorized');
}
if (!function_exists('openssl_pkcs12_read')) {
    result(503, 'PHP OpenSSL support is unavailable');
}
$input = file_get_contents('php://input', false, null, 0, MAX_BODY + 1);
if ($input === false || strlen($input) > MAX_BODY) {
    result(413, 'Certificate configuration is too large');
}
$data = json_decode($input, true);
if (!is_array($data) || ($data['hostname'] ?? null) !== LOOPBACK_NAME
    || !is_string($data['p12'] ?? null) || !is_string($data['password'] ?? null)) {
    result(422, 'Invalid certificate configuration');
}
$p12 = base64_decode($data['p12'], true);
if ($p12 === false || !openssl_pkcs12_read($p12, $parsed, $data['password'])) {
    result(422, 'Invalid PKCS#12 identity');
}
$certificate = openssl_x509_parse($parsed['cert'] ?? '');
$names = explode(', ', $certificate['extensions']['subjectAltName'] ?? '');
if ($names !== ['DNS:' . LOOPBACK_NAME]
    || ($certificate['validFrom_time_t'] ?? PHP_INT_MAX) > time()
    || ($certificate['validTo_time_t'] ?? 0) <= time() + 86400
    || !openssl_x509_check_private_key($parsed['cert'], $parsed['pkey'] ?? '')) {
    result(422, 'Certificate is expired, mismatched, or not restricted to the loopback name');
}

$temporary = tempnam(__DIR__, '.seal-tls-');
if ($temporary === false || dirname($temporary) !== __DIR__) {
    if ($temporary !== false) { @unlink($temporary); }
    result(500, 'Cannot stage certificate file');
}
if (file_put_contents($temporary, $input, LOCK_EX) !== strlen($input)
    || !chmod($temporary, 0644)
    || !rename($temporary, __DIR__ . '/seal-loopback-tls.json')) {
    @unlink($temporary);
    result(500, 'Cannot publish certificate file');
}
result(201, 'Loopback identity published');
