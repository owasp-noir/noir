<?php

namespace App\Support;

class MailRuleService
{
    public function validationRules(string $driver): array
    {
        $rules = [
            'mail_driver' => ['required'],
            'from_name' => ['required'],
            'from_mail' => ['required', 'email'],
        ];

        return array_merge($rules, match ($driver) {
            'smtp' => ['smtp_host' => ['required']],
            'ses' => ['ses_key' => ['required']],
            default => [],
        });
    }
}
