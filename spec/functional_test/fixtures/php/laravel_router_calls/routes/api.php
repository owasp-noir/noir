<?php

use App\Http\Controllers\PageController;
use Illuminate\Support\Facades\Route as R;

// An aliased facade is still the router.
R::get('/aliased', [PageController::class, 'index']);
R::prefix('v2')->post('/items', [PageController::class, 'store']);

// The alias inside a string is text, not a call: the URI keeps it.
R::get('/manual/R::get', [PageController::class, 'index']);
