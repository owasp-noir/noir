<?php

namespace App\Fluent;

use Symfony\Component\Routing\Attribute\Route;

class SkipController
{
    #[Route('/skipped', name: 'skipped', methods: ['GET'])]
    public function skipped() {}
}
