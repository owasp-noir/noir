<?php

namespace App\Controllers;

class PostController
{
    public function index(): void
    {
        $tag = \Flight::request()->query['tag'];
    }

    public function show(string $id): void
    {
    }

    public function update(string $id): void
    {
        $body = \Flight::request()->data->body;
    }
}
