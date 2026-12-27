<?php
$_POST['default'] = 1;
$service->filter_input(INPUT_POST, 'method');
$local = Demo\file_get_contents('php://input');
