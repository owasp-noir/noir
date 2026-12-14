<?php

use Illuminate\Support\Facades\Route;

// No config/filesystems.php, and Laravel 11's own `local` disk is not served.
Route::get('/v11_57', fn () => 'ok');
