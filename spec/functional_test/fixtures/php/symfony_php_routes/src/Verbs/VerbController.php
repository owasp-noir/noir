<?php

namespace App\Verbs;

use Symfony\Component\Routing\Attribute\Route;

class VerbController
{
    #[Route('/act', name: 'act', methods: ['GET'])]
    public function act() {}
}
