<?php
echo $_GET[/** key */ 'label'];
echo $_SERVER['CONTENT_TYPE'], $_SERVER['CONTENT_LENGTH'];
echo $_SERVER['REDIRECT_HTTP_HOST'], $_SERVER['HTTP_'];
if (FILTER_HAS_VAR(INPUT_POST, 'submit')) {
    echo \FILTER_INPUT(var_name: 'page', type: \INPUT_GET);
}
