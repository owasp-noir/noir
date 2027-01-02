<?php

namespace App\Controllers;

class UserController extends BaseController
{
    public function index(): void
    {
        $limit = $this->app->request()->query->limit;
        UserService::all($limit);
    }

    public function store(): void
    {
        $data = $this->input();
        $name = $this->app->request()->data['name'];
    }

    public static function update(string $id): void
    {
        $name = \Flight::request()->data->display_name;
    }

    public function unrouted(): void
    {
        $ghost = $this->app->request()->query->ghost;
    }
}
