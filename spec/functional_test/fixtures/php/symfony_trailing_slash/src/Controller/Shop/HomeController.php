<?php
namespace App\Controller\Shop;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

class HomeController
{
    // The import's root: `trailing_slash_on_root: false` makes it /shop.
    #[Route('/', name: 'shop_home', methods: ['GET'])]
    public function index(): Response
    {
        return new Response();
    }

    #[Route('/items/', name: 'shop_items', methods: ['GET'])]
    public function items(): Response
    {
        return new Response();
    }
}
