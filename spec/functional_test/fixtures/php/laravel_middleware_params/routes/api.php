<?php

use App\Http\Controllers\WidgetController;
use Illuminate\Support\Facades\Route;

Route::middleware('tenant')->group(function () {
    Route::get('/widgets', [WidgetController::class, 'index']);
});

Route::middleware('tenant')->get('/direct', [WidgetController::class, 'index']);
