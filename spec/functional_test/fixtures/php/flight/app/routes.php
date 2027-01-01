<?php

use App\Controllers\UserController as Users;
use flight\Engine;
use flight\net\Router;

/** @var Engine $app */
/** @var Router $router */
$router->group('/admin', function (Router $router) use ($app) {
    $router->get('/users', [Users::class, 'index']);
    $router->post('/users', 'App\Controllers\UserController->store')->addMiddleware(Auth::class);
    $router->put('/users/@id', 'App\Controllers\UserController::update');
    $router->get('/missing', [Missing::class, 'index']);
});

$app->route('GET /config', [ Users::class, 'config' ]);
$app->get('/config.path');
