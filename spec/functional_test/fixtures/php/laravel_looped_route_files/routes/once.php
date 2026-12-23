<?php

use Illuminate\Support\Facades\Route;

Route::get('/loaded-once', fn () => 'ok');
