<?php

use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
        api: __DIR__.'/../routes/api.php',
        health: '/up',
    )
    // Broadcast::routes() under these attributes.
    ->withBroadcasting(__DIR__.'/../routes/channels.php', ['prefix' => 'ws', 'middleware' => ['web']])
    // The attributes' `where` constrains the prefix, same as Broadcast::routes().
    ->withBroadcasting(__DIR__.'/../routes/channels.php', ['prefix' => 'orgs/{org}', 'where' => ['org' => '[0-9]+']])
    ->withMiddleware(function (Middleware $middleware) {
        //
    })
    ->withExceptions(function (Exceptions $exceptions) {
        //
    })->create();
