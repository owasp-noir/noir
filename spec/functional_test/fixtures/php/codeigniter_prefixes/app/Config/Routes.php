<?php

use Config\Partner as PartnerConfig;

const API_PREFIX = 'api/v2';
define('STAFF_PREFIX', 'staff');

// The reported case.
$routes->group(API_PREFIX, static function ($routes) {
    $routes->get('status', 'Status::index');
    $routes->resource('accounts', ['only' => ['show']]);
});
$routes->group('x/' . 'y', static function ($routes) {
    $routes->get('b', 'A::index');
});
$routes->get(API_PREFIX . '/d', 'A::index');

// Constants from every place they can be declared in.
$routes->group(API_PREFIX . '/reports', ['filter' => 'auth'], static function ($routes) {
    $routes->post('daily', 'Reports::daily');
});
$routes->group(STAFF_PREFIX, static function ($routes) {
    $routes->post('login', 'Staff::login');
});
$routes->group(MOBILE_PREFIX, static function ($routes) {
    $routes->post('push', 'Mobile::push');
});
$routes->group(PartnerConfig::PREFIX, static function ($routes) {
    $routes->post('orders', 'Partner::orders');
});

// A variable holds its last write before the group.
$base = 'shop';
$routes->group($base . '/v1', static function ($routes) use ($base) {
    $routes->post($base . '/cart', 'Shop::cart');
});
$base = 'store';
$routes->group($base, static function ($routes) {
    $routes->post('cart', 'Store::cart');
});
$ver = 'v9';
$routes->group("intp/{$ver}", static function ($routes) {
    $routes->post('item', 'Intp::item');
});

// Nesting both ways, environment() and an empty prefix.
$routes->group('outer', static function ($routes) {
    $routes->group(API_PREFIX, static function ($routes) {
        $routes->group('inner', static function ($routes) {
            $routes->post('leaf', 'Nested::leaf');
        });
        $routes->environment('production', static function ($routes) {
            $routes->post('live', 'Nested::live');
        });
        $routes->group('', ['filter' => 'auth'], static function ($routes) {
            $routes->post('flat', 'Nested::flat');
        });
    });
});

// The path of every kind of route.
$routes->match(['post', 'put'], API_PREFIX . '/sync', 'Sync::run');
$routes->add('any/' . API_PREFIX, 'Any::run');
$routes->resource(API_PREFIX . '/photos', ['only' => ['create']]);
$routes->resource('cut/' . API_PREFIX, ['only' => ['create']]);
$routes->presenter(API_PREFIX . '/albums', ['only' => ['create']]);
$routes->get(API_PREFIX . '/users/(:num)', 'Users::show/$1');

// A literal prefix with options in a variable, and with an arrow function.
$opts = ['filter' => 'auth'];
$routes->group('opts', $opts, static function ($routes) {
    $routes->post('a', 'Opts::a');
});
$routes->group('arrow', static fn ($routes) => $routes->post('b', 'Arrow::b'));

// Not static: the routes stay, without the prefix, and are marked.
$routes->group(config(PartnerConfig::class)->prefix, static function ($routes) {
    $routes->post('by-config', 'Dyn::config');
});
$tenant = 'public';
if (ENVIRONMENT === 'production') {
    $tenant = 'prod';
}
$routes->group($tenant, static function ($routes) {
    $routes->post('by-branch', 'Dyn::branch');
});
foreach (['en', 'ko'] as $lang) {
    $routes->group($lang, static function ($routes) {
        $routes->post('by-loop', 'Dyn::loop');
    });
}
// Not static: no fragment of the path is a route.
$routes->resource('lost/' . $tenant);
$routes->get($tenant . '/lost', 'Dyn::lost');

// A literal group keeps working.
$routes->group('admin', ['namespace' => 'App\Controllers\Admin'], static function ($routes) {
    $routes->group('users', static function ($routes) {
        $routes->get('list', 'Users::list');
    });
});

// A closure in a variable, run by two groups, and named arguments.
$shared = static function ($routes) {
    $routes->post('shared', 'Shared::run');
};
$routes->group('left', $shared);
$routes->group(API_PREFIX, ['filter' => 'auth'], $shared);
$routes->group(name: 'named', callback: static function ($routes) {
    $routes->post('arg', 'Named::arg');
});

// Resource options in a variable.
$only = ['only' => ['index']];
$routes->resource(API_PREFIX . '/tags', $only);
