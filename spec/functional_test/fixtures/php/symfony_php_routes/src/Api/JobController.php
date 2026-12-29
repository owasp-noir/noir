<?php

namespace App\Api;

use Symfony\Component\Routing\Attribute\Route;

class JobController
{
    #[Route('/jobs/{id}', name: 'job', methods: ['GET'])]
    public function job() {}
}
