require "../../spec_helper"
require "file_utils"
require "../../../src/models/code_locator"
require "../../../src/analyzer/analyzers/elixir/elixir_phoenix"

private def phoenix_routes(files : Hash(String, String)) : Hash(String, Array(String))
  temp_dir = File.tempname("phoenix_params_test")
  CodeLocator.instance.clear_all
  files.each do |name, content|
    path = File.join(temp_dir, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    CodeLocator.instance.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Elixir::Phoenix.new(options).analyze.to_h do |e|
    {"#{e.method} #{e.url}", e.params.map { |p| "#{p.name}:#{p.param_type}" }.sort!}
  end
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe "Phoenix action params" do
  it "reads head map patterns and the bound params variable, and skips trailing comments on route lines" do
    routes = phoenix_routes({
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule AppWeb.Router do
          use AppWeb, :router

          scope "/", AppWeb do
            get "/users", UserController, :index
            post "/users", UserController, :create # get "/trailing", UserController, :index
            put "/users/:id", UserController, :update
            post "/hooks/:provider", UserController, :hook
          end
        end
        ELIXIR
      "lib/app_web/controllers/user_controller.ex" => <<-ELIXIR,
        defmodule AppWeb.UserController do
          use AppWeb, :controller

          def index(conn, params) do
            page = Map.get(params, "page", "1")
            render(conn, :index, q: params["q"])
          end

          def create(conn, %{"user" => user_params}) do
            render(conn, :new, user: user_params)
          end

          def update(conn, %{"id" => id, "user" => %{"email" => email}}) do
            render(conn, :show, id: id, email: email)
          end

          def hook(conn, %{"provider" => provider} = params) do
            json(conn, %{provider: provider, event: params["event"]})
          end
        end
        ELIXIR
    })

    routes.keys.sort!.should eq(["GET /users", "POST /hooks/:provider", "POST /users", "PUT /users/:id"])
    routes["GET /users"].should eq(["page:query", "q:query"])
    routes["POST /users"].should eq(["user:form"])
    routes["PUT /users/:id"].should eq(["user:form"])
    routes["POST /hooks/:provider"].should eq(["event:form"])
  end
end

describe "Phoenix request reads" do
  it "isolates inline actions and skips examples, unrelated receivers and dynamic keys" do
    routes = phoenix_routes({
      "router.ex" => <<-EX,
        get "/first", PageController, :first
        get "/second", PageController, :second
        post "/save", PageController, :save
        EX
      "page_controller.ex" => <<-'EX',
        defmodule PageController do
          def first(conn, _), do: conn.params["one"]; def second(conn, _), do: conn.cookies["two"]
          def save(conn, params) do
            _ = ~S|conn.params["example"]|
            _ = 'conn.cookies["quoted"]'
            _ = other_conn.query_params["other"]
            _ = Other.get_req_header(conn, "unrelated")
            _ = conn.params["dynamic_#{key}"]
            _ = conn.body_params[ "field" ]
            _ = Map.get(conn.query_params, "sort", "asc")
            _ = Map.has_key?(params, "flag")
            _ = conn.req_cookies[~s(pref)]
            conn |> Plug.Conn.get_req_header("accept")
          end
        end
        EX
    })
    routes["GET /first"].should eq(["one:query"])
    routes["GET /second"].should eq(["two:cookie"])
    routes["POST /save"].should eq(["accept:header", "field:form", "flag:form", "pref:cookie", "sort:query"])
  end

  it "follows private helpers by receiver and arity, including default arguments" do
    routes = phoenix_routes({
      "router.ex" => <<-EX,
        get "/a", PageController, :first
        get "/b", PageController, :second
        EX
      "page_controller.ex" => <<-EX,
        defmodule PageController do
          def first(conn, params), do: conn |> pick()
          def second(conn, params) do
            _ = Other.pick(conn)
            _ = pick(other)
            _ = "pick(conn)"
            _ = pick(conn, 2)
            _ = choose(conn)
            params |> Map.fetch!("q")
          end
          defp pick(conn), do: conn.params["first"]
          defp pick(conn, _), do: Map.fetch(conn.cookies, "second")
          defp choose(conn, opts \\\\ []), do: conn |> get_req_header("accept")
        end
        EX
    })
    routes["GET /a"].should eq(["first:query"])
    routes["GET /b"].should eq(["accept:header", "q:query", "second:cookie"])
  end
end

describe "Phoenix controller module boundaries" do
  it "keeps operations, helpers and same-named actions in their own module" do
    routes = phoenix_routes({
      "router.ex" => <<-EX,
        get "/a", App.FirstController, :show
        get "/b", App.SecondController, :show
        EX
      "controllers.ex" => <<-'EX',
        defmodule App.FirstController do
          operation(:show, parameters: [lang: [in: :query]])
          def show(conn, params) do
            _ = quote do
              conn.params["quoted"]
              Map.get(params, "fake")
            end
            _ = "value=#{params["value"]}"
            pick(conn)
          end
          defp pick(conn), do: conn.query_params["first"]
        end
        defmodule App.SecondController do
          def show(conn, params) do
            _ = ~S|#{conn.params["raw"]}|
            _ = ~s|#{params["label"]}|
            pick(conn)
          end
          defp pick(conn), do: conn.cookies["second"]
        end
        EX
    })
    routes["GET /a"].should eq(["first:query", "lang:query", "value:query"])
    routes["GET /b"].should eq(["label:query", "second:cookie"])
  end
end
