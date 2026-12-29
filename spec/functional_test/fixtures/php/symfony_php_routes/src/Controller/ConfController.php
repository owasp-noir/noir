<?php

namespace App\Controller;

use Symfony\Component\HttpFoundation\Request;

class ConfController
{
    public function __invoke() {}
    public function show(Request $request) { return $request->query->get('q'); }
    public function chain(Request $request) {}
    public function dead() {}
}
