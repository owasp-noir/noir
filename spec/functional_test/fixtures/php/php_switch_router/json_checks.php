<?php
$body = json_decode(file_get_contents('php://input'), true);
$method = $_SERVER['REQUEST_METHOD'];

switch ($_SERVER['PATH_INFO']) {
    case '/preferences':
        if ($method === 'PUT') {
            if (array_key_exists('theme', $body)) {
                $body['internal']['changed'] = true;
            }
            unset($body['temporary']);
        } elseif ($method === 'PATCH') {
            $settings = (object) $body;
            echo property_exists($settings, 'language');
        }
        break;
}
