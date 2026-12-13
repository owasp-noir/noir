<?php

use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\Broadcast;
use Illuminate\Support\Facades\Route;

Route::get('/', fn () => 'home');

// laravel/ui: login, logout, registration and password reset; password
// confirmation because Auth\ConfirmPasswordController exists; email
// verification only when asked for.
Auth::routes(['verify' => true]);

// The same macro under a prefix, with some routes switched off.
Route::prefix('{team}')->group(function () {
    Auth::routes(['register' => false, 'reset' => false, 'confirm' => false]);
});

Broadcast::userRoutes();

// GET {fallbackPlaceholder}, constrained to `.*`.
Route::fallback(fn () => abort(404));
