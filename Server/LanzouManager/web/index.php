<?php
declare(strict_types=1);

const LZ_MAX_UPLOAD_BYTES = 104857600; // Normal 100 MB path; do not bypass Lanzou limits.
const LZ_PC = 'https://pc.woozooo.com';
const LZ_PUBLIC_HOST = 'seal.mjorb.eu.cc';
const LZ_USER_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

$https = (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') || (($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https');
if (!$https && !in_array($_SERVER['HTTP_HOST'] ?? '', ['localhost', '127.0.0.1'], true)) {
    header('Location: https://' . LZ_PUBLIC_HOST . ($_SERVER['REQUEST_URI'] ?? '/lanzou/'), true, 301);
    exit;
}
session_name('seal_lanzou_manager');
ini_set('session.use_strict_mode', '1');
ini_set('session.use_only_cookies', '1');
session_set_cookie_params(['lifetime'=>0, 'path'=>'/lanzou/', 'secure'=>$https, 'httponly'=>true, 'samesite'=>'Strict']);
session_start();

function cfg(): ?array {
    $path = __DIR__ . '/private/config.php';
    if (!is_file($path)) return null;
    if (!defined('SEAL_LANZOU_MANAGER')) define('SEAL_LANZOU_MANAGER', true);
    $value = require $path;
    return is_array($value) && isset($value['admin_hash']) ? $value : null;
}
function csrf(): string {
    if (empty($_SESSION['csrf'])) $_SESSION['csrf'] = bin2hex(random_bytes(32));
    return (string)$_SESSION['csrf'];
}
function requireCsrf(): void {
    $token = (string)($_POST['_csrf'] ?? '');
    if ($token === '' || !hash_equals(csrf(), $token)) throw new RuntimeException('页面已过期，请刷新后重试。');
}
function h(string $text): string { return htmlspecialchars($text, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8'); }
function flash(string $message, bool $ok = false): void { $_SESSION['flash'] = ['message'=>$message, 'ok'=>$ok]; }
function cookieHeader(): string {
    $pairs = [];
    foreach (($_SESSION['lz_cookies'] ?? []) as $name=>$value) $pairs[] = $name . '=' . $value;
    return implode('; ', $pairs);
}
function parseCookieHeader(string $header): array {
    if ($header === '' || strlen($header) > 8192 || preg_match('/[\r\n\x00-\x1f\x7f]/', $header)) throw new RuntimeException('请粘贴有效的蓝奏云登录 Cookie。');
    $cookies=[];
    foreach (explode(';', $header) as $part) {
        $pair=explode('=',trim($part),2);
        if (count($pair)!==2) continue;
        [$name,$value]=$pair; $name=trim($name); $value=trim($value);
        if (!preg_match('/^[A-Za-z0-9_-]{1,128}$/',$name) || !preg_match('/^[\x21-\x3A\x3C-\x7E]*$/',$value)) continue;
        $cookies[$name]=$value;
        if (count($cookies)>100) throw new RuntimeException('Cookie 项过多，请只粘贴蓝奏云网站的 Cookie。');
    }
    if (empty($cookies['ylogin'])) throw new RuntimeException('Cookie 中没有找到 ylogin。请确认复制的是 pc.woozooo.com 的登录态 Cookie。');
    return $cookies;
}
function captureCookie(string $line): int {
    if (stripos($line, 'Set-Cookie:') === 0) {
        $pair = trim(explode(';', trim(substr($line, 11)), 2)[0]);
        $parts = explode('=', $pair, 2);
        if (count($parts) === 2 && preg_match('/^[A-Za-z0-9_-]{1,128}$/', $parts[0]) && preg_match('/^[\x21-\x3A\x3C-\x7E]*$/', $parts[1])) $_SESSION['lz_cookies'][$parts[0]] = $parts[1];
    }
    return strlen($line);
}
function lzRequest(string $url, string $method='GET', array|string|null $data=null, bool $multipart=false, bool $mobile=false): string {
    if (!function_exists('curl_init')) throw new RuntimeException('服务器 PHP 未启用 cURL 扩展。');
    $ch = curl_init($url);
    $headers = ['Accept: */*', 'Accept-Language: zh-CN,zh;q=0.9,en;q=0.6', 'Referer: ' . LZ_PC . '/mydisk.php'];
    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER=>true, CURLOPT_FOLLOWLOCATION=>true, CURLOPT_MAXREDIRS=>5,
        CURLOPT_REDIR_PROTOCOLS=>CURLPROTO_HTTPS,
        CURLOPT_CONNECTTIMEOUT=>20, CURLOPT_TIMEOUT=>($url === LZ_PC.'/fileup.php' ? 3600 : 90),
        CURLOPT_SSL_VERIFYPEER=>true, CURLOPT_SSL_VERIFYHOST=>2, CURLOPT_ENCODING=>'',
        CURLOPT_USERAGENT=>$mobile ? 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36' : LZ_USER_AGENT,
        CURLOPT_HTTPHEADER=>$headers, CURLOPT_HEADERFUNCTION=>'captureCookie',
    ]);
    if (cookieHeader() !== '') curl_setopt($ch, CURLOPT_COOKIE, cookieHeader());
    if ($method === 'POST') {
        curl_setopt($ch, CURLOPT_POST, true);
        if (!$multipart && is_array($data)) {
            curl_setopt($ch, CURLOPT_POSTFIELDS, http_build_query($data));
            $headers[] = 'Content-Type: application/x-www-form-urlencoded';
            curl_setopt($ch, CURLOPT_HTTPHEADER, $headers);
        } else curl_setopt($ch, CURLOPT_POSTFIELDS, $data);
    }
    $body = curl_exec($ch); $error = curl_error($ch); $status = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE); curl_close($ch);
    if ($body === false) throw new RuntimeException('连接蓝奏云失败：' . ($error !== '' ? $error : '网络请求未完成。'));
    if ($status >= 400) throw new RuntimeException('蓝奏云返回 HTTP ' . $status . '，请稍后重试。');
    return (string)$body;
}
function lzPost(string $url, array $data): array {
    $json = json_decode(lzRequest($url, 'POST', $data), true);
    if (!is_array($json)) throw new RuntimeException('蓝奏云返回数据异常，登录状态可能已失效。');
    return $json;
}
function lzUid(): string {
    $uid = (string)($_SESSION['lz_cookies']['ylogin'] ?? '');
    if ($uid === '') throw new RuntimeException('蓝奏云会话已失效，请重新登录。');
    return $uid;
}
function lzListing(int $folderId): array {
    lzUid();
    $dirs = lzPost(LZ_PC . '/doupload.php?uid=' . rawurlencode(lzUid()), ['task'=>'47', 'folder_id'=>(string)$folderId]);
    if (isset($dirs['zt']) && (int)$dirs['zt'] !== 1) throw new RuntimeException('登录态无效或已过期，请重新登录蓝奏云并导入 Cookie。');
    $folders = [];
    $folderRows=is_array($dirs['text'] ?? null) ? $dirs['text'] : (is_array($dirs['info'] ?? null) ? $dirs['info'] : []);
    foreach ($folderRows as $row) if (is_array($row)) {
        $folderId=$row['fol_id'] ?? $row['folder_id'] ?? null;
        if ($folderId===null) continue;
        $folders[] = ['id'=>(int)$folderId, 'name'=>html_entity_decode((string)($row['name'] ?? $row['folder_name'] ?? ''), ENT_QUOTES|ENT_HTML5, 'UTF-8')];
    }
    $files = [];
    for ($page=1; $page<=100; $page++) {
        $response = lzPost(LZ_PC . '/doupload.php', ['task'=>'5', 'folder_id'=>(string)$folderId, 'pg'=>(string)$page]);
        if (isset($response['zt']) && (int)$response['zt'] !== 1) throw new RuntimeException('登录态无效或已过期，请重新登录蓝奏云并导入 Cookie。');
        $info=$response['info'] ?? null;
        if ($info===0 || $info==='0') break;
        $rows=is_array($response['text'] ?? null) ? $response['text'] : (is_array($info) ? $info : null);
        if ($rows===null) throw new RuntimeException('蓝奏云文件列表格式异常，请重新登录后再试。');
        foreach ($rows as $row) if (is_array($row) && (isset($row['id']) || isset($row['file_id']))) {
            $files[] = [
                'id'=>(int)($row['id'] ?? $row['file_id']),
                'name'=>html_entity_decode((string)($row['name_all'] ?? $row['name'] ?? $row['file_name'] ?? ''), ENT_QUOTES|ENT_HTML5, 'UTF-8'),
                'time'=>(string)($row['time'] ?? ''), 'size'=>(string)($row['size'] ?? ''),
            ];
        }
        if (is_array($info) && !is_array($response['text'] ?? null)) break;
    }
    return ['folders'=>$folders, 'files'=>$files];
}

$config = cfg();
if ($config !== null && $_SERVER['REQUEST_METHOD'] === 'POST') {
    $action = (string)($_POST['action'] ?? '');
    try {
        requireCsrf();
        if ($action === 'manager_login') {
            $now=time();
            if (!isset($_SESSION['attempt_window']) || $now-(int)$_SESSION['attempt_window']>900) { $_SESSION['attempt_window']=$now; $_SESSION['attempts']=0; }
            if ((int)($_SESSION['attempts'] ?? 0)>=8) throw new RuntimeException('尝试次数过多，请等待 15 分钟后重试。');
            $password=(string)($_POST['password'] ?? '');
            if (strlen($password)>128 || !password_verify($password, (string)$config['admin_hash'])) { $_SESSION['attempts']=(int)($_SESSION['attempts'] ?? 0)+1; throw new RuntimeException('管理密码不正确。'); }
            session_regenerate_id(true); $_SESSION['manager_authenticated']=true; $_SESSION['csrf']=bin2hex(random_bytes(32)); $_SESSION['attempts']=0;
            header('Location: ./'); exit;
        }
        if (empty($_SESSION['manager_authenticated'])) throw new RuntimeException('请先登录文件管理器。');
        if ($action === 'manager_logout') { $_SESSION=[]; session_destroy(); setcookie(session_name(), '', ['expires'=>time()-3600,'path'=>'/lanzou/','secure'=>$https,'httponly'=>true,'samesite'=>'Strict']); header('Location: ./'); exit; }
        if ($action === 'lanzou_login') {
            $cookies=parseCookieHeader((string)($_POST['cookie'] ?? ''));
            session_regenerate_id(true); $_SESSION['lz_cookies']=$cookies; $_SESSION['folder_stack']=[['id'=>-1,'name'=>'我的文件']];
            try { lzListing(-1); }
            catch (Throwable $error) { unset($_SESSION['lz_cookies']); throw new RuntimeException('无法读取此蓝奏云登录态：' . $error->getMessage()); }
            $label=trim((string)($_POST['account_label'] ?? ''));
            $_SESSION['lz_account_hint']=$label!=='' ? substr($label,0,80) : '已登录账号'; flash('已连接蓝奏云。',true);
        } elseif ($action === 'lanzou_logout') {
            unset($_SESSION['lz_cookies'],$_SESSION['lz_account_hint'],$_SESSION['folder_stack']); flash('已退出蓝奏云。',true);
        } elseif ($action === 'enter_folder') {
            $id=filter_var($_POST['folder_id'] ?? null,FILTER_VALIDATE_INT); $name=trim((string)($_POST['folder_name'] ?? ''));
            if ($id===false || $id<0 || $name==='') throw new RuntimeException('文件夹信息无效。');
            $stack=$_SESSION['folder_stack'] ?? [['id'=>-1,'name'=>'我的文件']]; $stack[]=['id'=>$id,'name'=>substr($name,0,240)]; $_SESSION['folder_stack']=$stack;
        } elseif ($action === 'go_parent') {
            $stack=$_SESSION['folder_stack'] ?? [['id'=>-1,'name'=>'我的文件']]; if (count($stack)>1) array_pop($stack); $_SESSION['folder_stack']=$stack;
        } elseif ($action === 'upload') {
            $upload=$_FILES['ipa'] ?? null; $stack=$_SESSION['folder_stack'] ?? [['id'=>-1,'name'=>'我的文件']]; $folderId=(int)$stack[count($stack)-1]['id'];
            if (!is_array($upload) || (int)($upload['error'] ?? UPLOAD_ERR_NO_FILE)!==UPLOAD_ERR_OK) {
                $code=(int)($upload['error'] ?? UPLOAD_ERR_NO_FILE);
                throw new RuntimeException(($code===UPLOAD_ERR_INI_SIZE || $code===UPLOAD_ERR_FORM_SIZE) ? '服务器上传上限不足，请调高 PHP upload_max_filesize 和 post_max_size。' : '未能接收 IPA 文件，请检查文件大小和网络后重试。');
            }
            $name=basename((string)$upload['name']); $size=(int)$upload['size'];
            if ($size<=0 || $size>LZ_MAX_UPLOAD_BYTES) throw new RuntimeException('仅支持 100 MB 以内的 IPA 文件。');
            if (strtolower(pathinfo($name,PATHINFO_EXTENSION))!=='ipa' || preg_match('/[\x00-\x1f\x7f]/',$name)) throw new RuntimeException('请选择 .ipa 文件。');
            $listing=lzListing($folderId);
            foreach ($listing['files'] as $existing) if (strcasecmp($existing['name'],$name)===0) throw new RuntimeException('当前文件夹已有同名文件。请先修改本地 IPA 文件名，避免覆盖旧包。');
            $form=['task'=>'1','vie'=>'2','ve'=>'2','id'=>'WU_FILE_0','folder_id_bb_n'=>(string)$folderId,'name'=>$name,
                'upload_file'=>new CURLFile((string)$upload['tmp_name'],'application/octet-stream',$name)];
            $reply=json_decode(lzRequest(LZ_PC.'/fileup.php','POST',$form,true),true);
            if (!is_array($reply) || (int)($reply['zt'] ?? 0)!==1) throw new RuntimeException('蓝奏云未确认上传成功。请先刷新列表确认文件是否存在，再决定是否重传。');
            flash('IPA 已上传到蓝奏云。',true);
        }
    } catch (Throwable $error) { flash($error->getMessage()); }
    header('Location: ./'); exit;
}

header('X-Content-Type-Options: nosniff'); header('X-Frame-Options: DENY'); header('Referrer-Policy: same-origin'); header('Cache-Control: no-store, private');
$manager=(bool)($_SESSION['manager_authenticated'] ?? false); $connected=$manager && !empty($_SESSION['lz_cookies']['ylogin']);
$stack=$_SESSION['folder_stack'] ?? [['id'=>-1,'name'=>'我的文件']]; $current=$stack[count($stack)-1]; $listing=null; $listingError='';
if ($connected) { try { $listing=lzListing((int)$current['id']); } catch (Throwable $error) { $listingError=$error->getMessage(); } }
$notice=$_SESSION['flash'] ?? null; unset($_SESSION['flash']); $token=csrf();
?>
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex,nofollow,noarchive"><title>蓝奏云文件管理</title>
<style>
*{box-sizing:border-box} :root{color-scheme:light;--blue:#1688f8;--blue-dark:#096dd9;--ink:#182230;--muted:#738095;--line:#e6ebf2;--panel:#fff;--bg:#f4f7fb}
body{margin:0;background:radial-gradient(ellipse at 50% -180px,#e4f1ff 0,transparent 600px),var(--bg);color:var(--ink);font:15px/1.55 -apple-system,BlinkMacSystemFont,"Helvetica Neue",Arial,"PingFang SC","Microsoft YaHei",sans-serif}
.top{height:76px;border-bottom:1px solid #e8edf4;background:#ffffffd9;backdrop-filter:blur(14px);display:flex;align-items:center;justify-content:space-between;padding:0 max(24px,calc((100vw - 1040px)/2))}.brand{display:flex;align-items:center;gap:12px;font-size:16px;font-weight:700;letter-spacing:.1px}.logo{width:38px;height:38px;border-radius:12px;background:linear-gradient(145deg,#44b9ff,#1479ed);display:grid;place-items:center;color:white;font-weight:800;font-size:20px;box-shadow:0 5px 14px #1688f82c}.sub{font-size:11px;font-weight:500;color:#91a0b3;letter-spacing:.3px;margin-top:1px}.small{font-size:12px}.muted{color:var(--muted)}
.main{width:min(940px,calc(100% - 32px));margin:48px auto 80px}.card{background:var(--panel);border:1px solid var(--line);border-radius:20px;box-shadow:0 14px 42px #17375e0a;padding:28px}.login{width:min(540px,100%);margin:7vh auto 0;padding:34px 36px}.login h1{font-size:25px;line-height:1.3;letter-spacing:-.3px;margin:0 0 7px}.login>p.muted{margin:0 0 24px;font-size:14px}
.field{display:flex;flex-direction:column;gap:8px;margin:18px 0}.field label{font-size:13px;font-weight:650;color:#38465a}.field input,.field textarea{width:100%;border:1px solid #dfe6ef;border-radius:12px;background:#fbfcfe;padding:12px 14px;color:var(--ink);font:inherit;outline:none;transition:border-color .15s,box-shadow .15s,background .15s}.field input{height:48px}.field textarea{min-height:128px;resize:vertical;font:13px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace}.field input:focus,.field textarea:focus{border-color:var(--blue);background:#fff;box-shadow:0 0 0 4px #1688f81a}.field input::placeholder,.field textarea::placeholder{color:#a5afbd}
.btn{min-height:44px;padding:0 17px;border:1px solid #dce4ee;border-radius:11px;background:#fff;color:#35445a;font:inherit;font-weight:600;cursor:pointer;transition:background .15s,border-color .15s,transform .15s}.btn:hover{background:#f6f9fd;border-color:#cbd8e8}.btn:active{transform:translateY(1px)}.btn.primary{background:linear-gradient(180deg,#2498ff,#147fee);border-color:#1688f8;color:white;box-shadow:0 6px 16px #1688f82b}.btn.primary:hover{background:linear-gradient(180deg,#188bef,#0c73df)}.btn:disabled{opacity:.55;cursor:wait;transform:none}.full{width:100%;min-height:48px}
.notice{margin:18px 0 0;padding:14px 16px;border:1px solid #e6edf5;border-radius:13px;background:#f8fafd;color:#66758a;font-size:13px;line-height:1.7}.notice a{color:var(--blue-dark);font-weight:600;text-decoration:none}.notice a:hover{text-decoration:underline}.notice li{padding-left:3px;margin:5px 0}.notice code{padding:2px 5px;border-radius:5px;background:#eef3f9;color:#38506e;font-size:12px}.message{margin:0 0 18px;padding:11px 14px;border:1px solid #ffd9d5;border-radius:11px;background:#fff6f5;color:#b33d32;font-size:13px}.message.ok{border-color:#c8edda;background:#f2fbf6;color:#23804e}
.head{display:flex;align-items:center;justify-content:space-between;gap:20px;margin:0 0 22px}.head h1{font-size:26px;line-height:1.25;letter-spacing:-.4px;margin:0 0 4px}.right,.actions{display:flex;align-items:center;gap:10px;flex-wrap:wrap}.right form,.actions form{margin:0}.badge{display:inline-flex;align-items:center;gap:7px;padding:8px 12px;border-radius:999px;background:#eef9f2;color:#27834e;font-size:12px;font-weight:650}.badge:first-letter{color:#28b463}.bar{display:flex;align-items:center;justify-content:space-between;gap:18px;padding:0 0 20px;border-bottom:1px solid var(--line)}.crumb{display:flex;align-items:center;gap:9px;flex-wrap:wrap;color:#9aa6b5;font-size:13px}.crumb b{color:#3d4b60;font-weight:600}.linkbtn{padding:0;border:0;background:none;color:var(--blue-dark);font:inherit;font-weight:600;cursor:pointer}.linkbtn:hover{text-decoration:underline}.fileinput{position:absolute;width:1px;height:1px;opacity:0;pointer-events:none}
.tablehead,.item{display:grid;grid-template-columns:minmax(0,1fr) 150px 170px;align-items:center;gap:18px}.tablehead{padding:17px 14px 10px;color:#94a0b0;font-size:12px}.item{min-height:60px;padding:11px 14px;border-top:1px solid #f0f3f7}.item:hover{background:#f9fbfe}.namecell{min-width:0;display:flex;align-items:center;gap:11px}.icon{flex:none;display:grid;place-items:center;width:32px;height:32px;border-radius:10px;background:#eef6ff;color:#197fe8;font-size:10px;font-weight:800}.icon.folder{background:#fff5e8;font-size:16px}.filename{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:#28364a;font-size:14px}.meta{color:#7d8999;font-size:13px}.size,.date{text-align:right}.empty{display:flex;flex-direction:column;align-items:center;justify-content:center;min-height:190px;color:#8693a4;text-align:center;font-size:13px}.empty strong{color:#35445a;font-size:15px;margin-bottom:6px}.note{margin:17px 2px 0;color:#8a96a6;font-size:12px;line-height:1.6}.upload-progress{width:min(360px,100%);font-size:12px;color:#5e6a7a}.progress-track{height:6px;background:#e8eef6;border-radius:99px;overflow:hidden;margin-top:6px}.progress-track div{height:100%;width:0;background:var(--blue);transition:width .15s linear}
@media(max-width:640px){.top{height:66px;padding:0 16px}.main{width:calc(100% - 24px);margin:25px auto 50px}.login{margin:5vh auto 0;padding:25px 20px;border-radius:17px}.login h1{font-size:22px}.card{padding:20px 16px;border-radius:17px}.head{align-items:flex-start;flex-direction:column}.head h1{font-size:23px}.right{width:100%}.right form{flex:1}.right .btn{width:100%}.bar{align-items:stretch;flex-direction:column}.actions{align-items:stretch;flex-direction:column}.actions .btn{width:100%}.upload-progress{width:100%}.tablehead,.item{grid-template-columns:minmax(0,1fr) 78px}.tablehead span:nth-child(3),.item .date{display:none}.size,.date{text-align:right}.item{gap:10px;padding:10px 6px}.filename{font-size:13px}.icon{width:29px;height:29px}.notice{font-size:12px;padding:12px}.right{gap:7px}}
</style></head><body>
<header class="top"><div class="brand"><span class="logo">S</span><span>Seal<div class="sub">蓝奏云文件管理</div></span></div><div class="small muted">个人私有空间</div></header><main class="main">
<?php if ($config===null): ?>
<section class="card login"><h1>尚未初始化</h1><p class="muted">首次使用需要设置独立的管理密码。</p><a class="btn primary full" style="display:grid;place-items:center;text-decoration:none" href="setup.php">设置管理密码</a><p class="notice">请通过 HTTPS 访问。蓝奏云密码不会被本管理器收集；连接时使用官网登录 Cookie。</p></section>
<?php elseif (!$manager): ?>
<section class="card login"><h1>登录文件管理器</h1><p class="muted">此页面只供你本人使用。</p><?php if ($notice): ?><div class="message <?= !empty($notice['ok'])?'ok':'' ?>"><?= h((string)$notice['message']) ?></div><?php endif; ?><form method="post"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="manager_login"><div class="field"><label for="password">管理密码</label><input id="password" name="password" type="password" autocomplete="current-password" required></div><button class="btn primary full">登录</button></form><p class="notice">蓝奏云密码不会保存在本机网页或服务器文件中；登录后仅在服务器会话中保留必要的登录 Cookie。</p></section>
<?php elseif (!$connected): ?>
<section class="card login"><h1>连接蓝奏云</h1><p class="muted">先在蓝奏云官网登录，再导入当前登录态。</p><?php if ($notice): ?><div class="message <?= !empty($notice['ok'])?'ok':'' ?>"><?= h((string)$notice['message']) ?></div><?php endif; ?><ol class="notice"><li>在同一台电脑的新标签页打开 <a href="https://pc.woozooo.com" target="_blank" rel="noopener">蓝奏云网页版</a> 并登录。</li><li>打开浏览器开发者工具的“网络”，刷新蓝奏云页面，点开 <code>mydisk.php</code> 请求，在“请求标头”中复制完整 <code>Cookie</code> 值。</li><li>回到此页粘贴 Cookie。它等同登录凭证，不要发给任何人，也不要贴到聊天中。</li></ol><form method="post"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="lanzou_login"><div class="field"><label for="account_label">账号备注（可选）</label><input id="account_label" name="account_label" autocomplete="off" maxlength="80" placeholder="例如：我的蓝奏云"></div><div class="field"><label for="cookie">蓝奏云登录 Cookie</label><textarea id="cookie" name="cookie" rows="5" autocomplete="off" autocapitalize="off" spellcheck="false" required placeholder="ylogin=…; 其他Cookie名=…"></textarea></div><button class="btn primary full">验证并连接</button></form><p class="notice">Cookie 只保存在服务器临时登录会话中，退出蓝奏云或管理器后清除。蓝奏云网页接口可能变化；连接失败时请先重新登录官网并复制新的 Cookie。</p></section>
<?php else: ?>
<div class="head"><div><h1>我的文件</h1><div class="small muted">已连接账号 <?= h((string)($_SESSION['lz_account_hint'] ?? '')) ?></div></div><div class="right"><span class="badge">● 已连接</span><form method="post"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="lanzou_logout"><button class="btn">退出蓝奏云</button></form><form method="post"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="manager_logout"><button class="btn">退出管理器</button></form></div></div>
<?php if ($notice): ?><div class="message <?= !empty($notice['ok'])?'ok':'' ?>"><?= h((string)$notice['message']) ?></div><?php endif; ?>
<section class="card"><div class="bar"><div class="crumb"><form method="post"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="go_parent"><button class="linkbtn">↑ 返回上级</button></form><span>/</span><?php foreach ($stack as $i=>$part): ?><?php if ($i>0): ?><span>/</span><?php endif; ?><b><?= h((string)$part['name']) ?></b><?php endforeach; ?></div><div class="actions"><form method="post" enctype="multipart/form-data" id="uploadForm"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="upload"><input class="fileinput" id="ipa" name="ipa" type="file" accept=".ipa" required><button class="btn primary" id="uploadButton">上传 IPA</button></form><div id="uploadProgress" class="upload-progress" hidden><div id="uploadProgressText">准备上传…</div><div class="progress-track"><div id="uploadProgressBar"></div></div></div></div></div>
<div class="tablehead"><span>名称</span><span>大小</span><span>修改时间</span></div>
<?php if ($listingError!==''): ?><div class="empty"><strong>读取失败</strong><?= h($listingError) ?></div><?php elseif (!$listing || (!$listing['folders'] && !$listing['files'])): ?><div class="empty"><strong>此文件夹为空</strong>选择 IPA 文件后，可以上传到当前文件夹。</div><?php else: ?>
<?php foreach ($listing['folders'] as $folder): ?><div class="item"><div class="namecell"><span class="icon folder">📁</span><form method="post"><input type="hidden" name="_csrf" value="<?= h($token) ?>"><input type="hidden" name="action" value="enter_folder"><input type="hidden" name="folder_id" value="<?= (int)$folder['id'] ?>"><input type="hidden" name="folder_name" value="<?= h($folder['name']) ?>"><button class="linkbtn filename"><?= h($folder['name']) ?></button></form></div><span class="meta size">文件夹</span><span class="meta date">—</span></div><?php endforeach; ?>
<?php foreach ($listing['files'] as $file): ?><div class="item"><div class="namecell"><span class="icon">IPA</span><span class="filename"><?= h($file['name']) ?></span></div><span class="meta size"><?= h($file['size']) ?></span><span class="meta date"><?= h($file['time']) ?></span></div><?php endforeach; ?>
<?php endif; ?><div class="note">仅显示当前目录；本管理器只提供浏览和 IPA 上传，不会覆盖同名文件，也不提供删除操作。单个文件最大 100 MB。</div></section>
<?php endif; ?>
</main><script>
const form=document.getElementById('uploadForm');
if(form) form.addEventListener('submit',event=>{
  event.preventDefault();
  const button=document.getElementById('uploadButton'), file=document.getElementById('ipa').files[0];
  if(!file) return;
  button.disabled=true;
  const progress=document.getElementById('uploadProgress'), label=document.getElementById('uploadProgressText'), bar=document.getElementById('uploadProgressBar');
  progress.hidden=false;
  label.textContent='正在上传到服务器… 0%';
  const request=new XMLHttpRequest();
  request.open('POST',form.action || window.location.href,true);
  request.upload.addEventListener('progress',event=>{
    if(event.lengthComputable){const percent=Math.min(100,Math.floor(event.loaded/event.total*100));bar.style.width=percent+'%';label.textContent=percent<100?'正在上传到服务器… '+percent+'%':'文件已传到服务器，正在保存到蓝奏云…';}
  });
  request.addEventListener('load',()=>{window.location.reload();});
  request.addEventListener('error',()=>{label.textContent='连接中断，请刷新列表确认文件是否已上传。';button.disabled=false;button.textContent='重新上传';});
  request.addEventListener('timeout',()=>{label.textContent='等待时间较长，请勿重复提交；刷新列表确认上传结果。';button.disabled=false;button.textContent='刷新后重试';});
  request.timeout=0;
  request.send(new FormData(form));
});
</script></body></html>
