<?php

namespace App\Support;

trait ReportPeriodRules
{
    protected function reportPeriodRules(): array
    {
        return [
            'from_date' => ['nullable', 'date'],
            'to_date' => ['nullable', 'date'],
            'previous_year' => ['sometimes'],
        ];
    }
}
