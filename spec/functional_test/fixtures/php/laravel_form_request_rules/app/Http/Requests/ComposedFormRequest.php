<?php

namespace App\Http\Requests;

use App\Support\MailRuleService;
use App\Support\DerivedRuleSet;
use App\Support\SharedRuleSet;

class ComposedFormRequest extends BaseFormRequest
{
    private const OPTIONAL_FIELDS = ['nickname', 'locale'];

    public function rules(): array
    {
        $rules = self::rulesFor();
        $rules = array_merge($rules, DerivedRuleSet::rulesFor());
        $rules = array_merge($rules, SharedRuleSet::rulesFor());
        $rules = array_merge($rules, parent::rules());

        foreach (self::OPTIONAL_FIELDS as $field) {
            $rules[$field] = ['sometimes'];
        }

        foreach (['billing', 'shipping'] as $section) {
            $rules[$section . '.name'] = ['required'];
        }

        $driver = $this->input('mail_driver');
        $rules = array_merge($rules, app(MailRuleService::class)->validationRules($driver));
        return $rules;
    }

    private static function rulesFor(): array
    {
        return [
            'title' => ['required'],
        ];
    }
}
