<?php

use App\Http\Controllers\ItemController;
use Illuminate\Support\Facades\Route;

// Shorthands, with the patterns CreatesRegularExpressionRouteConstraints
// assigns.
Route::get('/orders/{order}', [ItemController::class, 'show'])->whereUuid('order');
Route::get('/jobs/{job}', [ItemController::class, 'show'])->whereUlid('job');
Route::get('/exports/{format}', [ItemController::class, 'show'])->whereIn('format', ['csv', 'json']);
Route::get('/reports/{kind}/{period}', [ItemController::class, 'show'])->whereIn(['kind', 'period'], ['daily', 'weekly']);
// Numbers are values too: Laravel implodes them the same way (`1|2`).
Route::get('/statuses/{status}', [ItemController::class, 'show'])->whereIn('status', [1, 2]);
Route::get('/codes/{code}', [ItemController::class, 'show'])->whereIn('code', [10, 'x']);

// A constraint on an optional parameter keeps the `?`.
Route::get('/docs/{page?}', [ItemController::class, 'index'])->where('page', '.*');
Route::get('/tags/{tag?}', [ItemController::class, 'index'])->whereAlpha('tag');

// A group's constraints reach every route inside it. A route's own
// constraint on the same parameter wins.
Route::where(['id' => '[0-9]+'])->group(function () {
    Route::get('/posts/{id}', [ItemController::class, 'show']);
    Route::get('/drafts/{id}', [ItemController::class, 'show'])->whereAlpha('id');
    Route::view('/pages/{id}', 'page');
});

// Shorthands on a group chain, and a nested group adding its own.
Route::prefix('teams')->whereNumber('team')->group(function () {
    Route::get('/{team}/members', [ItemController::class, 'index']);
    Route::prefix('{team}/projects')->whereUuid('project')->group(function () {
        Route::get('/{project}', [ItemController::class, 'show']);
    });
});

// The array form of a group.
Route::group(['prefix' => 'shops', 'where' => ['shop' => '[a-z]+']], function () {
    Route::get('/{shop}', [ItemController::class, 'show']);
});

// A group's constraints reach a resource's routes too.
Route::whereNumber('item')->group(function () {
    Route::resource('items', ItemController::class)->only(['show']);
});

// A view route returns a `Route`, so it takes its own constraint.
Route::view('/help/{topic}', 'help')->whereAlpha('topic');

// A chain that ends in a route rather than a group.
Route::whereNumber('invoice')->get('/invoices/{invoice}', [ItemController::class, 'show']);

// A registrar keeps one `where` attribute: the last call replaces the
// earlier ones, so only `slug` is constrained here.
Route::whereNumber('year')->whereAlpha('slug')->group(function () {
    Route::get('/archive/{year}/{slug}', [ItemController::class, 'show']);
});

// The same group constraints reach a route file the group loads, and a
// route in that file still adds its own.
Route::whereNumber('tenant')->prefix('tenants/{tenant}')->group(base_path('routes/tenant.php'));
