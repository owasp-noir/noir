<?php
namespace App\Controller\Api;
use Symfony\Component\Routing\Attribute\Route;
class ItemController
{
    #[Route('/items/{id}')]
    public function a1() {}
}
