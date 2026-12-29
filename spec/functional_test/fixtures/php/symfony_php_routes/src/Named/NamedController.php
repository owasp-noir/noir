<?php

namespace App\Named;

use Symfony\Component\Routing\Attribute\Route;

class NamedController
{
    #[Route('/cart', name: 'named_cart', methods: ['GET'])]
    public function cart() {}

    #[Route('/list', name: 'named_list', methods: ['GET'])]
    public function list() {}

    // src/Deep/, imported later, takes this name.
    #[Route('/leaf', name: 'leaf', methods: ['GET'])]
    public function leaf() {}
}
