<?php
// The switch subject is a query param, not the request path, so the file
// keeps its own endpoint.
$uri = $_SERVER['REQUEST_URI'];
switch ($_GET['action']) {
    case '/x':
        echo $_GET['y'];
        break;
}
