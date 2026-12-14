<?php

namespace Acme\Widgets;

use Acme\Widgets\Http\Controllers\WidgetController;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\ServiceProvider;

class WidgetServiceProvider extends ServiceProvider
{
    public function boot(): void
    {
        $this->loadRoutesFrom(__DIR__.'/../routes/widgets.php');

        // A package route registered by the provider, not its route file.
        Route::get('/widgets/health', [WidgetController::class, 'health']);
    }
}
