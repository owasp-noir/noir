<?php

// No `local` disk here, so the framework's own (served at /storage) stays.
// The constraint excludes 12.52.0, the release that added the PUT route.
return [
    'disks' => [
        'uploads' => [
            'driver' => 'local',
            'root' => storage_path('app/uploads'),
            'url' => '/excluded',
            'serve' => true,
        ],
    ],
];
