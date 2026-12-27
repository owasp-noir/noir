<?php
$label = '한글';
$shared = json_decode(file_get_contents('php://input'), true);
switch ($_SERVER['PATH_INFO']) {
    case '/shared-json':
        echo $shared['order'];
        break;
    case '/local-json':
        $shared = [];
        echo $shared['config'];
        $item = json_decode(file_get_contents('php://input'));
        echo $item->title;
        break;
    case '/unrelated':
        echo $item->ignored, $later['ignored'];
        break;
    case '/aliased':
        $copy = $shared;
        echo $copy['page'];
        break;
    case '/fallthrough-json':
        $next = json_decode(file_get_contents('php://input'));
    case '/destination':
        echo $next->key;
        break;
}
$later = json_decode(file_get_contents('php://input'), true);
