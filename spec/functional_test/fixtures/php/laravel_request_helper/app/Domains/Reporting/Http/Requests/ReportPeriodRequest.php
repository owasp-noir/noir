<?php

namespace App\Domains\Reporting\Http\Requests;

use App\Support\ReportPeriodRules;
use Illuminate\Foundation\Http\FormRequest;

class ReportPeriodRequest extends FormRequest
{
    use ReportPeriodRules;

    public function rules(): array
    {
        return $this->reportPeriodRules();
    }
}
