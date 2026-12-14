<?php

namespace App\Providers;

use App\Http\Controllers\HookController;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    public function boot(): void
    {
        // Routes a provider registers itself, outside any route file.
        Route::get('/provider-ping', function () {
            return 'pong';
        });

        Route::prefix('hooks')->middleware('api')->group(function () {
            Route::post('/deploy', [HookController::class, 'deploy']);
        });
    }
}
