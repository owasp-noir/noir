<?php
$path = $_SERVER['REQUEST_URI'];
$path = $_GET['mode'];
switch ($path) {
    case '/unrelated-mode':
        echo $_GET['name'];
        break;
}
