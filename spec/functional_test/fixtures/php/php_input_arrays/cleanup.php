<?php
$_POST['defaults'][$_GET['index']] = true;
unset($_POST['removed'], $_COOKIE['old']);
$_POST['local'][] = 'value';
