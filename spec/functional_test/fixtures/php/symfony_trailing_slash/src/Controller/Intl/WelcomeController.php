<?php
namespace App\Controller\Intl;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// Under a localized prefix with `trailing_slash_on_root: false`: /en and /fr.
class WelcomeController
{
    #[Route('/', name: 'welcome', methods: ['GET'])]
    public function index(): Response
    {
        return new Response();
    }
}
