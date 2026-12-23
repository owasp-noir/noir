<?php

use Illuminate\Support\Facades\File;
use Illuminate\Support\Facades\Route;

Route::prefix('modules')->group(function () {
    foreach (glob(__DIR__.'/modules/*.php') as $file) {
        require $file;
    }
});

// `files()` is the directory's own files, `allFiles()` the whole tree.
Route::prefix('files')->group(function () {
    foreach (File::files(__DIR__.'/files') as $file) {
        require $file->getPathname();
    }
});
Route::prefix('all')->middleware('auth')->group(function () {
    foreach (File::allFiles(__DIR__.'/all') as $file) {
        require $file->getRealPath();
    }
});

// Literal lists: file names, interpolated names, whole paths.
Route::prefix('list')->group(function () {
    foreach (['la.php', 'lb.php'] as $file) {
        require __DIR__.'/list/'.$file;
    }
});
Route::prefix('names')->group(function () {
    foreach (['na', 'nb'] as $name) {
        require_once __DIR__."/names/{$name}.php";
    }
});
Route::prefix('full')->group(function () {
    foreach ([__DIR__.'/full/fa.php'] as $file) {
        require $file;
    }
});

Route::prefix('var')->group(function () {
    $files = glob(__DIR__.'/var/*.php');
    foreach ($files as $file) {
        require $file;
    }
});
Route::group(['prefix' => 'bp'], function () {
    foreach (glob(base_path('routes/bp/*.php')) as $routeFile) {
        require_once $routeFile;
    }
});
Route::prefix('out')->group(function () {
    Route::prefix('in')->group(function () {
        foreach (glob(__DIR__.'/nest/*.php') as $file) {
            require $file;
        }
    });
});

// The loop around the group, whose prefix can depend on the file.
foreach (glob(__DIR__.'/grp/*.php') as $file) {
    Route::prefix('grp')->group($file);
}
foreach (glob(__DIR__.'/auto/*.php') as $file) {
    Route::prefix('auto/'.basename($file, '.php'))->group($file);
}
foreach (glob(__DIR__.'/assigned/*.php') as $file) {
    $name = pathinfo($file, PATHINFO_FILENAME);
    Route::prefix($name)->group($file);
}
foreach (['key-a' => 'ka', 'key-b' => 'kb'] as $prefix => $name) {
    Route::prefix($prefix)->group(base_path("routes/keyed/{$name}.php"));
}

// The same variable in two loops stays two values.
Route::prefix('first')->group(function () {
    foreach (glob(__DIR__.'/first/*.php') as $file) {
        require $file;
    }
});
Route::prefix('second')->group(function () {
    foreach (glob(__DIR__.'/second/*.php') as $file) {
        require $file;
    }
});

// A file loaded under two groups is served under both.
Route::prefix('s1')->group(function () {
    foreach (glob(__DIR__.'/shared/*.php') as $file) {
        require $file;
    }
});
Route::prefix('s2')->group(function () {
    foreach (glob(__DIR__.'/shared/*.php') as $file) {
        require $file;
    }
});
Route::prefix('l1')->group(base_path('routes/shared_literal.php'));
Route::prefix('l2')->group(base_path('routes/shared_literal.php'));

$dir = __DIR__.'/cap';
Route::prefix('cap')->group(function () use ($dir) {
    foreach (glob($dir.'/*.php') as $file) {
        require $file;
    }
});
foreach (glob(__DIR__.'/top/*.php') as $file) {
    require $file;
}
Route::prefix('mix')->group(function () {
    require __DIR__.'/mix_literal.php';
    foreach (glob(__DIR__.'/mix/*.php') as $file) {
        require $file;
    }
});
Route::prefix('chain')->group(function () {
    foreach (glob(__DIR__.'/chain/*.php') as $file) {
        require $file;
    }
});
Route::prefix('dom')->group(function () {
    foreach (glob(app_path('Domains/*/routes/api.php')) as $file) {
        require $file;
    }
});

// Filtered: `drop.php` is never loaded, the two others are loaded elsewhere.
Route::prefix('skip')->group(function () {
    foreach (glob(__DIR__.'/skip/*.php') as $file) {
        if (basename($file) === 'drop.php') {
            continue;
        }
        if (in_array(basename($file), ['admin.php'], true)) {
            continue;
        }
        if (str_contains($file, 'unread')) {
            continue;
        }
        require $file;
    }
});
Route::prefix('admin')->group(__DIR__.'/skip/admin.php');
Route::prefix('unread')->group(__DIR__.'/skip/unread.php');

// Not certain: which branch a file takes, and what these loops hold.
foreach (glob(__DIR__.'/branch/*.php') as $file) {
    if (str_contains($file, 'a.php')) {
        Route::prefix('branch-one')->group($file);
    } else {
        Route::prefix('branch-two')->group($file);
    }
}
Route::prefix('config')->group(function () {
    foreach (config('modules.files') as $file) {
        require $file;
    }
});
Route::prefix('reassigned')->group(function () {
    foreach (glob(__DIR__.'/reassigned/*.php') as $file) {
        $file = strtolower($file);
        require $file;
    }
});
Route::prefix('helper')->group(function () {
    includeRouteFiles(__DIR__.'/helper');
});
foreach (glob(__DIR__.'/slug/*.php') as $file) {
    Route::prefix(Str::slug(basename($file, '.php')))->group($file);
}

// `_once` loads the file once, and only one branch of an `if` runs.
Route::prefix('once-a')->group(function () {
    require_once __DIR__.'/once.php';
});
Route::prefix('once-b')->group(function () {
    require_once __DIR__.'/once.php';
});
if (config('app.v2')) {
    Route::prefix('v2')->group(base_path('routes/either.php'));
} else {
    Route::prefix('v1')->group(base_path('routes/either.php'));
}
