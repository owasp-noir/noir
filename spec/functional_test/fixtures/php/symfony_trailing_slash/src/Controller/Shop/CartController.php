<?php
namespace App\Controller\Shop;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// /shop/cart/ is not the import's root, so it keeps its trailing slash.
#[Route('/cart')]
class CartController
{
    #[Route('/', name: 'cart_show', methods: ['GET'])]
    public function show(): Response
    {
        return new Response();
    }
}
