<?php
namespace App\Controller;

use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\Routing\Attribute\Route;

class GreetingController
{
    #[Route('/hello', name: 'hello')]
    public function hello(): Response
    {
        return new Response('hello');
    }
}
