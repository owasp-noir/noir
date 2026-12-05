<?php

use Illuminate\Support\Facades\Route;

Route::prefix('x')->group(function () {
    Route::get('/inc', fn () => 'inc');
});
