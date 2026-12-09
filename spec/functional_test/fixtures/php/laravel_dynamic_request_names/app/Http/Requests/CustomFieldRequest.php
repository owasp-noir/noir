<?php

namespace App\Http\Requests;

use Illuminate\Foundation\Http\FormRequest;
use Illuminate\Contracts\Validation\Validator;

class CustomFieldRequest extends FormRequest
{
    public function rules(): array
    {
        return [
            'validation' => ['sometimes', 'array'],
            'validation.min' => ['sometimes', 'nullable', 'integer'],
            'validation.max' => ['sometimes', 'nullable', 'integer'],
        ];
    }

    public function withValidator(Validator $validator): void
    {
        foreach ([['min', 'max']] as [$low, $high]) {
            $this->input("validation.{$low}");
            $this->input("validation.{$high}");
        }
        $this->input("validation.pattern");
        $this->input('validation.$literal');
    }
}
