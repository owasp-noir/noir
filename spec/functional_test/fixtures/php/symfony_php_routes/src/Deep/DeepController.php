<?php

namespace App\Deep;

use Symfony\Component\Routing\Attribute\Route;

class DeepController
{
    #[Route('/leaf', name: 'leaf', methods: ['GET'])]
    public function leaf() {}
}
