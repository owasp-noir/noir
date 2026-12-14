<?php

namespace App\Http\Controllers;

class ItemController extends Controller
{
    public function index()
    {
        return 'index';
    }

    public function show(string $id)
    {
        return $id;
    }
}
