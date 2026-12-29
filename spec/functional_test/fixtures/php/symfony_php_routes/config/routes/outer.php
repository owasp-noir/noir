<?php

namespace Symfony\Component\Routing\Loader\Configurator;

return function (RoutingConfigurator $r) {
    $r->import('../nested/api.php')->prefix('/outer');
};
