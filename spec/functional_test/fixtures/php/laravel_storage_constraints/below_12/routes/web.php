<?php

use Illuminate\Support\Facades\Route;

// No composer.lock: Composer installs the newest 11.x, which serves the uploads disk but not the framework's own.
Route::get('/below_12', fn () => 'ok');
