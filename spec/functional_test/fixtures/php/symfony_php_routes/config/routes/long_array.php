<?php

use Symfony\Component\Routing\Loader\Configurator\Routes;

return Routes::config(array(
    'long' => array('path' => '/long'.'-array', 'methods' => array('GET', 'POST')),
    // Every routing file of a directory.
    'parts' => array('resource' => '../nested/parts/', 'type' => 'directory', 'prefix' => '/parts'),
    // A routing file at a prefix that is not readable.
    'hidden' => array('resource' => 'hidden/users.php', 'prefix' => $_ENV['PREFIX']),
));
