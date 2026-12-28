<?php
array_key_exists('theme', $_COOKIE);
switch ($_SERVER['PATH_INFO']) {
    case '/save':
        filter_input_array(type: INPUT_POST, options: ['title' => FILTER_DEFAULT]);
        break;
    case '/view':
        key_exists(array: $_GET, key: 'id');
        unset($_POST['internal']);
        break;
}
