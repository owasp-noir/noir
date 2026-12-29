<?php

namespace Symfony\Component\Routing\Loader\Configurator;

use App\Controller\ConfController;

return Routes::config([
    'shop' => ['resource' => '../../src/Shop/', 'type' => 'attribute', 'prefix' => '/shop', 'name_prefix' => 'shop_'],
    'api_v2' => [
        'resource' => ['path' => '../../src/Api/', 'namespace' => 'App\Api'],
        'type' => 'attribute',
        'prefix' => '/api/v2',
    ],
    // config/routes/fluent.php, read later, takes this name.
    'moved' => ['path' => '/moved-old', 'methods' => ['GET']],
    'ping' => ['path' => '/ping', 'controller' => [ConfController::class, 'show'], 'methods' => ['GET', 'POST']],
    'feed' => ['path' => '/feed.{format}', 'controller' => ConfController::class.'::show', 'defaults' => ['format' => 'rss']],
]);
