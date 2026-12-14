<?php

return [

    'default' => env('FILESYSTEM_DISK', 'local'),

    'disks' => [

        // Served at /storage/{path}.
        'local' => [
            'driver' => 'local',
            'root' => storage_path('app/private'),
            'serve' => true,
            'throw' => false,
        ],

        // Served at the path of its URL.
        'uploads' => [
            'driver' => 'local',
            'root' => storage_path('app/uploads'),
            'url' => env('APP_URL').'/files',
            'serve' => true,
        ],

        // Not served: no `serve`.
        'public' => [
            'driver' => 'local',
            'root' => storage_path('app/public'),
            'url' => env('APP_URL').'/public-files',
            'visibility' => 'public',
        ],

        // Not served: only local disks are.
        's3' => [
            'driver' => 's3',
            'bucket' => env('AWS_BUCKET'),
            'serve' => true,
        ],

    ],

];
