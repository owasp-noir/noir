<?php
namespace App\Controller\Env;
use Symfony\Component\Routing\Attribute\Route;

class EnvController
{
    #[Route('/env', methods: ['GET'])]
    public function show() {}
}
