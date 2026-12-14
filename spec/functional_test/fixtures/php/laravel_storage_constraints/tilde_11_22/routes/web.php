<?php

use Illuminate\Support\Facades\Route;

// No composer.lock: Composer installs 11.22.x, which serves nothing.
Route::get('/tilde_11_22', fn () => 'ok');
