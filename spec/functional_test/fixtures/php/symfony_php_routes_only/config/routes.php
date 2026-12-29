<?php
namespace Symfony\Component\Routing\Loader\Configurator;

return Routes::config([
    'shop' => ['resource' => '../src/Controller/Shop/', 'type' => 'attribute', 'prefix' => '/shop'],
    'ping' => ['path' => '/ping', 'controller' => 'App\Controller\Shop\CartController::show', 'methods' => ['GET']],
    // An unreadable prefix: the controllers keep the path they declare.
    'env' => ['resource' => '../src/Controller/Env/', 'type' => 'attribute', 'prefix' => $_ENV['PREFIX']],
]);
