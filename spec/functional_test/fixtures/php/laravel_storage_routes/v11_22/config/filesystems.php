<?php

// Laravel 11.22 does not serve local disks yet.
return [
    'disks' => [
        'local' => ['driver' => 'local', 'root' => storage_path('app/private'), 'serve' => true],
    ],
];
