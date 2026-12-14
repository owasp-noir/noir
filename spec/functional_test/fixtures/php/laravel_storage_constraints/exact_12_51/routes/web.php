<?php

use Illuminate\Support\Facades\Route;

// No composer.lock: Composer installs exactly 12.51.0, which serves the framework's own disk without the upload (PUT) route.
Route::get('/exact_12_51', fn () => 'ok');
