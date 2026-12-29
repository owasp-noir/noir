require "../../spec_helper"
require "../../../src/analyzer/analyzers/elixir/elixir_plug"

private def plug_routes(source : String) : Hash(String, Array(String))
  analyzer = Analyzer::Elixir::Plug.new(create_test_options)
  analyzer.analyze_content(source, "lib/router.ex").to_h do |endpoint|
    {"#{endpoint.method} #{endpoint.url}", endpoint.params.map { |p| "#{p.name}:#{p.param_type}" }}
  end
end

describe Analyzer::Elixir::Plug do
  it "keeps an inline `do:` route to its own line and skips commented-out routes" do
    source = <<-ELIXIR
      defmodule MyRouter do
        use Plug.Router
        get "/inline", do: send_resp(conn, 200, conn.params["q"])
        post "/block" do
          s = conn.params["secret"]
          h = get_req_header(conn, "x-secret")
          send_resp(conn, 200, "ok")
        end
        get "/download", to: DownloadPlug
        put "/after" do
          send_resp(conn, 200, conn.params["after"])
        end
        # get "/commented", do: send_resp(conn, 200, "x")
        delete "/trailing" do # get "/in-trailing-comment"
          # conn.params["commented_param"]
          send_resp(conn, 204, "")
        end
      end
      ELIXIR

    routes = plug_routes(source)
    routes.keys.should eq(["GET /inline", "POST /block", "GET /download", "PUT /after", "DELETE /trailing"])
    routes["GET /inline"].should eq(["q:query"])
    routes["POST /block"].should eq(["secret:form", "x-secret:header"])
    routes["GET /download"].should be_empty
    routes["PUT /after"].should eq(["after:form"])
    routes["DELETE /trailing"].should be_empty
  end

  it "keeps JSON bindings local to their route and nested branch" do
    source = <<-ELIXIR
      defmodule MyRouter do
        use Plug.Router

        post "/raw" do
          {:ok, data, conn} = read_body(conn)
          data = Jason.decode!(data)
          if enabled?() do
            data = Jason.decode!(~s({"local": 1}))
            _local = data["local"]
          else
            _branch = data["branch"]
          end
          _outside = data["outside"]
        end

        post "/other" do
          data = Jason.decode!(~s({"unrelated": 1}))
          _unrelated = data["unrelated"]
        end
      end
      ELIXIR

    routes = plug_routes(source)
    routes["POST /raw"].should eq(["branch:json", "outside:json"])
    routes["POST /other"].should be_empty
  end

  it "pairs route blocks once without leaking nested params into following routes" do
    source = <<-ELIXIR
      defmodule MyRouter do
        use Plug.Router

        post "/first" do
          if enabled?() do
            _first = conn.params["first"]
          end
        end

        get "/second" do
          _second = conn.params["second"]
        end
      end
      ELIXIR

    plug_routes(source).should eq({
      "POST /first" => ["first:form"],
      "GET /second" => ["second:query"],
    })
  end
end

describe "Plug indexed request reads" do
  it "separates route options from nested body reads and specializes multi-verb matches" do
    routes = plug_routes(<<-EX)
      use Plug.Router
      match "/a", via: [:get, # :delete
        :post], private: %{a: conn.params["outside"]} do
        if enabled?() do
          conn.params |> Map.get("q", "")
          conn |> get_req_header("accept")
          Other.get_req_header(conn, "no")
          Access.fetch!(conn.req_cookies, "theme")
        end
      end
      get "/b", do: Map.fetch(conn.query_params, "page")
      EX
    routes.transform_values(&.sort).should eq({
      "GET /a"  => ["accept:header", "q:query", "theme:cookie"],
      "POST /a" => ["accept:header", "q:form", "theme:cookie"],
      "GET /b"  => ["page:query"],
    })
  end

  it "admits a router containing only string sigils or a comment before the path" do
    plug_routes(%(get ~S|/hello|, do: :ok)).keys.should eq(["GET /hello"])
    plug_routes("post(\n # path\n ~s(/create), do: :ok)").keys.should eq(["POST /create"])
  end
end

describe "Plug route locations" do
  it "records the registration line on every verb for forward resolution" do
    analyzer = Analyzer::Elixir::Plug.new(create_test_options)
    endpoints = analyzer.analyze_content(<<-EX, "lib/router.ex")
      use Plug.Router
      match "/items", via: [:get, :post], do: conn.params["key"]
      forward "/admin", to: AdminRouter
      EX
    endpoints.map(&.details.code_paths.first.line).should eq([2, 2, 3])
  end
end

describe "Plug literal decoding" do
  it "uses decoded path, option and access literals without reinterpreting raw sigils" do
    routes = plug_routes(<<-'EX')
      use Plug.Router
      get "/\x69tems" do
        conn.query_params["p\u0061ge"]
        get_req_header(conn, ~s|x-\x69d|)
        conn.cookies[~S|raw\n|]
      end
      EX
    routes.should eq({"GET /items" => ["page:query", "raw\\n:cookie", "x-id:header"]})
  end
end
