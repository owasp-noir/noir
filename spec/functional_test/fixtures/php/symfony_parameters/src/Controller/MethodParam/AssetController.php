<?php
namespace App\Controller\MethodParam;
use Symfony\Component\Routing\Attribute\Route;
class AssetController
{
    #[Route('%app.assets%/list')]
    public function a1() {}
    #[Route('%app.item_path%')]
    public function a2() {}
}
