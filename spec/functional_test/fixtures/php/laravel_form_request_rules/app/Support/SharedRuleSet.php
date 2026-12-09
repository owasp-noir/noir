<?php

namespace App\Support;

class SharedRuleSet
{
    public static function rules(): array
    {
        return [
            'shared_code' => ['required'],
        ];
    }

    public static function rulesFor(string $label = 'copy', string $prefix = 'profile'): array
    {
        return [
            "{$prefix}.id" => ['required'],
            'title' => "ends_with:{$label}",
        ];
    }
}
