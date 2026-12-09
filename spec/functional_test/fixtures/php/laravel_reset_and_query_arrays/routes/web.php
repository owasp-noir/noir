<?php

use App\Http\Controllers\PasswordResetController;
use App\Http\Controllers\SettingsController;
use Illuminate\Support\Facades\Route;

Route::post('/password/reset', [PasswordResetController::class, 'reset']);
Route::get('/settings', [SettingsController::class, 'show']);
