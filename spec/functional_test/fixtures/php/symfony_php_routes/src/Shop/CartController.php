<?php

namespace App\Shop;

use Symfony\Component\Routing\Attribute\Route;

class CartController
{
    #[Route('/cart', name: 'cart', methods: ['GET'])]
    public function cart() {}
}
