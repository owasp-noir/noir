<?php

use Illuminate\Support\Facades\Route;

Route::get('/chain-outer', fn () => 'ok');
Route::prefix('ci')->group(function () {
    foreach (glob(__DIR__.'/../chain_inner/*.php') as $file) {
        require $file;
    }
});
