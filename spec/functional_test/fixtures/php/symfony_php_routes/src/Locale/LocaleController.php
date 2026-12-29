<?php

namespace App\Locale;

use Symfony\Component\Routing\Attribute\Route;

#[Route('/locale', locale: 'en')]
class LocaleController
{
    #[Route('/class', name: 'locale_class', methods: ['GET'])]
    public function fromClass() {}

    #[Route('/defaults', name: 'locale_defaults', defaults: ['_locale' => 'nl'], methods: ['GET'])]
    public function fromDefaults() {}

    // Not readable, so the path keeps no prefix.
    #[Route('/constant', name: 'locale_constant', locale: self::LOCALE, methods: ['GET'])]
    public function fromConstant() {}
}
