<?php

namespace App;

use App\Controller\ConfController;
use Symfony\Bundle\FrameworkBundle\Kernel\MicroKernelTrait;
use Symfony\Component\HttpKernel\Kernel as BaseKernel;
use Symfony\Component\Routing\Loader\Configurator\RoutingConfigurator;

class Kernel extends BaseKernel
{
    use MicroKernelTrait {
        configureRoutes as private defaultRoutes;
    }

    protected function configureRoutes(RoutingConfigurator $routes): void
    {
        $this->defaultRoutes($routes);
        $routes->add('kernel_add', '/kernel/add')->controller([ConfController::class, 'dead'])->methods(['GET']);
    }
}
