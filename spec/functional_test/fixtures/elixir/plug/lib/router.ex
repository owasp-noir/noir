defmodule ElixirPlug.Router do
  @moduledoc """
  Regression guard: any route DSL snippet inside a `\"\"\"` heredoc
  (`@moduledoc` / `@doc` / `~S\"\"\"`) is documentation, not a real
  registration. None of the URLs below should surface as endpoints.

      get "/should-not-appear-doc", do: nil
      post "/should-not-appear-doc-post", do: nil
  """

  @doc ~S'''
  Same regression, for the alternate triple-single heredoc delimiter
  Phoenix uses in `verified_routes.ex`.

      get "/should-not-appear-triple-single", do: nil
  '''
  def docs, do: :ok

  use Plug.Router

  plug :match
  plug :dispatch

  # Basic route definitions
  get ~S|/hello| do
    send_resp(conn, 200, "Hello World!")
  end

  # Route with query parameters
  get "/search" do
    query = conn.query_params["q"]
    limit = conn.params["limit"]
    send_resp(conn, 200, "Search results for: #{query}")
  end

  post "/users" do
    send_resp(conn, 201, "User created")
  end

  # Route with body parameters
  post "/login" do
    username = conn.body_params["username"]
    password = conn.params["password"]
    send_resp(conn, 200, "Login attempt for: #{username}")
  end

  # Route with headers
  get "/protected" do
    auth = get_req_header(conn, "authorization")
    api_key = get_req_header(conn, "x-api-key")
    send_resp(conn, 200, "Protected resource")
  end

  # Route with cookies
  get "/profile" do
    session_id = conn.cookies["session_id"]
    conn = fetch_cookies(conn)
    user_pref = conn.cookies["user_preference"]
    send_resp(conn, 200, "User profile")
  end

  put "/users/:id" do
    id = conn.path_params["id"]
    send_resp(conn, 200, "User #{id} updated")
  end

  patch "/users/:id/profile" do
    send_resp(conn, 200, "Profile updated")
  end

  delete "/users/:id" do
    send_resp(conn, 204, "")
  end

  head "/health" do
    send_resp(conn, 200, "")
  end

  options "/api/*path" do
    send_resp(conn, 200, "")
  end

  # Forward to another router
  forward "/api", to: ElixirPlug.ApiRouter

  # Match with via option
  match "/webhook", via: [:post, :put] do
    {:ok, body, conn} = Plug.Conn.read_body(
      conn,
      length: 64_000
    )
    data = Jason.decode!(body)
    secret = data["secret"]
    _duplicate = data["secret"]
    _event = Map.fetch!(data, "event")
    _example = 'data["quoted"]'
    _sigil = ~S(log(data["sigil"]))
    _more_text = ~S|note; data["semicolon_sigil"]|
    # data["commented"]

    data = Jason.decode!(~s({"local": "value"}))
    _local = data["local"]
    send_resp(conn, 200, "Webhook received: #{secret}")
  end

  # Simple match (defaults to GET)
  match "/simple" do
    send_resp(conn, 200, "Simple match")
  end

  # RFC 10008 HTTP QUERY method (elixir-plug/plug#1319)
  query "/reports" do
    filters = conn.body_params["filters"]
    send_resp(conn, 200, "Report results")
  end

  # `via:` also accepts a single atom, not just a list
  match "/webhook-query", via: :query do
    body = ~s({"unrelated": "value"})
    data = Jason.decode!(body)
    _unrelated = data["unrelated"]
    send_resp(conn, 200, "Webhook query received")
  end

  # Catch-all route
  match _ do
    send_resp(conn, 404, "Not found")
  end
end
