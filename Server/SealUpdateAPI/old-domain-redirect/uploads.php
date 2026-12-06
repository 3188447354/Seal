<?php
declare(strict_types=1);

// Put this file in the web root for seal.mjorb.eu.cc.
$host = strtolower((string) ($_SERVER['HTTP_HOST'] ?? ''));
$method = $_SERVER['REQUEST_METHOD'] ?? '';
$action = $_GET['action'] ?? null;

if ($host !== 'seal.mjorb.eu.cc' || $action !== 'latest') {
    http_response_code(404);
    exit;
}

if ($method !== 'GET' && $method !== 'HEAD') {
    header('Allow: GET, HEAD');
    http_response_code(405);
    exit;
}

header('Location: https://zs.mjorb.eu.cc/uploads.php?action=latest', true, 301);
exit;
