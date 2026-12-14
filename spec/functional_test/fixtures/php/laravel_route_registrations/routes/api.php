<?php

use App\Mcp\Servers\WeatherServer;
use Illuminate\Support\Facades\Broadcast;
use Illuminate\Support\Facades\Route;
use Laravel\Mcp\Facades\Mcp;

Broadcast::routes(['middleware' => ['auth:sanctum']]);
// Attributes are a group: the prefix's parameter keeps the `where`.
Broadcast::routes(['prefix' => 'squads/{team}', 'where' => ['team' => '[0-9]+']]);

Route::prefix('v1')->group(function () {
    Route::get('/status', fn () => ['ok' => true]);
    Route::fallback(fn () => response()->json(['message' => 'Not Found'], 404));
});

// laravel/mcp: GET and DELETE answer 405, POST runs the server.
Mcp::web('/mcp/weather', WeatherServer::class);
// A variable path is the URI, the same as `Route::get($uri, ...)`.
$mcp = '/mcp/desk';
Mcp::web($mcp, WeatherServer::class);
// `web()` returns the POST route, so the chain constrains only that one.
Mcp::web('/mcp/{tenant}', WeatherServer::class)->whereNumber('tenant');
