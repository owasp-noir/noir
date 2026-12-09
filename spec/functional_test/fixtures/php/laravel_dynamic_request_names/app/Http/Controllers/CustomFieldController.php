<?php

namespace App\Http\Controllers;

use App\Http\Requests\CustomFieldRequest;

class CustomFieldController
{
    public function store(CustomFieldRequest $request): array
    {
        return $request->validated();
    }
}
