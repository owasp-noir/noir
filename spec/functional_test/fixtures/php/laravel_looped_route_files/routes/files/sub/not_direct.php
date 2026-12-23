<?php

use Illuminate\Support\Facades\Route;

Route::get('/not-direct', fn () => 'ok');
