<?php

use Illuminate\Support\Facades\Route;

// `>=12.0 <=12.52.0 !=12.52.0`: every allowed release is 12.x before 12.52.0.
Route::get('/excluded_patch', fn () => 'ok');
