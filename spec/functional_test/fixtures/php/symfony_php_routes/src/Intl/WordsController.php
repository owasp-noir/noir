<?php

namespace App\Intl;

use Symfony\Component\Routing\Attribute\Route;

class WordsController
{
    #[Route(path: ['en' => '/word', 'nl' => '/woord'], name: 'word', methods: ['GET'])]
    public function word() {}
}
