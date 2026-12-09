<?php
$page = $_GET['page'];
$sort = filter_input(INPUT_GET, "sort.{$direction}");
$price = $_GET['price$code'];
$escapedPrice = $_GET["price\$escaped"];
$escapedFilter = filter_input(INPUT_GET, "sort\$mode");
$itemId = $_POST['item_id'];
$dynamic = $_POST["items.{$category}"];
$validation = filter_input(INPUT_POST, "validation.{$field}");
$literal = filter_input(INPUT_POST, 'validation.$literal');
$header = $_SERVER['HTTP_X_TOKEN'];
$dynamic_header = $_SERVER["HTTP_{$headerName}"];
$avatar = $_FILES['avatar'];
$upload = $_FILES["upload_{$id}"];
