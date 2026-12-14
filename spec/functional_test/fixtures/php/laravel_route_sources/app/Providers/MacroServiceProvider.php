<?php

namespace App\Providers;

use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\Broadcast;
use Illuminate\Support\Facades\Route as Router;
use Illuminate\Support\ServiceProvider;
use Laravel\Mcp\Facades\Mcp;

// No literal `Route::` in this file. The registrations are still routes:
// an aliased facade, and the macros a provider's boot can call.
class MacroServiceProvider extends ServiceProvider
{
    public function boot(): void
    {
        Broadcast::routes(['prefix' => 'provider-ws']);

        Router::get('/aliased-provider', fn () => 'ok');

        Mcp::web('/provider-mcp', \App\Mcp\Servers\WeatherServer::class);

        Auth::routes([
            'register' => false,
            'reset' => false,
            'verify' => false,
            'confirm' => false,
        ]);
    }
}
