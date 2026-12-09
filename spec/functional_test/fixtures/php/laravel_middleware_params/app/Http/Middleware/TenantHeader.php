<?php

namespace App\Http\Middleware;

use Closure;
use Illuminate\Http\Request;

class TenantHeader
{
    public function handle(Request $request, Closure $next)
    {
        $tenant = $request->header('X-Tenant');

        return $next($request);
    }
}
