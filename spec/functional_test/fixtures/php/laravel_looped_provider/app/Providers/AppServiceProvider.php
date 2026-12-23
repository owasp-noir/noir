<?php

namespace App\Providers;

use Illuminate\Support\Facades\Route;
use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    public function boot(): void
    {
        foreach (glob(base_path('routes/*.php')) as $file) {
            Route::prefix('internal')->group($file);
        }
    }
}
