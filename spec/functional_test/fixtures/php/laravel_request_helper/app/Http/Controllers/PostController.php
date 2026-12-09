<?php
namespace App\Http\Controllers;

use App\Domains\Reporting\Http\Requests\ReportPeriodRequest;
use Illuminate\Support\Facades\Request as RequestFacade;

class PostController extends Controller
{
    public function index()
    {
        $posts = Post::latest()->filter(request(['search', 'category']))->get();
        $sort = request('sort', 'asc');
        $page = request()->page_size;
        $tag = RequestFacade::input('tag');
        return view('posts.index');
    }

    public function store()
    {
        $attributes = request()->validate(['title' => 'required', 'body' => 'required']);
        $slug = request('slug');
        return redirect('/');
    }

    public function reportPeriod(ReportPeriodRequest $request)
    {
        return response()->json([
            'from' => $request->validated('from_date'),
            'to' => $request->validated('to_date'),
            'previous' => $request->validated('previous_year'),
        ]);
    }
}
