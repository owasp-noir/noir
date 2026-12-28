<?php
$method = $_SERVER['REQUEST_METHOD'];
switch ($_SERVER['PATH_INFO']) {
    case '/products':
        echo $_COOKIE['locale'];
        if ($method === 'GET') {
            echo $_GET['page'];
        } elseif ($method === 'POST') {
            $payload = json_decode(file_get_contents('php://input'), true);
            echo $payload['name'];
        }
        break;
    case '/settings':
        if (in_array($method, ['POST', 'PUT'], true)) {
            echo $_POST['name'];
        }
        if ('PATCH' === $method) {
            echo $_POST['enabled'];
        }
        break;
}

$body = json_decode(file_get_contents('php://input'), true);
switch ($_SERVER['PATH_INFO']) {
    case '/records':
        if ($method === 'GET') {
            $body = [];
            echo $_GET['id'];
        } elseif ($method === 'DELETE') {
            echo $body['reason'];
        }
        break;
}
