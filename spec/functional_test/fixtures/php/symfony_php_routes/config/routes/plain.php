<?php

use App\Controller\ConfController;

return [
    'one' => ['path' => '/plain/one/{id<\d+>}', 'controller' => 'App\\Controller\\ConfController::show', 'methods' => 'GET'],
    'plain_local' => ['path' => ['en' => '/plain/about', 'nl' => '/plain/over'], 'methods' => ['GET']],
    // 'dead' => ['path' => '/dead-array', 'controller' => [ConfController::class, 'dead']],
    'twice_a' => ['resource' => '../../src/Twice/', 'type' => 'attribute', 'prefix' => '/t1', 'name_prefix' => 't1_'],
    'twice_b' => ['resource' => '../../src/Twice/', 'type' => 'attribute', 'prefix' => ['en' => '/t2', 'nl' => '/t2nl'], 'name_prefix' => 't2_'],
    'verbs' => ['resource' => '../../src/Verbs/', 'type' => 'attribute', 'prefix' => 'verbs', 'methods' => ['PATCH']],
    'dynamic' => ['path' => getenv('SOME_PATH'), 'controller' => [ConfController::class, 'dead']],
    'when@prod' => ['plain_when' => ['path' => '/plain/when-prod', 'methods' => ['GET']]],
    'when@dev' => ['plain_dev' => ['path' => '/plain/when-dev', 'methods' => ['GET']]],
];
