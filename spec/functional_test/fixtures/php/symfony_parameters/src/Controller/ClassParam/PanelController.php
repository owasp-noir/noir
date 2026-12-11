<?php
namespace App\Controller\ClassParam;
use Symfony\Component\Routing\Attribute\Route;
#[Route('%app.panel%')]
class PanelController
{
    #[Route('/home')]
    public function a1() {}
}
