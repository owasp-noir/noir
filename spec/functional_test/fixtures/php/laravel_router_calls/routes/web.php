<?php

use App\Http\Controllers\PageController;
use Illuminate\Support\Facades\Route;

// The router registers the same routes whichever way it is reached: the
// `$router` a route file is loaded with, `app('router')`, and the router
// Laravel hands a group callback.
$router->get('/router-var', [PageController::class, 'index']);
app('router')->post('/router-app', [PageController::class, 'store']);
Route::group(['prefix' => 'grouped'], function ($router) {
    $router->get('/inner', [PageController::class, 'index']);
    $router->middleware('auth')->post('/chained', [PageController::class, 'store']);
});

// A URI built from a string variable the file assigns once.
$section = 'docs';
Route::get($section, [PageController::class, 'index']);
Route::get($section . '/intro', [PageController::class, 'index']);
Route::get("/$section/faq", [PageController::class, 'index']);
Route::get("/{$section}/terms", [PageController::class, 'index']);
Route::get('/v1/' . $section, [PageController::class, 'index']);

// Laravel trims the slashes around a prefix and a URI.
Route::prefix('/trim/')->group(function () {
    Route::get('/', [PageController::class, 'index']);
    Route::get('page/', [PageController::class, 'index']);
});
Route::get('/plain/', [PageController::class, 'index']);
Route::view('/static/', 'welcome');
