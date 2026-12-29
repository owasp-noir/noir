<?php

use App\Controller\ConfController as Conf;
use Symfony\Component\HttpFoundation\Request;
use Symfony\Component\Routing\Loader\Configurator\RoutingConfigurator;

return static function (RoutingConfigurator $routes): void {
    $routes->add('fluent_ping', '/fluent/ping')
        ->controller([Conf::class, 'show'])
        ->methods(['GET'])
        ->add('chain', '/fluent/chain/{id}')
        ->controller(Conf::class.'::chain')
        ->methods(['POST', 'PUT']);
    $routes->add('invoke', '/fluent/invoke')->controller(Conf::class)->methods(['GET']);
    $routes->add('local', ['en' => '/fl/about', 'nl' => '/fl/over'])->methods(['GET']);
    $routes->add('verb', '/verb-const')->methods([Request::METHOD_DELETE]);

    $routes->import('../../src/Fluent/', 'attribute', false, '../../src/Fluent/SkipController.php')
        ->prefix('/fluent-mod')
        ->namePrefix('mod_');
    $routes->import(__DIR__.'/../../src/Abs/', 'attribute')->prefix('/abs')->namePrefix('abs_');
    $routes->import(\dirname(__DIR__, 2).'/src/Intl/', 'attribute')->prefix(['en' => '/en', 'nl' => '/nl']);
    $routes->import('../../src/NoSlash/', 'attribute')->prefix('/noslash', false);

    // The last route of a name is the only one: these two replace a route of
    // attributes.php and the attribute route imported just before.
    $routes->add('moved', '/moved-new')->methods(['GET']);
    $routes->import('../../src/Named/', 'attribute')->prefix('/named');
    $routes->add('named_cart', '/basket')->methods(['GET']);

    // The second may take the first one's name.
    $routes->add('kind_ping', '/kind-old')->methods(['GET']);
    $routes->add('kind_'.$kind, '/kind-new')->methods(['GET']);

    // One variable, two collections.
    $c = $routes->collection('a_')->prefix('/col-a');
    $c->add('x', '/x')->methods(['GET']);
    $inner = $c->collection('inner_')->prefix('/inner');
    $inner->add('y', '/y')->methods(['GET']);
    unset($inner);
    $c = $routes->collection('b_')->prefix('/col-b');
    $c->add('x', '/x')->methods(['GET']);

    // The first route takes the collection's methods, one chained on it does not.
    $routes->collection('grp_')
        ->prefix('/grp')
        ->methods(['POST'])
        ->add('first', '/first')
        ->add('chained', '/chained');

    // Not certain, so not reported.
    $base = getenv('NO_SUCH_VARIABLE') ?: '/dyn';
    $routes->add('dyn', $base.'/x');
    $routes->add('verbs', '/dyn-verbs')->methods($verbs);
    foreach (['loop' => '/loop/one'] as $name => $path) {
        $routes->add($name, $path);
    }
    $late = $routes->collection('late_')->prefix('/late');
    $late->add('z', '/z');
    if ('dev' === $routes->env()) {
        $routes->add('dev_only', '/dev-only');
        $late->prefix('/late-dev');
    }
    // $routes->add('dead', '/dead-fluent');
};
