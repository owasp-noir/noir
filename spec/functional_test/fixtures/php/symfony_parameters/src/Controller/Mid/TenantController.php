<?php
namespace App\Controller\Mid;
use Symfony\Component\Routing\Attribute\Route;
class TenantController
{
    #[Route('/v%app.api_version%/int')]
    public function a1() {}
}
