<?php

namespace Symfony\Component\Routing\Loader\Configurator;

return Routes::config([
    'nested_php' => ['path' => '/php', 'methods' => ['GET']],
    'nested_yaml' => ['resource' => 'more.yaml', 'prefix' => '/mid'],
    'nested_dir' => ['resource' => '../../src/Deep/', 'type' => 'attribute', 'prefix' => '/deep'],
]);
