<?php

namespace App\Providers;

use Illuminate\Support\Facades\Route;
use Illuminate\Support\ServiceProvider;

class RouteServiceProvider extends ServiceProvider
{
    public function boot(): void
    {
        Route::middleware('web')->prefix('prov')->group(function () {
            foreach (glob(base_path('routes/prov/*.php')) as $file) {
                require $file;
            }
        });
    }
}
