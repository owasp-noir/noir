<?php

use Symfony\Component\Routing\Loader\Configurator\RoutingConfigurator;

// Nothing imports it, and the kernel only reads the app's own config/.
return static function (RoutingConfigurator $routes) {
    $routes->add('acme', '/never')->methods(['GET']);
};
