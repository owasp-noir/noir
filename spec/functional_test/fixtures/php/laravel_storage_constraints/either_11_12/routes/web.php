<?php

use Illuminate\Support\Facades\Route;

// No composer.lock: Composer installs the newest 12.x, with the upload route.
Route::get('/either_11_12', fn () => 'ok');
