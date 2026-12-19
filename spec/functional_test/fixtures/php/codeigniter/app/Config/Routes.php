<?php

use CodeIgniter\Router\RouteCollection;

/**
 * @var RouteCollection $routes
 */
$routes->get('/', 'Home::index');
$routes->get('about', 'Pages::about');
$routes->post('login', 'Auth::login');
$routes->get('users/(:num)', 'UserController::show/$1');
$routes->put('users/(:num)', 'UserController::update/$1');
$routes->delete('users/(:num)', 'UserController::delete/$1');

$routes->match(['get', 'post'], 'contact', 'ContactController::handle');

$routes->add('webhook', 'WebhookController::any');

$routes->resource('photos');
$routes->presenter('articles');
$routes->resource('tags', ['only' => ['index', 'show']]);
$routes->presenter('albums', ['except' => 'show,new,create,edit,update,remove,delete', 'placeholder' => '(:num)']);

$routes->group('admin', function ($routes) {
    $routes->get('dashboard', 'AdminController::dashboard');
    $routes->get('users', 'AdminController::users');

    $routes->group('settings', function ($routes) {
        $routes->get('profile', 'AdminSettings::profile');
    });
});

$routes->group('api', ['namespace' => 'App\Controllers\Api'], function ($routes) {
    $routes->get('status', 'StatusController::index');
    $routes->post('items', 'ItemController::create');
});

$routes->group('tenant/(:num)', function ($routes) {
    $routes->get('billing', 'BillingController::show');
});

$routes->environment('development', function ($routes) {
    $routes->get('debug', 'Debug::index');
});
// Typed closure (`: void` return type) still opens a prefixed group.
$routes->group('typed', static function (RouteCollection $routes): void {
    $routes->get('ping', 'Home::index');
});
$routeExamples = [
    '$routes->get("/ghost-ci-string", "Fake::show");',
    '$routes->group("ghost-ci-group", [], function ($routes) { $routes->get("inside", "Fake::show"); });',
];
// $routes->get('dead-line', 'Home::index');
/* $routes->post('dead-block', 'Home::index'); */
