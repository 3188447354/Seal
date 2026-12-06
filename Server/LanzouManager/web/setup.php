<?php
declare(strict_types=1);
$https = (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') || (($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https');
if (!$https && !in_array($_SERVER['HTTP_HOST'] ?? '', ['localhost', '127.0.0.1'], true)) {
    header('Location: https://seal.mjorb.eu.cc' . ($_SERVER['REQUEST_URI'] ?? '/lanzou/setup.php'), true, 301);
    exit;
}
session_name('seal_lanzou_manager');
ini_set('session.use_strict_mode', '1');
ini_set('session.use_only_cookies', '1');
session_set_cookie_params(['lifetime'=>0, 'path'=>'/lanzou/', 'secure'=>$https, 'httponly'=>true, 'samesite'=>'Strict']);
session_start();
$configPath=__DIR__.'/private/config.php';
if (is_file($configPath)) { header('Location: ./'); exit; }
if (!defined('SEAL_LANZOU_MANAGER')) define('SEAL_LANZOU_MANAGER', true);
$keyPath=__DIR__.'/private/setup-key.php';
$setupKey=is_file($keyPath) ? require $keyPath : null;
if (empty($_SESSION['setup_csrf'])) $_SESSION['setup_csrf']=bin2hex(random_bytes(32));
$error='';
if ($_SERVER['REQUEST_METHOD']==='POST') {
    $sent=(string)($_POST['_csrf'] ?? '');
    if ($sent==='' || !hash_equals((string)$_SESSION['setup_csrf'],$sent)) $error='页面已过期，请刷新后重试。';
    elseif (!is_string($setupKey) || $setupKey==='') $error='未找到一次性设置密钥。请检查上传的 private/setup-key.php 文件。';
    elseif (!hash_equals($setupKey,(string)($_POST['setup_key'] ?? ''))) $error='一次性设置密钥不正确。';
    else {
        $password=(string)($_POST['password'] ?? ''); $confirm=(string)($_POST['confirm'] ?? '');
        if (strlen($password)<12 || strlen($password)>128) $error='管理密码长度需要为 12 至 128 个字符。';
        elseif (!hash_equals($password,$confirm)) $error='两次输入的管理密码不一致。';
        else {
            $contents="<?php\ndeclare(strict_types=1);\nif (!defined('SEAL_LANZOU_MANAGER')) { http_response_code(404); exit; }\nreturn " . var_export(['admin_hash'=>password_hash($password,PASSWORD_DEFAULT)],true) . ";\n";
            if (file_put_contents($configPath,$contents,LOCK_EX)===false) $error='无法写入服务器私有配置，请检查 private 文件夹权限。';
            else {
                @chmod($configPath,0600); @unlink($keyPath);
                session_regenerate_id(true); $_SESSION['manager_authenticated']=true; $_SESSION['csrf']=bin2hex(random_bytes(32));
                header('Location: ./'); exit;
            }
        }
    }
}
header('X-Content-Type-Options: nosniff'); header('X-Frame-Options: DENY'); header('Referrer-Policy: same-origin'); header('Cache-Control: no-store, private');
?>
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex,nofollow,noarchive"><title>初始化文件管理器</title>
<style>*{box-sizing:border-box}:root{--blue:#1688f8;--ink:#182230;--muted:#738095;--line:#e6ebf2}body{margin:0;min-height:100vh;background:radial-gradient(ellipse at 50% -180px,#e4f1ff 0,transparent 600px),#f4f7fb;color:var(--ink);font:15px/1.6 -apple-system,BlinkMacSystemFont,"Helvetica Neue",Arial,"PingFang SC","Microsoft YaHei",sans-serif}.top{height:76px;border-bottom:1px solid #e8edf4;background:#ffffffd9;display:flex;align-items:center;padding:0 max(24px,calc((100vw - 1040px)/2))}.brand{display:flex;align-items:center;gap:12px;font-weight:700}.logo{width:38px;height:38px;border-radius:12px;background:linear-gradient(145deg,#44b9ff,#1479ed);display:grid;place-items:center;color:#fff;font-size:20px;font-weight:800;box-shadow:0 5px 14px #1688f82c}.sub{font-size:11px;font-weight:500;color:#91a0b3;margin-top:1px}.card{width:min(500px,calc(100% - 28px));margin:7vh auto 50px;background:#fff;border:1px solid var(--line);border-radius:20px;padding:34px 36px;box-shadow:0 14px 42px #17375e0a}h1{font-size:25px;line-height:1.3;letter-spacing:-.3px;margin:0 0 7px}.muted{color:var(--muted);margin:0 0 22px}.field{display:flex;flex-direction:column;gap:8px;margin:17px 0}.field label{font-size:13px;font-weight:650;color:#38465a}.field input{width:100%;height:48px;border:1px solid #dfe6ef;border-radius:12px;background:#fbfcfe;padding:0 14px;font:inherit;outline:none;transition:border-color .15s,box-shadow .15s}.field input:focus{border-color:var(--blue);background:#fff;box-shadow:0 0 0 4px #1688f81a}.btn{min-height:48px;width:100%;border:1px solid var(--blue);border-radius:11px;background:linear-gradient(180deg,#2498ff,#147fee);color:#fff;font:inherit;font-weight:650;cursor:pointer;box-shadow:0 6px 16px #1688f82b}.btn:hover{background:linear-gradient(180deg,#188bef,#0c73df)}.notice{margin:18px 0 0;background:#f8fafd;border:1px solid #e6edf5;padding:13px 15px;border-radius:12px;color:#66758a;font-size:13px;line-height:1.7}.notice code{padding:2px 5px;border-radius:5px;background:#eef3f9;color:#38506e;font-size:12px}.error{color:#b33d32;background:#fff6f5;border:1px solid #ffd9d5;padding:10px 12px;border-radius:10px;margin:14px 0}@media(max-width:600px){.top{height:66px;padding:0 16px}.card{margin:5vh auto 32px;padding:26px 20px;border-radius:17px}h1{font-size:22px}}</style></head><body>
<header class="top"><div class="brand"><span class="logo">S</span><span>Seal<div class="sub">蓝奏云文件管理</div></span></div></header>
<main class="card"><h1>设置管理密码</h1><p class="muted">创建你自己的管理密码，用于打开个人文件管理器。</p>
<?php if ($error!==''): ?><p class="error"><?= htmlspecialchars($error,ENT_QUOTES|ENT_SUBSTITUTE,'UTF-8') ?></p><?php endif; ?>
<form method="post"><input type="hidden" name="_csrf" value="<?= htmlspecialchars((string)$_SESSION['setup_csrf'],ENT_QUOTES,'UTF-8') ?>"><div class="field"><label for="key">一次性设置密钥</label><input id="key" name="setup_key" autocomplete="off" required></div><div class="field"><label for="password">设置管理密码（至少 12 位）</label><input id="password" name="password" type="password" autocomplete="new-password" minlength="12" required></div><div class="field"><label for="confirm">再次输入管理密码</label><input id="confirm" name="confirm" type="password" autocomplete="new-password" minlength="12" required></div><button class="btn">保存并进入</button></form>
<p class="notice">一次性设置密钥保存在部署包的 <code>private/setup-key.php</code> 中。设置成功后，服务器会自动删除该密钥文件。</p></main></body></html>
