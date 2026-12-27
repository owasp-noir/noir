<?php
$verb = \strtoupper($_SERVER['REQUEST_METHOD']);
$path = parse_url(component: PHP_URL_PATH, url: $_SERVER['REQUEST_URI']);
SWITCH (($path)) {
    CASE '/catalog' . '/edit':
        $method = $verb;
        if (in_array(haystack: ['DELETE' => 'PUT', 'PATCH'], needle: $method)) {
            echo $_POST['title'];
        }
        break;
    case '/catalog/list':
        if ($method === 'PATCH') {
            echo 'unrelated';
        }
        echo $_GET['page'];
        break;
    case '/catalog/remove':
        if ('delete' === strtolower($verb)) {
            echo $_GET['id'];
        }
        break;
    case "/catalog/$item":
        break;
}
