<?php

// Symfony hands the RoutingConfigurator to any closure, typed or not.
return static function ($routes) {
    $routes->import('../nested/pages.php')->prefix(['en' => '/en', 'nl' => '/nl']);
    $routes->import('../nested/pages.yaml')->prefix(['nl' => '/nl', 'en' => '/en']);
    $routes->import('../../src/Locale/', 'attribute')->prefix(['en' => '/en', 'nl' => '/nl']);
};
