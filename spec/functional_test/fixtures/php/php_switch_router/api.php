<?php
// switch ($_SERVER['REQUEST_URI']) { case '/commented': break; }
$uri = $_SERVER['REQUEST_URI'] ?? '/';
$path = rtrim(parse_url($uri, PHP_URL_PATH), '/');
$method = strtoupper($_SERVER['REQUEST_METHOD']);
$token = $_SERVER['HTTP_X_API_TOKEN'];
$input = json_decode(file_get_contents('php://input'), true);

switch ($path) {
    // A negated check guards a 405 and is not the route's method.
    case '/orders/confirm':
        if ($method !== 'POST') {
            http_response_code(405);
            exit;
        }
        echo $input['orderId'] . $input['amount'];
        break;
    // Stacked labels share one body.
    case '/search':
    case '/find':
        echo $_GET['q'];
        break;
    case '/profile':
        if (in_array($method, ['PUT', 'PATCH'])) {
            echo $_POST['name'] . $_GET['id'];
        }
        break;
    case '/items':
        if ('GET' == $method) {
            echo $_GET['page'];
        } elseif ($method == 'DELETE') {
            echo 1;
        }
        break;
    // Labels that are not a literal path are not routes.
    case "/user/$id":
    case SOME_CONST:
        echo $_GET['never'];
        break;
    case '/health':
        echo "ok";
        break;
    default:
        http_response_code(404);
}

// Not the request path: left alone.
switch ($mode) {
    case '/not-a-route':
        break;
}
