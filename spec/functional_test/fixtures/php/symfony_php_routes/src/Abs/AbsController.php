<?php

namespace App\Abs;

use Symfony\Component\Routing\Attribute\Route;

class AbsController
{
    #[Route('/item', name: 'item', methods: ['GET'])]
    public function item() {}
}
