<?php
$path = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
switch ($path) {
    case '/first':
        echo $_GET['first'];
        // This case also executes the statements in the next case.
    case '/second':
        if ($_SERVER['REQUEST_METHOD'] === 'POST') {
            echo $_POST['id'] . $_GET['id'];
        }
        break;
    case '/discard-json':
        if ($_SERVER['REQUEST_METHOD'] === 'DELETE') {
            $body = json_decode(file_get_contents('php://input'), true);
            echo $body['reason'];
        }
        break;
    case '/query-explicit':
        if ($_SERVER['REQUEST_METHOD'] === 'QUERY') {
            echo $_GET['term'];
        }
        return;
    case '/literal-method':
        echo 'if ($_SERVER["REQUEST_METHOD"] === "POST")';
        break;
    case '/empty-last':
}
