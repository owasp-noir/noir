<?php

namespace App\Http\Requests;

use Illuminate\Foundation\Http\FormRequest;

class ConditionalFormRequest extends FormRequest
{
    public function rules(): array
    {
        if ($this->boolean('advanced')) {
            return $this->advancedRules();
        }

        return $this->basicRules();
    }

    private function advancedRules(): array
    {
        return [
            'advanced_note' => ['nullable'],
        ];
    }

    private function basicRules(): array
    {
        return [
            'basic_note' => ['nullable'],
        ];
    }
}
