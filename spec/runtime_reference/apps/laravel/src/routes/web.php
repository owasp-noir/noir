<?php

use Illuminate\Support\Facades\Route;

Route::prefix('api/catalog')->group(function () {
    Route::get('books', fn () => []);
    Route::get('books/{id}', fn (string $id) => ['id' => $id]);
    Route::match(['put', 'patch'], 'books/{id}', fn (string $id) => ['id' => $id]);
    Route::post('books/{id}/reservations', fn (string $id) => ['id' => $id]);
    Route::prefix('search')->any('books', fn () => []);
    Route::prefix('archive')->get('books', fn () => []);
});
