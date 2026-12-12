<?php
namespace App\Controller\App;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

class WebhookController
{
    #[Route('/webhook', name: 'webhook')]
    public function receive(): Response
    {
        // Annotation-shaped text in a string literal is not a route.
        $example = '@Route("/not-a-route")';
        return new Response($example);
    }
}
