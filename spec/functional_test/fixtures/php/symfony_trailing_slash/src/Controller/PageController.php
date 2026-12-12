<?php
namespace App\Controller;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// No import prefix. `pages` + `''` is `/pages`: Route::setPath roots it.
#[Route('pages')]
class PageController
{
    #[Route('', name: 'page_create', methods: ['POST'])]
    public function create(): Response
    {
        return new Response();
    }
}
