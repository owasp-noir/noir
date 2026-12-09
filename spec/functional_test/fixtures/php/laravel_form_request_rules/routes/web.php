<?php

use App\Http\Controllers\FormController;
use Illuminate\Support\Facades\Route;

Route::post('/forms', [FormController::class, 'store']);
Route::post('/conditional-forms', [FormController::class, 'conditional']);
