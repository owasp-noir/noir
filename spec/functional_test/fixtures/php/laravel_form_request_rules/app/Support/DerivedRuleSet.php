<?php

namespace App\Support;

class DerivedRuleSet
{
    public static function rulesFor(): array
    {
        $rules = SharedRuleSet::rules();
        unset($rules['shared_code']);
        $rules['derived_code'] = ['required'];

        return $rules;
    }
}
