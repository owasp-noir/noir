<?php

namespace Symfony\Component\Routing\Loader\Configurator;

// The kernel reads this file only when there is no routes.yaml.
return Routes::config([
    'decoy' => ['path' => '/decoy', 'controller' => 'App\Controller\ConfController::dead'],
]);
