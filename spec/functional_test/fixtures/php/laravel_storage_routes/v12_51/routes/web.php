<?php

use Illuminate\Support\Facades\Route;

// No config/filesystems.php: the framework's own `local` disk is served at
// /storage, and 12.51 has no upload (PUT) route yet.
Route::get('/v12_51', fn () => 'ok');
