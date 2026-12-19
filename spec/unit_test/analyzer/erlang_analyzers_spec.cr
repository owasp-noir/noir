require "../../spec_helper"
require "../../../src/analyzer/analyzers/erlang/cowboy"
require "../../../src/analyzer/analyzers/erlang/elli"
require "file_utils"

private def with_erlang_fixture(files : Hash(String, String), &)
  tmp = File.tempname("noir_erlang_spec")
  Dir.mkdir_p(tmp)
  begin
    locator = CodeLocator.instance
    locator.clear_all
    locator.reset_files
    locator.scan_base_paths = [tmp]

    files.each do |rel, content|
      full = File.join(tmp, rel)
      Dir.mkdir_p(File.dirname(full))
      File.write(full, content)
      locator.register_file(full, content)
    end

    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(tmp)])
    options["url"] = YAML::Any.new("")
    yield options
  ensure
    CodeLocator.instance.clear_all
    CodeLocator.instance.reset_files
    FileUtils.rm_rf(tmp)
  end
end

describe "Analyzer::Erlang::Helper" do
  it "strips % comments while preserving strings, quoted atoms, $ chars, UTF-8 and line count" do
    src = <<-'ERL'
      %% header comment with 한글
      A = "100% real", % trailing comment
      B = 'GET%',
      C = $%,
      D = $",
      E = $',
      F = $\\n, % after escape
      G = "escaped \"% stays", % trailing comment
      ok.
      ERL

    stripped = Analyzer::Erlang::Helper.strip_erlang_comments(src)
    stripped.lines.size.should eq(src.lines.size)
    stripped.should contain(%q(A = "100% real", ))
    stripped.should contain("B = 'GET%',")
    stripped.should contain("C = $%,")
    stripped.should contain(%q(D = $",))
    stripped.should contain("E = $',")
    stripped.should contain("G = \"escaped \\\"% stays\", ")
    stripped.should_not contain("header comment")
    stripped.should_not contain("trailing comment")
    stripped.should_not contain("after escape")
  end

  it "stays linear on large inputs with many comments" do
    src = ("%% comment line\nX = \"100%\" + $%, % tail\n") * 5_000
    elapsed = Time.measure { Analyzer::Erlang::Helper.strip_erlang_comments(src) }
    elapsed.should be < 1.second
  end

  it "masks -ifdef(TEST) blocks while keeping line numbers intact" do
    src = "-module(m).\n-ifdef(TEST).\nfoo() -> bar.\n-if(OTHER).\nnested() -> bar.\n-endif.\n-else.\nbaz() -> ok.\n-endif.\nafter() -> ok.\n"
    masked = Analyzer::Erlang::Helper.mask_ifdef_test(src)
    masked.lines.size.should eq(src.lines.size)
    masked.should_not contain("foo()")
    masked.should_not contain("nested()")
    masked.should contain("baz() -> ok.")
    masked.should contain("after() -> ok.")
  end

  it "keeps the production branch of -ifndef(TEST)" do
    src = "-ifndef(TEST).\nproduction() -> ok.\n-else.\ntest_only() -> ok.\n-endif.\n"
    masked = Analyzer::Erlang::Helper.mask_ifdef_test(src)
    masked.lines.size.should eq(src.lines.size)
    masked.should contain("production() -> ok.")
    masked.should_not contain("test_only()")
  end
end

describe "Analyzer::Erlang::Cowboy" do
  it "resolves ?MODULE, trails:trail, OTP 27 sigils, and handler params" do
    files = {
      "src/item_handler.erl" => <<-'ERL',
        -module(item_handler).
        -behaviour(cowboy_rest).
        -export([routes/0, trails/0, allowed_methods/2, handle/2]).

        routes() ->
            [
                {"/api/v2/:item_id", ?MODULE, []},
                {~"/api/v2/sigil", ?MODULE, []}
            ].

        trails() ->
            [trails:trail("/trails/:slug", ?MODULE, [], #{})].

        allowed_methods(Req, #{ro := true} = S) ->
            {[~"GET"], Req, S};
        allowed_methods(Req, S) ->
            {[~"GET", ~"POST"], Req, S}.

        handle(Req, State) ->
            #{extra := _} = cowboy_req:bindings(Req),
            Qs = cowboy_req:parse_qs(Req),
            _Filter = proplists:get_value(<<"filter">>, Qs, all),
            _Sort = lists:keyfind(<<"sort">>, 1, Qs),
            Cookies = cowboy_req:parse_cookies(Req),
            _Sid = proplists:get_value(<<"sid">>, Cookies),
            _Auth = cowboy_req:parse_header(<<"authorization">>, Req),
            {ok, _, Req2} = cowboy_req:read_part_body(Req),
            {ok, Req2, State}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Cowboy.new(options).analyze
      urls = eps.map { |e| {e.method, e.url} }
      urls.should contain({"GET", "/api/v2/:item_id"})
      urls.should contain({"POST", "/api/v2/:item_id"})
      urls.should contain({"GET", "/api/v2/sigil"})
      urls.should contain({"GET", "/trails/:slug"})

      post = eps.find! { |e| e.url == "/api/v2/:item_id" && e.method == "POST" }
      param_pairs = post.params.map { |p| {p.name, p.param_type} }
      param_pairs.should contain({"item_id", "path"})
      param_pairs.should contain({"extra", "path"})
      param_pairs.should contain({"filter", "query"})
      param_pairs.should contain({"sort", "query"})
      param_pairs.should contain({"sid", "cookie"})
      param_pairs.should contain({"authorization", "header"})
      param_pairs.should contain({"body", "body"})
    end
  end

  it "resolves nearest sibling handler module in multi-app repos and supports catch-all '_'" do
    files = {
      "apps/a/src/a_app.erl" => <<-ERL,
        -module(a_app).
        start() -> cowboy_router:compile([{'_', [{'_', toppage_h, []}, {"/deep", target_handler, []}]}]).
        ERL
      "apps/a/src/toppage_h.erl" => <<-ERL,
        -module(toppage_h).
        init(Req, S) ->
            _ = cowboy_req:match_cookies([{session, [], <<>>}], Req),
            {ok, Req, S}.
        ERL
      "apps/b/src/b_app.erl" => <<-ERL,
        -module(b_app).
        start() -> cowboy_router:compile([{'_', [{"/b", toppage_h, []}]}]).
        ERL
      "apps/b/src/toppage_h.erl" => <<-ERL,
        -module(toppage_h).
        -behaviour(cowboy_rest).
        init(Req, S) -> {cowboy_rest, Req, S}.
        ERL
      "apps/a/src/nested/target_handler.erl" => <<-ERL,
        -module(target_handler).
        allowed_methods(Req, State) -> {[<<"GET">>], Req, State}.
        ERL
      "apps/a/src-old/target_handler.erl" => <<-ERL,
        -module(target_handler).
        allowed_methods(Req, State) -> {[<<"POST">>], Req, State}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Cowboy.new(options).analyze
      a_ep = eps.find! { |e| e.url == "/*" }
      a_ep.params.map(&.name).should contain("session")

      b_ep = eps.find! { |e| e.url == "/b" }
      b_ep.method.should eq("GET")
      b_ep.params.should be_empty

      eps.find! { |e| e.url == "/deep" }.method.should eq("GET")
    end
  end

  it "avoids false positives from non-handler atoms, lowercase binaries, -ifdef(TEST) in handlers, and $ char literals" do
    files = {
      "src/app.erl" => <<-ERL,
        -module(app).
        data() ->
            [
                {"/etc/hosts", ok, <<"127.0.0.1">>},
                {<<"/var/log">>, error, enoent},
                {"/flag", true, false},
                {'_', unknown_atom, []},
                {"/real", my_handler, ${}
            ].
        ERL
      "src/my_handler.erl" => <<-'ERL',
        -module(my_handler).
        init(Req, S) ->
            case cowboy_req:method(Req) of
                <<"POST">> ->
                    Payload = #{<<"OPTIONS">> => <<"DELETE">>, <<"head">> => <<"options">>},
                    {ok, cowboy_req:reply(200, #{}, Payload, Req), S}
            end.
        -ifdef(TEST).
        test_helper(Req) ->
            _ = cowboy_req:header(<<"x-test-only">>, Req),
            <<"DELETE">>.
        -endif.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Cowboy.new(options).analyze
      eps.size.should eq(1)
      eps[0].url.should eq("/real")
      eps[0].method.should eq("POST")
      eps[0].params.should be_empty
    end
  end
  it "keeps a route whose handler has a common atom as its module name" do
    files = {
      "src/router.erl"   => "routes() -> [{\"/go\", redirect, []}].",
      "src/redirect.erl" => "-module(redirect). allowed_methods(Req, State) -> {[<<\"GET\">>], Req, State}.",
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.map { |e| {e.url, e.method} }.should eq([{"/go", "GET"}])
    end
  end

  it "uses Cowboy REST default methods when allowed_methods is omitted" do
    files = {
      "src/router.erl" => <<-ERL,
        routes() -> [
          {"/plain", plain_handler, []},
          {"/accepted", accepted_handler, []}
        ].
        ERL
      "src/plain_handler.erl" => <<-ERL,
        -module(plain_handler).
        -behaviour(cowboy_rest).
        init(Req, State) -> {cowboy_rest, Req, State}.
        ERL
      "src/accepted_handler.erl" => <<-ERL,
        -module(accepted_handler).
        -behaviour(cowboy_rest).
        content_types_accepted(Req, State) -> {[{<<"application/json">>, from_json}], Req, State}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Cowboy.new(options).analyze
      eps.select { |ep| ep.url == "/plain" }.map(&.method).should eq(["GET", "HEAD", "OPTIONS"])
      eps.select { |ep| ep.url == "/accepted" }.map(&.method).should eq(["GET", "HEAD", "OPTIONS"])
    end
  end

  it "resolves Cowboy handlers when route constraints use a macro" do
    files = {
      "src/router.erl"        => "routes() -> [{\"/macro\", ?ROUTE_CONSTRAINTS, macro_handler, []}].",
      "src/macro_handler.erl" => "-module(macro_handler). allowed_methods(Req, State) -> {[<<\"POST\">>], Req, State}.",
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.map { |ep| {ep.url, ep.method} }.should eq([
        {"/macro", "POST"},
      ])
    end
  end

  it "resolves quoted Cowboy handler module atoms" do
    files = {
      "src/router.erl"     => "routes() -> [{\"/quoted\", 'my-handler', []}].",
      "src/my-handler.erl" => "-module('my-handler'). allowed_methods(Req, State) -> {[<<\"GET\">>], Req, State}.",
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.map { |ep| {ep.url, ep.method} }.should eq([
        {"/quoted", "GET"},
      ])
    end
  end

  it "extracts quoted Cowboy binding and query field names" do
    files = {
      "src/router.erl"        => "routes() -> [{\"/users/:id\", quoted_params, []}].",
      "src/quoted_params.erl" => <<-'ERL',
        -module(quoted_params).
        init(Req, State) ->
          _ = cowboy_req:binding('item-id', Req),
          #{'extra-id' := _} = cowboy_req:bindings(Req),
          _ = cowboy_req:match_qs([{'filter-by', [], undefined}], Req),
          {ok, Req, State}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      ep = Analyzer::Erlang::Cowboy.new(options).analyze.first
      ep.not_nil!.params.map { |param| {param.name, param.param_type} }.should eq([
        {"id", "path"}, {"item-id", "path"}, {"extra-id", "path"}, {"filter-by", "query"},
      ])
    end
  end

  it "ignores unresolved path-shaped data tuples outside Cowboy dispatch" do
    files = {
      "src/metadata.erl" => "-module(metadata). records() -> [{\"/docs\", section, source}].",
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.should be_empty
    end
  end

  it "skips Erlang EUnit modules with the singular test suffix" do
    files = {
      "src/api_test.erl" => <<-ERL,
        -module(api_test).
        test_routes() -> cowboy_router:compile([{'_', [{"/test-only", test_handler, []}]}]).
        ERL
      "src/test_api.erl"     => "-module(test_api). routes() -> cowboy_router:compile([{'_', [{\"/prefix-test\", test_handler, []}]}]).",
      "src/test_handler.erl" => "-module(test_handler). init(Req, State) -> {ok, Req, State}.",
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.should be_empty
    end
  end

  it "resolves methods when cowboy_req:method is assigned before the case" do
    files = {
      "src/router.erl"       => "routes() -> [{\"/alias\", method_alias, []}].",
      "src/method_alias.erl" => <<-ERL,
        -module(method_alias).
        init(Req, State) ->
          Method = cowboy_req:method(Req),
          case Method of
            <<"DELETE">> -> {ok, Req, State}
          end.
        ERL
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.map { |ep| {ep.url, ep.method} }.should eq([
        {"/alias", "DELETE"},
      ])
    end
  end

  it "keeps compiled routes whose handlers come from dependencies" do
    files = {
      "src/app.erl" => <<-ERL,
        -module(app).
        start() -> cowboy_router:compile([{'_', [{"/external", dependency_handler, []}]}]).
        ERL
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.map { |ep| {ep.url, ep.method} }.should eq([
        {"/external", "ANY"},
      ])
    end
  end

  it "keeps external handlers in named route table modules" do
    files = {
      "src/api_routes.erl" => "-module(api_routes). routes() -> [{\"/external\", dependency_handler, []}].",
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Cowboy.new(options).analyze.map { |ep| {ep.url, ep.method} }.should eq([
        {"/external", "ANY"},
      ])
    end
  end
end

describe "Analyzer::Erlang::Elli" do
  it "ignores lookalike handler files whose only Elli text is in a module name" do
    files = {
      "src/not_elli.erl" => <<-ERL,
        -module(not_elli).
        handle('GET', [<<"fake">>], Req) -> {ok, [], Req}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      Analyzer::Erlang::Elli.new(options).analyze.should be_empty
    end
  end

  it "finds a delegated route function when dispatcher calls are nested" do
    files = {
      "src/nested_elli.erl" => <<-ERL,
        -module(nested_elli).
        handle(Req, Args) ->
            route(elli_request:method(Req), elli_request:path(Req), Req, Args).
        route('GET', [<<"nested">>, ItemId], Req, _Args) ->
            _ = elli_request:get_arg(<<"q">>, Req),
            {ok, [], ItemId}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Elli.new(options).analyze
      eps.size.should eq(1)
      eps[0].url.should eq("/nested/:item_id")
      eps[0].params.map { |param| {param.name, param.param_type} }.should eq([
        {"item_id", "path"}, {"q", "query"},
      ])
    end
  end

  it "keeps underscore-prefixed path variables as named params" do
    files = {
      "src/underscore_elli.erl" => <<-ERL,
        -module(underscore_elli).
        handle(Req, Args) -> route(elli_request:method(Req), elli_request:path(Req), Req, Args).
        route('GET', [<<"users">>, _IgnoredId], Req, _Args) ->
            {ok, [], Req};
        route('POST', [<<"orders">>, <<OrderId/bytes>>], Req, _Args) ->
            {ok, [], OrderId};
        route('PUT', [<<"attachments">>, <<_FileName/binary>>], Req, _Args) ->
            {ok, [], Req};
        route('PATCH', [<<"files">>, <<"file-", FileId/binary>>], Req, _Args) ->
            {ok, [], FileId}.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Elli.new(options).analyze
      eps.size.should eq(4)
      eps[0].url.should eq("/users/:ignored_id")
      eps[0].params.map { |param| {param.name, param.param_type} }.should eq([{"ignored_id", "path"}])

      bytes_ep = eps.find! { |ep| ep.method == "POST" }
      bytes_ep.url.should eq("/orders/:order_id")
      bytes_ep.params.map { |param| {param.name, param.param_type} }.should eq([{"order_id", "path"}])

      underscore_ep = eps.find! { |ep| ep.method == "PUT" }
      underscore_ep.url.should eq("/attachments/:file_name")
      underscore_ep.params.map { |param| {param.name, param.param_type} }.should eq([{"file_name", "path"}])

      prefixed_ep = eps.find! { |ep| ep.method == "PATCH" }
      prefixed_ep.url.should eq("/files/file-:file_id")
      prefixed_ep.params.map { |param| {param.name, param.param_type} }.should eq([{"file_id", "path"}])
    end
  end

  it "handles multi-line heads, custom dispatcher names, binary vars, OTP 27 sigils, and stops at clause end" do
    files = {
      "src/my_elli.erl" => <<-ERL,
        -module(my_elli).
        -behaviour(elli_handler).
        -export([handle/2, handle_event/3]).

        handle (Req, Args) ->
            route(elli_request:method(Req), elli_request:path(Req), Req, Args).

        route('GET', [
            <<"api">>,
            <<ItemId/binary>>
        ], Req, _Args) ->
            [{<<"q">>, _Q}] = elli_request:get_args_decoded(Req),
            _R = elli_request:get_range(Req),
            {ok, [], ItemId};

        route(~"POST", [~"submit,form|view"], Req, _Args) ->
            Post = elli_request:post_args_decoded(Req),
            _Title = proplists:get_value(~"title", Post),
            {201, [], <<"ok">>}.

        handle_event(_Event, _Data, Req) ->
            _Leaked = elli_request:get_header(<<"X-Should-Not-Leak">>, Req),
            ok.
        ERL
    }

    with_erlang_fixture(files) do |options|
      eps = Analyzer::Erlang::Elli.new(options).analyze
      eps.size.should eq(2)

      get_ep = eps.find! { |e| e.method == "GET" }
      get_ep.url.should eq("/api/:item_id")
      get_ep.params.map { |p| {p.name, p.param_type} }.should eq([
        {"item_id", "path"},
        {"q", "query"},
        {"Range", "header"},
      ])

      post_ep = eps.find! { |e| e.method == "POST" }
      post_ep.url.should eq("/submit,form|view")
      post_ep.params.map { |p| {p.name, p.param_type} }.should eq([
        {"title", "body"},
        {"body", "body"},
      ])
    end
  end
end
