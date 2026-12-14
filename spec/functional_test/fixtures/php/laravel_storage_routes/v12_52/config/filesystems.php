<?php

// A `local` disk without `serve` replaces the framework's served one.
return [
    'disks' => [
        'local' => ['driver' => 'local', 'root' => storage_path('app')],
        'media' => [
            'driver' => 'local',
            'root' => storage_path('app/media'),
            'url' => 'https://cdn.example.com/media',
            'serve' => true,
        ],
        // parse_url()['path'] drops the query and the fragment.
        'queried' => [
            'driver' => 'local',
            'root' => storage_path('app/queried'),
            'url' => 'https://cdn.example.com/files?download=1#section',
            'serve' => true,
        ],
        // A protocol-relative URL keeps its host out of the path.
        'protocol_relative' => [
            'driver' => 'local',
            'root' => storage_path('app/protocol-relative'),
            'url' => '//cdn.example.com/assets',
            'serve' => true,
        ],
        // A path appended to the app URL, with a query and a fragment.
        'appended' => [
            'driver' => 'local',
            'root' => storage_path('app/appended'),
            'url' => env('APP_URL').'/bucket?x=1#top',
            'serve' => true,
        ],
    ],
];
