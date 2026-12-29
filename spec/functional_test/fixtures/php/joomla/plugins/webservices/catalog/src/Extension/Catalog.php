<?php
namespace Joomla\Plugin\WebServices\Catalog\Extension;

use Joomla\CMS\Event\Application\BeforeApiRouteEvent;
use Joomla\CMS\Plugin\CMSPlugin;
use Joomla\Router\Route;

\defined('_JEXEC') or die;

final class Catalog extends CMSPlugin
{
    public function onBeforeApiRoute(BeforeApiRouteEvent $event): void
    {
        $router = $event->getRouter();
        $router->createCRUDRoutes(
            'v1/catalog/books',
            'books',
            ['component' => 'com_catalog']
        );
        $routes = [
            new Route(['GET', 'PUT'], 'v1/catalog/:id/cover', 'books.cover', ['id' => '(\d+)']),
        ];
        $router->addRoutes($routes);
    }
}
