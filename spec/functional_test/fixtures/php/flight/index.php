<?php

require __DIR__ . '/vendor/autoload.php';

// Flight::route('/dead-line', fn () => 1);
/* Flight::route('/dead-block', fn () => 1); */
$example = "Flight::route('/ghost', fn () => 1);";

Flight::set('flight.views.path', '/views');
// On the facade, get() reads a variable and map() adds a framework method.
$views = Flight::get('flight.views.path');
Flight::map('/not-a-route', function () {
});

Flight::route('/', function () {
    echo 'hello world!';
});

Flight::route('GET /search', function () {
    $q = Flight::request()->query['q'];
    $page = Flight::request()->query->page;
    $example = 'Flight::request()->query["ghost"]';
    $names = Flight::request()->query->getData();
});

Flight::route('GET|POST /login', function () {
    $request = Flight::request();
    $email = $request->data->email;
    $session = $request->cookies['session'];
});

Flight::route('POST /upload', function () {
    $data = Flight::request()->data;
    $title = $data['title'];
    $avatar = Flight::request()->files['avatar'];
    $token = Flight::request()->getHeader('X-Api-Key');
});

Flight::route('GET /users/@id:[0-9]{3}', function ($id) {
});

Flight::route('GET /blog(/@year(/@month))', function ($year, $month) {
});

Flight::route('GET /files/*', function () {
});

Flight::route('GET /legacy/[0-9]+', function () {
});

Flight::post('/orders', function () {
    // A handler's own calls register nothing.
    $client->post('/charge', ['amount' => 1]);
});

Flight::router()->delete('/orders/@id', function ($id) {
});

Flight::group('/api', function () {
    Flight::group('/v1', function () {
        Flight::route('GET /status', function () {
        });
        Flight::route('PATCH ', function () {
        });
    });
});

Flight::resource('/posts', App\Controllers\PostController::class, ['only' => ['index', 'show', 'update']]);

$client->post('/outside', ['amount' => 1]);

require 'app/routes.php';
Flight::start();
