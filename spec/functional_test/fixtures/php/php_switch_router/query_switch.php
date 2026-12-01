<?php
switch (parse_url($_SERVER['REQUEST_URI'], PHP_URL_QUERY)) {
    case '/query-value':
        echo $_GET['needle'];
        break;
}
