<?php
// A switch on the request path with no literal route keeps the file's own
// endpoint, as before.
$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
switch ($uri) {
    default:
        echo $_GET['page'];
}
