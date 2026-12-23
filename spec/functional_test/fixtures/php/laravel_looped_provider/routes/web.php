<?php

use Illuminate\Support\Facades\File;
use Illuminate\Support\Facades\Route;

Route::get('/home', fn () => 'home');

collect(File::files(__DIR__.'/parts'))
    ->reject(fn ($file) => is_link($file->getPathname()))
    ->each(fn ($file) => require $file->getPathname());

// Which files this loop loads is not known.
Route::prefix('linked')->group(function () {
    foreach (File::files(__DIR__.'/parts') as $file) {
        if (is_link($file->getPathname())) {
            require $file->getPathname();
        }
    }
});
