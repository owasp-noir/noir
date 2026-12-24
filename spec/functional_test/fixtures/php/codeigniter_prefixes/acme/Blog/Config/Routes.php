<?php

namespace Acme\Blog\Config;

const API_PREFIX = 'blog-api';

// The module's own constant, not the app's of the same name.
$routes->group(API_PREFIX, static function ($routes) {
    $routes->post('entry', 'Blog::create');
});
// No such constant in this namespace: the global one.
$routes->group(MOBILE_PREFIX, static function ($routes) {
    $routes->post('entry', 'Blog::create');
});
