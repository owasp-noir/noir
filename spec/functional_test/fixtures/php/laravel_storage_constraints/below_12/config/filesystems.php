<?php

// No `local` disk here, so the framework's own (served at /storage) stays.
return [
    'disks' => [
        'uploads' => [
            'driver' => 'local',
            'root' => storage_path('app/uploads'),
            'url' => '/files/',
            'serve' => true,
        ],
    ],
];
