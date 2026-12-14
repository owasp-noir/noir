<?php

use App\Http\Controllers\ItemController;
use Illuminate\Support\Facades\Route;

// Loaded by `Route::whereNumber('tenant')->prefix('tenants/{tenant}')->group(...)`.
Route::get('/orders', [ItemController::class, 'index']);
Route::get('/orders/{order}', [ItemController::class, 'show'])->whereUuid('order');
