<?php

use CodeIgniter\Router\RouteCollection;

/** @var RouteCollection $routes */
$routes->get('products/([a-z]+)/(\d+)', 'Products::show/$1/$2');
$routes->get('orders/([0-9]+)', 'Orders::show/$1');
// a class that holds a slash or a parenthesis
$routes->post('tags/([^/]+)/posts', 'Tags::posts/$1');
$routes->post('codes/([^()/]+)/(\d+)', 'Codes::show/$1/$2');
$routes->get('archive/(\d{4})/(\d{2})', 'Archive::month/$1/$2');
// nested groups are one param; two groups can share a segment
$routes->get('sku/(([a-z]+)-(\d+))', 'Sku::show/$1');
$routes->get('range/(\d+)-([a-z]+)', 'Range::show/$1/$2');
$routes->get('pages/(en|ko)/about', 'Pages::about/$1');
$routes->get('rest/(?:v1|v2)/status', 'Rest::status');
// optional parts serve two paths
$routes->get('news(/\d+)?', 'News::index$1');
$routes->get('blog(?:/(\d+))?', 'Blog::index/$1');
$routes->get('files/(docs/.+)', 'Files::show/$1');
// regex outside a group
$routes->get('raw/[0-9]+/x', 'Raw::show');
$routes->get('feed\.json', 'Feed::json');
$routes->get('feed.xml', 'Feed::xml');
// beside placeholders
$routes->get('users/(:num)', 'Users::show/$1');
$routes->get('teams/(:num)/([a-z]+)/(:num)', 'Teams::show/$1/$2/$3');
$routes->get('notes/(:num|new)', 'Notes::show/$1');
$routes->addPlaceholder('code', '[0-9a-f]{8}');
$routes->get('share/(:code)/([a-z]+)', 'Share::show/$1/$2');
$routes->group('region/(:segment)', static function ($routes) {
    $routes->get('item/(\d+)', 'Items::show/$1/$2');
    $routes->get('list', 'Items::index/$1');
});
$routes->match(['post', 'put'], 'forms/(\d+)', 'Forms::save/$1');
$routes->add('hooks/([a-z]+)', 'Hooks::run/$1');
$routes->resource('photos/(\d+)/items', ['only' => ['update']]);
$routes->presenter('desk/(\d+)/notes', ['only' => ['edit']]);
// the same path twice
$routes->get('find/(\d+)', 'Find::byId/$1');
$routes->get('find/([a-z]+)', 'Find::byName/$1');
$routes->get('{locale}/shop/(\d+)', 'Shop::show/$1');
$routes->get('members/(?!admin)([a-z]+)', 'Members::show/$1');
$routes->get("double/(\d+)", 'Quotes::double/$1');
$routes->get('escaped/(\\d+)', 'Quotes::escaped/$1');
// not read as a path
$routes->patch('log/(?P<year>\d{4})/([a-z]+)', 'Log::show/$1/$2');
$routes->patch('left/(\d+)|right', 'Sides::show/$1');
$routes->get('(.*)', 'Pages::view/$1');
