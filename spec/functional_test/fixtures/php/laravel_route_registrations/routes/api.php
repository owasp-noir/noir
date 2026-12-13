<?php

use App\Mcp\Servers\WeatherServer;
use Illuminate\Support\Facades\Broadcast;
use Illuminate\Support\Facades\Route;
use Laravel\Mcp\Facades\Mcp;

Broadcast::routes(['middleware' => ['auth:sanctum']]);

Route::prefix('v1')->group(function () {
    Route::get('/status', fn () => ['ok' => true]);
    Route::fallback(fn () => response()->json(['message' => 'Not Found'], 404));
});

// laravel/mcp: GET and DELETE answer 405, POST runs the server.
Mcp::web('/mcp/weather', WeatherServer::class);
