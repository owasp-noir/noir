<?php

namespace App\Fluent;

use Symfony\Component\Routing\Attribute\Route;

class ModController
{
    #[Route('/list', name: 'list', methods: ['GET'])]
    public function list() {}
}
