<?php

namespace App\Http\Controllers;

use App\Http\Requests\ShowSettingsRequest;

class SettingsController
{
    public function show(ShowSettingsRequest $request): array
    {
        return (array) $request->input('settings');
    }
}
