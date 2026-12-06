<?php
declare(strict_types=1);

const SEAL_POLICY_PATH = __DIR__ . '/data/update-policy.json';
const SEAL_POLICY_DOWNLOAD_URL = 'https://seal.749863.xyz';
const SEAL_POLICY_PUBLIC_KEY = '03Cg7QoBq1xs4pEfW6xHEoe9Zv3bmnwgw8j8enI20Y8=';
const SEAL_POLICY_ENVELOPE_LIMIT = 96 * 1024;
const SEAL_POLICY_SODIUM_COMPAT = __DIR__ . '/../seal-sodium-compat.phar';

function sealPolicyVersion($value): ?string
{
    if (!is_string($value) || preg_match('/^\d{1,6}(?:\.\d{1,6}){1,3}$/D', $value) !== 1) {
        return null;
    }
    return implode('.', array_pad(array_map('intval', explode('.', $value)), 4, 0));
}

function sealPolicyTimestamp($value): ?int
{
    if (!is_string($value) || preg_match('/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/D', $value) !== 1) {
        return null;
    }
    $date = DateTimeImmutable::createFromFormat('!Y-m-d\TH:i:s\Z', $value, new DateTimeZone('UTC'));
    return $date !== false && $date->format('Y-m-d\TH:i:s\Z') === $value ? $date->getTimestamp() : null;
}

function sealCanVerifyPolicy(): bool
{
    return function_exists('sodium_crypto_sign_verify_detached')
        || (function_exists('openssl_verify') && defined('OPENSSL_KEYTYPE_ED25519'))
        || (extension_loaded('phar') && is_readable(SEAL_POLICY_SODIUM_COMPAT));
}

function sealVerifyPolicySignature(string $payload, string $signature): bool
{
    if (strlen($signature) !== 64) {
        return false;
    }
    $key = base64_decode(SEAL_POLICY_PUBLIC_KEY, true);
    if (function_exists('sodium_crypto_sign_verify_detached')) {
        return sodium_crypto_sign_verify_detached($signature, $payload, $key);
    }
    if (function_exists('openssl_verify') && defined('OPENSSL_KEYTYPE_ED25519')) {
        // RFC 8410 SubjectPublicKeyInfo for a raw Ed25519 public key.
        $der = hex2bin('302a300506032b6570032100') . $key;
        $pem = "-----BEGIN PUBLIC KEY-----\n" . base64_encode($der) . "\n-----END PUBLIC KEY-----\n";
        return openssl_verify($payload, $signature, $pem, 0) === 1;
    }
    require_once SEAL_POLICY_SODIUM_COMPAT;
    return ParagonIE_Sodium_Compat::crypto_sign_verify_detached($signature, $payload, $key);
}

function sealDecodeJSON(string $raw, int $depth)
{
    $decoded = json_decode($raw, true, $depth);
    if (json_last_error() !== JSON_ERROR_NONE) {
        throw new UnexpectedValueException('JSON 格式无效。');
    }
    return $decoded;
}

function sealDecodePolicy(string $raw): array
{
    if (!sealCanVerifyPolicy()) {
        throw new RuntimeException('更新策略需要 PHP Sodium、支持 Ed25519 的 PHP OpenSSL 或已安装的 Sodium Compat。');
    }
    if (strlen($raw) > SEAL_POLICY_ENVELOPE_LIMIT) {
        throw new InvalidArgumentException('签名配置超过大小限制。');
    }
    $envelope = sealDecodeJSON($raw, 8);
    $payload = is_string($envelope['payload'] ?? null) ? base64_decode($envelope['payload'], true) : false;
    $signature = is_string($envelope['signature'] ?? null) ? base64_decode($envelope['signature'], true) : false;
    if ($payload === false || strlen($payload) > 64 * 1024
        || $signature === false || !sealVerifyPolicySignature($payload, $signature)) {
        throw new InvalidArgumentException('签名无效，请使用 Seal 发布密钥在本机签发。');
    }

    $policy = sealDecodeJSON($payload, 8);
    $latest = sealPolicyVersion($policy['latestVersion'] ?? null);
    $minimum = sealPolicyVersion($policy['minimumSupportedVersion'] ?? null);
    $issued = sealPolicyTimestamp($policy['issuedAt'] ?? null);
    $expires = sealPolicyTimestamp($policy['expiresAt'] ?? null);
    $download = $policy['downloadURL'] ?? null;
    $parts = is_string($download) && filter_var($download, FILTER_VALIDATE_URL) !== false ? parse_url($download) : false;
    if (($policy['schemaVersion'] ?? null) !== 1 || !is_int($policy['revision'] ?? null)
        || $policy['revision'] < 1 || $policy['revision'] > 2147483647
        || $latest === null || $minimum === null || version_compare($minimum, $latest, '>')
        || $issued === null || $expires === null || $expires <= $issued || $expires - $issued > 604800
        || !is_array($parts) || strtolower($parts['scheme'] ?? '') !== 'https'
        || empty($parts['host']) || isset($parts['user']) || isset($parts['pass'])
        || !is_string($policy['releaseNotes'] ?? null)) {
        throw new InvalidArgumentException('更新策略的版本、日期、链接或更新说明无效。');
    }
    return ['policy' => $policy, 'digest' => hash('sha256', $payload), 'issued' => $issued, 'expires' => $expires];
}

function sealReadPolicy(): ?array
{
    if (!file_exists(SEAL_POLICY_PATH)) {
        return null;
    }
    $raw = file_get_contents(SEAL_POLICY_PATH, false, null, 0, SEAL_POLICY_ENVELOPE_LIMIT + 1);
    if ($raw === false) {
        throw new RuntimeException('已发布的更新策略暂不可读。');
    }
    try {
        return sealDecodePolicy($raw);
    } catch (InvalidArgumentException | UnexpectedValueException $error) {
        throw new RuntimeException('已发布的更新策略无法校验，请先检查服务端文件。', 0, $error);
    }
}

function sealPublishPolicy(string $raw): array
{
    $next = sealDecodePolicy($raw);
    $latest = sealPolicyVersion($next['policy']['latestVersion']);
    $minimum = sealPolicyVersion($next['policy']['minimumSupportedVersion']);
    if ($minimum !== '0.0.0.0' && $minimum !== $latest) {
        throw new InvalidArgumentException('强制更新的最低支持版本须与发布版本一致。');
    }
    $path = parse_url($next['policy']['downloadURL'], PHP_URL_PATH);
    if (is_string($path) && preg_match('/\.ipa$/i', rawurldecode($path)) === 1) {
        throw new InvalidArgumentException('请使用网盘分享页或资源站入口。');
    }
    $now = time();
    if ($next['issued'] > $now + 300 || $next['expires'] <= $now) {
        throw new InvalidArgumentException('签名配置已过期或签发时间尚未到达。');
    }
    $directory = dirname(SEAL_POLICY_PATH);
    if (!is_dir($directory) && !@mkdir($directory, 0755, true) && !is_dir($directory)) {
        throw new RuntimeException('无法创建更新目录，请检查服务器权限。');
    }
    $lock = @fopen($directory . '/.seal-update-policy.lock', 'c');
    if ($lock === false) {
        throw new RuntimeException('更新目录不可写，请检查服务器权限。');
    }
    try {
        if (!flock($lock, LOCK_EX)) {
            throw new RuntimeException('正在发布另一份更新策略，请重试。');
        }
        $current = sealReadPolicy();
        if ($current !== null && $next['policy']['revision'] <= $current['policy']['revision']) {
            if ($next['policy']['revision'] === $current['policy']['revision']
                && hash_equals($current['digest'], $next['digest'])) {
                return $current['policy'];
            }
            throw new DomainException('策略序号必须大于线上序号，请重新生成草稿并签名。');
        }
        $temp = tempnam($directory, '.seal-policy-');
        if ($temp === false) {
            throw new RuntimeException('无法暂存更新策略。');
        }
        try {
            if (file_put_contents($temp, $raw) !== strlen($raw)
                || !chmod($temp, 0644) || !rename($temp, SEAL_POLICY_PATH)) {
                throw new RuntimeException('保存更新策略失败，请检查磁盘空间和权限。');
            }
        } finally {
            if (is_file($temp)) {
                @unlink($temp);
            }
        }
        return $next['policy'];
    } finally {
        fclose($lock);
    }
}
