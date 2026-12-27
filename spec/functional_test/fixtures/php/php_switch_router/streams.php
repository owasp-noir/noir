<?php
$example = '$verb = $_SERVER["REQUEST_METHOD"]';
switch ($_SERVER['PATH_INFO']) {
    case '/manual':
        if ($verb === 'POST') {
            echo 'Read php://input';
        }
        break;
    case '/handle':
        $stream = fopen('php://input', 'rb');
        break;
    case '/stream':
        echo file_get_contents('php://input');
        break;
}
