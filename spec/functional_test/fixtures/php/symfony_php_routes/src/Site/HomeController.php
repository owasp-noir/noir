<?php

namespace App\Site;

use Symfony\Component\Routing\Attribute\Route;

class HomeController
{
    #[Route('/home', name: 'home', methods: ['GET'])]
    public function home() {}
}
