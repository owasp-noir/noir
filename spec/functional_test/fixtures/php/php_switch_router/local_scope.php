<?php
function unused_path() {
    $path = $_SERVER['REQUEST_URI'];
}

$path = $_GET['action'];
switch ($path) {
    case '/unrelated-action':
        echo $_GET['name'];
        break;
}
