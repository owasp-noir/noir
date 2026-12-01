<?php
// A front controller in a subdirectory: the case labels are matched against
// the request path, so they are reported as written, with no directory prefix.
$requestUri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
$requestMethod = $_SERVER['REQUEST_METHOD'];

switch ($requestUri) {
    case '/confirm/payment':
        if ($requestMethod === 'POST') {
            echo "confirm";
        }
        break;
    case '/callback-auth':
        if ($requestMethod === 'GET') {
            echo $_GET['code'];
        }
        break;
    default:
        http_response_code(404);
}
