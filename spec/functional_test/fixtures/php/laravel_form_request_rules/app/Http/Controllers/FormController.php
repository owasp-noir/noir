<?php

namespace App\Http\Controllers;

use App\Http\Requests\ComposedFormRequest;
use App\Http\Requests\ConditionalFormRequest;

class FormController
{
    public function store(ComposedFormRequest $request): array
    {
        return $request->validated();
    }

    public function conditional(ConditionalFormRequest $request): array
    {
        return $request->validated();
    }
}
