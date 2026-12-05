<?php

use App\ApiV1;
use App\Api\Paths;
use App\Api\Paths as P;
use App\Api\Child;
use App\Api\Ver;
use App\Api\VendorChild;
use Illuminate\Support\Facades\Route;

// A class constant prefix over an included route file.
Route::prefix(ApiV1::PREFIX)->group(base_path('routes/api_v1.php'));

// The same over closure groups, with a literal group nested inside.
Route::prefix(Paths::PREFIX)->group(function () {
    Route::get('/closure', fn () => 'closure');
    Route::prefix('inner')->group(function () {
        Route::get('/deep', fn () => 'deep');
    });
});
Route::group(['prefix' => Paths::PREFIX . '/arr'], function () {
    Route::get('/a', fn () => 'arr');
});
Route::prefix(\App\Api\Paths::PREFIX . '/fq')->group(function () {
    Route::get('/a', fn () => 'fqcn');
});
Route::prefix(P::PREFIX . '/al')->group(function () {
    Route::get('/a', fn () => 'alias');
});
Route::prefix(Paths::NESTED)->group(function () {
    Route::get('/ref', fn () => 'ref');
});
Route::prefix(Paths::PREFIX . '/ch')->get('/chained', fn () => 'chained');
Route::prefix(Ver::V3->value)->group(function () {
    Route::get('/enum', fn () => 'enum');
});
Route::prefix((Ver::V4->value) . '/paren')->group(function () {
    Route::get('/a', fn () => 'paren');
});
Route::get(Paths::PATH, fn () => 'cpath');
Route::post(P::OTHER_PATH . '/more', fn () => 'cpath2');
Route::prefix(Paths::PREFIX . '/inc')->group(base_path('routes/fam_inc.php'));
Route::middleware('web')->prefix(Paths::PREFIX . '/mw')->name('famn.')->group(function () {
    Route::get('/a', fn () => 'mw');
});
$famp = Paths::PREFIX . '/var';
Route::prefix($famp)->group(function () {
    Route::get('/a', fn () => 'var');
});
Route::prefix(Paths::TYPED)->group(function () {
    Route::get('/a', fn () => 'typed');
});
Route::prefix(P::PREFIX . '/res')->apiResource('photos', PhotoController::class)->only(['index']);

// Two groups with the same inner path.
Route::prefix(Paths::PREFIX . '/two1')->group(function () {
    Route::get('/a', fn () => 'two');
});
Route::prefix(Paths::TYPED . '/two2')->group(function () {
    Route::get('/a', fn () => 'two');
});

// A constant prefix on a route nested in a prefixed group, and the last of
// two prefix calls, which is the one Laravel keeps.
Route::group(['prefix' => 'g'], function () {
    Route::prefix(Paths::PREFIX)->get('/x', fn () => 'nested');
});
Route::prefix(Paths::PREFIX)->prefix('second')->get('/twoprefix', fn () => 'twoprefix');

// A literal prefix of the same shape.
Route::prefix('v2/lit')->group(function () {
    Route::get('/a', fn () => 'lit');
});

// Constants a class inherits: from its parent, an interface, a trait.
Route::prefix(Child::BASE)->group(function () {
    Route::get('/inherited', fn () => 'inherited');
});
Route::prefix(Child::IV)->group(function () {
    Route::get('/iface', fn () => 'iface');
});
Route::prefix(Child::TR)->group(function () {
    Route::get('/trait', fn () => 'trait');
});

// Variables assigned inside a group closure, captured with `use`, and seen
// by an arrow function.
Route::prefix('lit2')->group(function () {
    $local = 'loc';
    Route::prefix($local)->get('/d', fn () => 'd');
    Route::prefix($local)->group(fn () => Route::get('/e', fn () => 'e'));
});
$p = 'pp';
Route::group(['prefix' => 'g'], function () use ($p) {
    Route::prefix($p)->get('/y', fn () => 'y');
});

// Straight-line reassignment: each group sees the value set before it.
$twice = 'one';
Route::prefix($twice)->group(function () {
    Route::get('/twice-one', fn () => 'one');
});
$twice = 'two';
Route::prefix($twice)->group(function () {
    Route::get('/twice-two', fn () => 'two');
});

// Not resolvable: the routes are kept under the path they add, marked
// `resolution: {prefix: unresolved}`; a path that names one is not reported.
Route::prefix(VendorChild::IV)->group(function () {
    Route::get('/vendor-parent', fn () => 'vendor-parent');
});
Route::prefix(Paths::COMPUTED)->group(function () {
    Route::get('/computed', fn () => 'computed');
});
Route::prefix(\Vendor\Package\Thing::PREFIX)->group(function () {
    Route::get('/unknown', fn () => 'unknown');
});
Route::group(['prefix' => 'part' . Missing::PREFIX], function () {
    Route::get('/partial', fn () => 'partial');
});
Route::prefix(Paths::prefix())->group(function () {
    Route::get('/method', fn () => 'method');
});
Route::get(Missing::PATH, fn () => 'missing');

// A closure that does not capture the variable does not see it.
$scoped = 'scoped';
Route::group(['prefix' => 'gs'], function () {
    Route::prefix($scoped)->get('/y', fn () => 'scoped');
});
