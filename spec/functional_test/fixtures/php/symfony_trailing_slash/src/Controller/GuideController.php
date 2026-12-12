<?php
namespace App\Controller;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// The class path's own trailing slash stays: `guides/` + `''` is `/guides/`.
#[Route('guides/')]
class GuideController
{
    #[Route('', name: 'guide_create', methods: ['POST'])]
    public function create(): Response
    {
        return new Response();
    }
}
