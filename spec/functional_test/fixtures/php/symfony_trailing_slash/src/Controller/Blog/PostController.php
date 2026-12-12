<?php
namespace App\Controller\Blog;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// A class prefix and a method path are concatenated, so `/` and `''` give
// two different routes.
#[Route('/posts')]
class PostController
{
    #[Route('/', name: 'post_index', methods: ['GET'])]
    public function index(): Response
    {
        return new Response();
    }

    #[Route('', name: 'post_create', methods: ['POST'])]
    public function create(): Response
    {
        return new Response();
    }

    #[Route('/{slug}/', name: 'post_show', methods: ['GET'])]
    public function show(string $slug): Response
    {
        return new Response();
    }
}
