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
    ],
];
