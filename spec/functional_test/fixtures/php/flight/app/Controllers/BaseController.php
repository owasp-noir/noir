<?php

namespace App\Controllers;

abstract class BaseController
{
    protected function input(): array
    {
        $trace = $this->app->request()->getHeader('X-Trace');
        return [];
    }

    public function config(): void
    {
        $this->app->request()->query['verbose'];
    }
}
