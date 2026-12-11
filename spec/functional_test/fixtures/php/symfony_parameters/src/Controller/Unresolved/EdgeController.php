<?php
namespace App\Controller\Unresolved;
use Symfony\Component\Routing\Attribute\Route;
class EdgeController
{
    #[Route('%app.split%/s')]
    public function a1() {}
    #[Route('%app.dev_only%/d')]
    public function a2() {}
    #[Route('%app.loop_a%/c')]
    public function a3() {}
    #[Route('%env(EDGE)%/e')]
    public function a4() {}
    #[Route('%kernel.project_dir%/k')]
    public function a5() {}
    #[Route('%app.flag%/f')]
    public function a6() {}
    #[Route('%app.with_env%/w')]
    public function a7() {}
    #[Route('%app.tenant%/%app.missing%')]
    public function a8() {}
}
