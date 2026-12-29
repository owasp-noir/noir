<?php

namespace Symfony\Component\Routing\Loader\Configurator;

return Routes::config([
    'about' => ['path' => ['en' => '/about', 'nl' => '/over'], 'methods' => 'GET'],
    'terms' => ['path' => '/terms', 'locale' => 'en', 'methods' => 'GET'],
]);
