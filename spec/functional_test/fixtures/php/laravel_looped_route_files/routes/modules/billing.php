<?php

use Illuminate\Support\Facades\Route;

Route::get('/invoices/{invoice}', fn (string $invoice) => $invoice);
