<?php
filter_input_array(INPUT_POST, [
    'email' => ['filter' => FILTER_VALIDATE_EMAIL, 'options' => ['default' => '']],
    'name' => FILTER_DEFAULT,
]);
array_key_exists('photo', $_FILES);
echo $GLOBALS['_GET']['page'];
key_exists('HTTP_X_CLIENT', $_SERVER);
