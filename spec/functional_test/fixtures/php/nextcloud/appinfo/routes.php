<?php

return array_merge_recursive(
    include __DIR__ . '/routes/routesShareController.php',
    [
        'routes' => [
            ['name' => 'page#index', 'url' => '/', 'verb' => 'GET'],
            ['name' => 'note#update', 'url' => '/notes/{id}', 'verb' => 'PUT'],
            // ['name' => 'page#legacy', 'url' => '/legacy', 'verb' => 'GET'],
            // `root` is only honoured for Nextcloud's own root-URL apps.
            ['name' => 'page#index', 'url' => '/home', 'verb' => 'GET', 'root' => '/elsewhere'],
        ],
        'ocs' => [
            ['name' => 'api#share', 'url' => '/api/v1/share', 'verb' => /* write */ 'POST'],
        ],
        'resources' => [
            'note' =>
                /* The resource key can be separated from its route definition
                   by a long application comment explaining controller behavior
                   and compatibility across versions, including older releases. */
                ['url' => '/notes'],
        ],
    ]
);
