<?php
use Illuminate\Support\Facades\Route;

Route::prefix('v1')->group(base_path('routes/api/v1.php'));
Route::prefix('v2')->middleware('auth:sanctum')->group(__DIR__.'/api/v2.php');
Route::prefix('v3')->middleware('auth:sanctum')->group(function () {
    require app_path('Domains/Projects/routes/api.php');
});
Route::prefix('v4')->middleware('auth:sanctum')->group(app_path('Domains/Teams/routes/api.php'));
