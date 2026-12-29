require "../../spec_helper"
require "file_utils"
require "../../../src/models/code_locator"
require "../../../src/analyzer/analyzers/elixir/absinthe"
require "../../../src/analyzer/analyzers/elixir/elixir_phoenix"
require "../../../src/analyzer/analyzers/elixir/phoenix_channel"

private def scan_absinthe_project_endpoints(files : Hash(String, String)) : Array(Endpoint)
  temp_dir = File.tempname("absinthe_projects")
  CodeLocator.instance.clear_all
  files.each do |name, content|
    path = File.join(temp_dir, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    CodeLocator.instance.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Elixir::Absinthe.new(options).analyze
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

private def scan_absinthe_projects(files : Hash(String, String)) : Array(String)
  scan_absinthe_project_endpoints(files).map(&.url).sort!
end

private def scan_phoenix_routes(files : Hash(String, String)) : Array(String)
  temp_dir = File.tempname("phoenix_routes")
  CodeLocator.instance.clear_all
  files.each do |name, content|
    path = File.join(temp_dir, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    CodeLocator.instance.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Elixir::Phoenix.new(options).analyze.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

private def scan_phoenix_channels(files : Hash(String, String)) : Array(String)
  temp_dir = File.tempname("phoenix_channels")
  CodeLocator.instance.clear_all
  files.each do |name, content|
    path = File.join(temp_dir, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
    CodeLocator.instance.register_file(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Elixir::PhoenixChannel.new(options).analyze.map(&.url).sort!
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe "Absinthe Mix project namespaces" do
  it "resolves same-named imported objects within their own project" do
    endpoints = scan_absinthe_projects({
      "alpha/mix.exs"       => "defmodule Alpha.MixProject do\nend\n",
      "alpha/lib/schema.ex" => <<-ELIXIR,
        defmodule Alpha.Schema do
          use Absinthe.Schema
          query do
            import_fields :shared
          end
        end
        ELIXIR
      "alpha/lib/shared.ex" => <<-ELIXIR,
        defmodule Alpha.Shared do
          use Absinthe.Schema.Notation
          object :shared do
            field :alpha_only, :string
          end
        end
        ELIXIR
      "beta/mix.exs"       => "defmodule Beta.MixProject do\nend\n",
      "beta/lib/schema.ex" => <<-ELIXIR,
        defmodule Beta.Schema do
          use Absinthe.Schema
          query do
            import_fields :shared
          end
        end
        ELIXIR
      "beta/lib/shared.ex" => <<-ELIXIR,
        defmodule Beta.Shared do
          use Absinthe.Schema.Notation
          object :shared do
            field :beta_only, :string
          end
        end
        ELIXIR
    })

    endpoints.should eq([
      "/graphql#Query.alphaOnly",
      "/graphql#Query.betaOnly",
    ])
  end
end

describe "Absinthe documentation accuracy" do
  it "ignores field examples and block delimiters inside heredocs" do
    endpoints = scan_absinthe_projects({
      "lib/schema.ex" => <<-ELIXIR,
        defmodule App.Schema do
          use Absinthe.Schema

          query do
            @desc """
            field :ghost, :string do
              resolve fn _, _ -> {:ok, "ignored"} end
            end
            """
            field :health, :string
          end
        end
        ELIXIR
    })

    endpoints.should eq(["/graphql#Query.health"])
  end
end

describe "Absinthe custom root names" do
  it "recognizes named root blocks with parenthesized options" do
    endpoints = scan_absinthe_project_endpoints({
      "lib/schema.ex" => <<-ELIXIR,
        defmodule App.Schema do
          use Absinthe.Schema
          query(description: "The root query", name: "RootQuery") do
            field :health, :string
          end
        end
        ELIXIR
    })

    endpoints.map(&.url).should eq(["/graphql#Query.health"])
    endpoints.flat_map { |endpoint| endpoint.tags.map(&.description) }.should contain("RootQuery")
  end
end

describe "Absinthe field argument depth" do
  it "does not treat resolver code as schema arguments" do
    endpoints = scan_absinthe_project_endpoints({
      "lib/schema.ex" => <<-ELIXIR,
        defmodule App.Schema do
          use Absinthe.Schema
          query do
            field :user, :user do
              arg :id, :id
              resolve fn _root, args, _resolution ->
                case args do
                  arg :ghost, :string
                end
              end
            end
          end
        end
        ELIXIR
    })

    endpoints.first.params.map(&.name).should eq(["id", "graphql_query_user"])
  end
end

describe "Phoenix singular resources" do
  it "emits singleton REST routes without an id segment" do
    routes = scan_phoenix_routes({
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule AppWeb.Router do
          use AppWeb, :router
          resource "/session", SessionController
        end
        ELIXIR
    })

    routes.should eq([
      "DELETE /session",
      "GET /session",
      "GET /session/edit",
      "GET /session/new",
      "PATCH /session",
      "POST /session",
      "PUT /session",
    ])
  end
end

describe "Phoenix route path validation" do
  it "ignores route-like calls without absolute paths across the DSL" do
    routes = scan_phoenix_routes({
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule AppWeb.Router do
          use AppWeb, :router
          get "users", UserController, :index
          socket "users", UserSocket
          live "dashboard", DashboardLive
          live_dashboard "admin"
          forward "mailbox", MailboxPlug
          match "status", StatusController, :show, via: [:get]
          match :get, "status", StatusController, :show
          resource "session", SessionController
          resources "users", UserController
          get "/health", HealthController, :show
        end
        ELIXIR
    })

    routes.should eq(["GET /health"])
  end
end

describe "Phoenix module attribute scope paths" do
  it "resolves attributes in positional and keyword scope paths" do
    routes = scan_phoenix_routes({
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule AppWeb.Router do
          use AppWeb, :router
          @api_prefix "/api/" <> "v1"
          @admin_prefix "/admin"

          scope @api_prefix, AppWeb do
            get "/health", HealthController, :show
          end

          scope path: @admin_prefix, alias: AppWeb do
            get "/users", UserController, :index
          end
        end
        ELIXIR
    })

    routes.should eq([
      "GET /admin/users",
      "GET /api/v1/health",
    ])
  end
end

describe "Phoenix route macro comments" do
  it "does not expand route examples from trailing comments" do
    routes = scan_phoenix_routes({
      "lib/app_web/router_macros.ex" => <<-ELIXIR,
        defmodule AppWeb.RouterMacros do
          defmacro routes do
            quote do
              get "/real", RealController, :show # get "/fake", FakeController, :show
            end
          end
        end
        ELIXIR
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule AppWeb.Router do
          use AppWeb, :router
          AppWeb.RouterMacros.routes()
        end
        ELIXIR
    })

    routes.should eq(["GET /real"])
  end

  it "ignores route macros shown only in module documentation" do
    routes = scan_phoenix_routes({
      "lib/app_web/router_macros.ex" => <<-ELIXIR,
        defmodule AppWeb.RouterMacros do
          @moduledoc """
          defmacro __using__(_opts) do
            quote do
              get "/ghost", GhostController, :show
            end
          end
          """
        end
        ELIXIR
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule AppWeb.Router do
          use AppWeb.RouterMacros
        end
        ELIXIR
    })

    routes.should be_empty
  end
end

describe "Phoenix route macro module scopes" do
  it "keeps qualified macros attached to their defining modules in one file" do
    routes = scan_phoenix_routes({
      "lib/app_web/router_macros.ex" => <<-ELIXIR,
        defmodule App.OneMacros do
          defmacro routes do
            quote do
              get "/one", OneController, :index
            end
          end
        end

        defmodule App.TwoMacros do
          defmacro routes do
            quote do
              get "/two", TwoController, :index
            end
          end
        end
        ELIXIR
      "lib/app_web/router.ex" => <<-ELIXIR,
        defmodule App.Router do
          use AppWeb, :router
          App.TwoMacros.routes()
        end
        ELIXIR
    })

    routes.should eq(["GET /two"])
  end

  it "rejects ambiguous bare macro names but keeps qualified calls" do
    routes = scan_phoenix_routes({
      "lib/one_macros.ex" => <<-ELIXIR,
        defmodule App.OneMacros do
          defmacro routes do
            quote do
              get "/one", OneController, :index
            end
          end
        end
        ELIXIR
      "lib/two_macros.ex" => <<-ELIXIR,
        defmodule App.TwoMacros do
          defmacro routes do
            quote do
              get "/two", TwoController, :index
            end
          end
        end
        ELIXIR
      "lib/unqualified_router.ex" => <<-ELIXIR,
        defmodule App.UnqualifiedRouter do
          use AppWeb, :router
          routes()
        end
        ELIXIR
      "lib/qualified_router.ex" => <<-ELIXIR,
        defmodule App.QualifiedRouter do
          use AppWeb, :router
          App.OneMacros.routes()
        end
        ELIXIR
    })

    routes.should eq(["GET /one"])
  end
end

describe "Phoenix channel topic resolution" do
  it "keeps same-named channels isolated by Mix project" do
    endpoints = scan_phoenix_channels({
      "alpha/mix.exs"       => "defmodule Alpha.MixProject do\nend\n",
      "alpha/lib/socket.ex" => <<-ELIXIR,
        defmodule Alpha.Socket do
          use Phoenix.Socket
          channel "alpha:*", RoomChannel
        end
        ELIXIR
      "alpha/lib/room_channel.ex" => <<-ELIXIR,
        defmodule App.RoomChannel do
          use Phoenix.Channel
          def handle_in("from_alpha", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
      "beta/mix.exs"       => "defmodule Beta.MixProject do\nend\n",
      "beta/lib/socket.ex" => <<-ELIXIR,
        defmodule Beta.Socket do
          use Phoenix.Socket
          channel "beta:*", RoomChannel
        end
        ELIXIR
      "beta/lib/room_channel.ex" => <<-ELIXIR,
        defmodule App.RoomChannel do
          use Phoenix.Channel
          def handle_in("from_beta", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
    })

    endpoints.should eq([
      "ws://alpha:*/from_alpha",
      "ws://beta:*/from_beta",
    ])
  end

  it "ignores channel-like declarations outside socket modules" do
    endpoints = scan_phoenix_channels({
      "lib/router.ex" => <<-ELIXIR,
        defmodule App.Router do
          def channel(topic, module), do: {topic, module}
          channel "room:*", App.RoomChannel
        end
        ELIXIR
      "lib/room_channel.ex" => <<-ELIXIR,
        defmodule App.RoomChannel do
          use Phoenix.Channel
          def handle_in("ping", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
    })

    endpoints.should be_empty
  end

  it "does not map one short channel name to multiple modules" do
    endpoints = scan_phoenix_channels({
      "lib/socket.ex" => <<-ELIXIR,
        defmodule App.Socket do
          use Phoenix.Socket
          channel "room:*", RoomChannel
        end
        ELIXIR
      "lib/app_one/room_channel.ex" => <<-ELIXIR,
        defmodule AppOne.RoomChannel do
          use Phoenix.Channel
          def handle_in("first", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
      "lib/app_two/room_channel.ex" => <<-ELIXIR,
        defmodule AppTwo.RoomChannel do
          use Phoenix.Channel
          def handle_in("second", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
    })

    endpoints.should be_empty
  end

  it "marks concatenated topic prefixes as wildcard routes" do
    endpoints = scan_phoenix_channels({
      "lib/socket.ex" => <<-ELIXIR,
        defmodule App.Socket do
          use Phoenix.Socket
          channel "room:" <> _user_id, App.RoomChannel
        end
        ELIXIR
      "lib/room_channel.ex" => <<-ELIXIR,
        defmodule App.RoomChannel do
          use Phoenix.Channel
          def handle_in("ping", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
    })

    endpoints.should eq(["ws://room:*/ping"])
  end

  it "preserves every topic mapped to one channel" do
    endpoints = scan_phoenix_channels({
      "lib/socket.ex" => <<-ELIXIR,
        defmodule App.Socket do
          use Phoenix.Socket
          channel "room:*", App.RoomChannel
          channel "lobby:*", App.RoomChannel
        end
        ELIXIR
      "lib/room_channel.ex" => <<-ELIXIR,
        defmodule App.RoomChannel do
          use Phoenix.Channel
          def handle_in("ping", _payload, socket), do: {:noreply, socket}
        end
        ELIXIR
    })

    endpoints.should eq(["ws://lobby:*/ping", "ws://room:*/ping"])
  end
end

describe "Phoenix route literals" do
  it "recognizes sigil-only routes, scopes and resources" do
    routes = scan_phoenix_routes({
      "router.ex" => <<-EX,
        scope path: ~s(/api) do
          get ~S|/status|, StatusController, :show
          resources ~s(/items), ItemController, only: [:index, # :delete
            :create]
        end
        EX
    })
    routes.should eq(["GET /api/items", "GET /api/status", "POST /api/items"])
  end

  it "does not promote children of unresolved scopes or resources to the root" do
    routes = scan_phoenix_routes({
      "router.ex" => <<-EX,
        scope @missing do
          get "/wrong", PageController, :index
        end
        resources dynamic_path(), ItemController do
          get "/wrong", ItemController, :show
        end
        get "/ok", PageController, :show
        EX
    })
    routes.should eq(["GET /ok"])
  end
end

describe "Phoenix path literals" do
  it "decodes static paths and normalizes only active interpolation sites" do
    routes = scan_phoenix_routes({
      "router.ex" => <<-'EX',
        scope "/\x61pi" do
          get "/\u{D55C}글", PageController, :show
          get "/raw/\#{name}", PageController, :show
          get "/template/#{name}", PageController, :show
          get "/mixed/한\#{raw}/\x61/#{@version}", PageController, :show
          get ~S|/plain/#{name}|, PageController, :show
        end
        EX
    })
    routes.should eq([
      %q(GET /api/mixed/한#{raw}/a/{version}),
      %q(GET /api/plain/#{name}),
      %q(GET /api/raw/#{name}),
      "GET /api/template/{name}",
      "GET /api/한글",
    ])
  end
end
