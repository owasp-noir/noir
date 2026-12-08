<?php

require __DIR__ . '/vendor/autoload.php';

use Composer\InstalledVersions;
use Illuminate\Container\Container;
use Illuminate\Events\Dispatcher;
use Illuminate\Routing\Router;
use Illuminate\Support\Facades\Facade;

if (($argv[1] ?? null) === '--version') {
    echo InstalledVersions::getPrettyVersion('illuminate/routing'), PHP_EOL;
    exit;
}

$container = new Container();
$router = new Router(new Dispatcher($container), $container);
$container->instance('router', $router);
Facade::setFacadeApplication($container);
require __DIR__ . '/src/routes/web.php';

$rows = [];
foreach ($router->getRoutes() as $route) {
    foreach ($route->methods() as $method) {
        // A GET registration automatically includes HEAD. Keep HEAD in the
        // explicit all-methods registration produced by Route::any().
        if ($method === 'HEAD' && $route->methods() === ['GET', 'HEAD']) {
            continue;
        }
        $rows[] = ['method' => $method, 'path' => '/' . ltrim($route->uri(), '/')];
    }
}
usort($rows, fn ($a, $b) => [$a['path'], $a['method']] <=> [$b['path'], $b['method']]);
echo json_encode($rows, JSON_THROW_ON_ERROR), PHP_EOL;
