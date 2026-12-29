<?php

namespace App\NoSlash;

use Symfony\Component\Routing\Attribute\Route;

class RootController
{
    #[Route('/', name: 'root', methods: ['GET'])]
    public function root() {}
}
