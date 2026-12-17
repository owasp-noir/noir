<?php

use think\facade\Route;

$example = "Route::get('ghost', 'index/hello')";
$exampleGroup = <<<'ROUTES'
Route::group('phantom', function () {
    Route::get('hidden', 'index/hello');
});
ROUTES;

// 1. Basic explicit GET with param
Route::get('hello/:name', 'index/hello');

// 2. Basic explicit POST
Route::post('save', 'index/save');

// 3. Rule matching PUT|PATCH
Route::rule('update', 'index/update', 'PUT|PATCH');

// 4. Resource route (generates 7 endpoints)
Route::resource('blog', 'Blog');

// 5. Nested group prefix
Route::group('admin', function () {
    $example = "Route::post('ghost-child', 'index/save')";
    Route::get('dashboard', 'admin/Index/dashboard');
    Route::post('users', 'admin/User/save');
});

// 6. Route::any
Route::any('any-route', 'index/anyRoute');

// 7. Route::rule with '*' (any method)
Route::rule('rule-route', 'index/ruleRoute', '*');

// 8. Typed closure (`: void` return type) still opens a prefixed group
Route::group('typed', function (): void {
    Route::get('ping', 'index/ping');
});
// Route::get('dead-line', 'index/hello');
/* Route::post('dead-block', 'index/save'); */
