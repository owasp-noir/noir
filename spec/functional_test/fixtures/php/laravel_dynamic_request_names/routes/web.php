<?php

use App\Http\Controllers\CustomFieldController;
use Illuminate\Support\Facades\Route;

Route::get('/dynamic-input', function () {
    return [
        request()->input("filters.{$key}"),
        request()->input("sort"),
        request()->query("tax\$code"),
        request()->only(["filters.{$key}", "page"]),
    ];
});

Route::get('/dynamic-helper', function () {
    return [
        request("filters.{$key}"),
        request("term"),
        request(["filters.{$key}", "size"]),
        request('price$code'),
    ];
});

Route::post('/dynamic-form', [CustomFieldController::class, 'store']);
