<?php
namespace App\Controller\Blog;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// Mounted under /blog by config/routes.yaml: Symfony serves it at /blog/.
class HomeController
{
    #[Route('/', name: 'blog_home', methods: ['GET'])]
    public function index(): Response
    {
        return new Response();
    }
}
