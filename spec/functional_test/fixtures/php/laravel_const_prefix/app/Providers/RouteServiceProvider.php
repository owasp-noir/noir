<?php

namespace App\Providers;

use Illuminate\Foundation\Support\Providers\RouteServiceProvider as ServiceProvider;
use Illuminate\Support\Facades\Route;

class RouteServiceProvider extends ServiceProvider
{
    const API_PREFIX = 'svc';

    public function boot(): void
    {
        $this->routes(function () {
            // `self::` is this provider; `Version` is a class in its namespace.
            Route::prefix(self::API_PREFIX . '/' . Version::CURRENT)
                ->middleware('api')
                ->group(base_path('routes/svc.php'));
        });
    }
}
