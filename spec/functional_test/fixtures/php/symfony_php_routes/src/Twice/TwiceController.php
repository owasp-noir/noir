<?php

namespace App\Twice;

use Symfony\Component\Routing\Attribute\Route;

class TwiceController
{
    #[Route('/item', name: 'item', methods: ['GET'])]
    public function item() {}
}
