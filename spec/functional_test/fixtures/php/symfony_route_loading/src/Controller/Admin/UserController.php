<?php
namespace App\Controller\Admin;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

class UserController
{
    #[Route('/users', name: 'admin_users', methods: ['GET'])]
    public function list(): Response
    {
        return new Response();
    }

    // No methods: the route matches every method.
    #[Route('/users/{id}', name: 'admin_user')]
    public function show(int $id): Response
    {
        return new Response();
    }
}
