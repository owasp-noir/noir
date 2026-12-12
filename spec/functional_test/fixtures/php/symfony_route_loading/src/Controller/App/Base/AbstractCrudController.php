<?php
namespace App\Controller\App\Base;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

// Symfony loads no routes from an abstract class.
abstract class AbstractCrudController
{
    #[Route('/crud', name: 'crud_index', methods: ['GET'])]
    public function index(): Response
    {
        return new Response();
    }
}
