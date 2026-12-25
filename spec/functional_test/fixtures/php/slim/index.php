<?php
use Slim\Factory\AppFactory;
use Psr\Http\Message\ResponseInterface as Response;
use Psr\Http\Message\ServerRequestInterface as Request;

require __DIR__ . '/vendor/autoload.php';

$app = AppFactory::create();

$routeExamples = [
    '$app->get("/ghost-string", fn () => null);',
    '$app->group("/ghost-group", function ($group) { $group->get("/inside", Handler::class); });',
];

$app->get('/', function (Request $request, Response $response) {
    $response->getBody()->write('Hello');
    return $response;
});

$app->get('/se' . 'arch', function (Request $request, Response $response) {
    $q = $request->getQueryParams()['q'];
    $example = '$request->getQueryParams()["ghost"]';
    return $response;
});

$app->post('/users', function (Request $request, Response $response) {
    $data = $request->getParsedBody();
    $name = $request->getParsedBody()['name'];
    return $response;
});

$app->get('/users/{id}', function (Request $request, Response $response, array $args) {
    $id = $args['id'];
    $example = '$args["phantom"]';
    $token = $request->getHeaderLine('X-Auth-Token');
    return $response;
});

$app->put('/users/{id}', function (Request $request, Response $response, array $args) {
    $id = $args['id'];
    return $response;
});

$app->delete('/users/{id}', function (Request $request, Response $response, array $args) {
    return $response;
});

$app->map(['GET', 'POST'], '/login', function (Request $request, Response $response) {
    $session = $request->getCookieParams()['session'];
    return $response;
});

$app->group('/api', function (\Slim\Routing\RouteCollectorProxy $group) {
    $group->get('/items', function (Request $request, Response $response) {
        return $response;
    });

    $group->post('/items', function (Request $request, Response $response) {
        $title = $request->getParsedBody()['title'];
        return $response;
    });

    $group->get('/items/{itemId}', function (Request $request, Response $response, array $args) {
        $itemId = $args['itemId'];
        return $response;
    });

    $group->group('/admin', function (\Slim\Routing\RouteCollectorProxy $admin) {
        $admin->get('/stats', function (Request $request, Response $response) {
            return $response;
        });
    });
});

// An empty path routes the group prefix itself; any() answers every verb.
$app->group('/accounts', function (\Slim\Routing\RouteCollectorProxy $group) {
    $group->get('', ListAccountsAction::class);
});

$app->any('/hook', HookAction::class);

$app->get(
    callable: static function ($request, $response) {
        $request->getHeaderLine(name: 'X-Trace');
        return $response;
    },
    pattern: '/health'
);

$app->run();
// $app->get('/dead-line', fn() => 1);
/*
$app->post('/dead-block', fn() => 1);
*/
# $app->put('/dead-hash', fn() => 1);
