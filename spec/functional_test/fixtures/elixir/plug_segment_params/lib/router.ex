defmodule SegmentPlug.Router do
  use Plug.Router

  plug :match
  plug :dispatch

  get "/api/v:version/pages/:id" do
    send_resp(conn, 200, conn.query_params["lang"])
  end

  get "/assets/css-:md5", do: send_resp(conn, 200, "")

  match "/rel:major/:minor", via: [:get, :post] do
    send_resp(conn, 200, "")
  end

  get "/pages/:id" do
    send_resp(conn, 200, "")
  end

  forward "/admin", to: SegmentPlug.AdminRouter

  match _ do
    send_resp(conn, 404, "")
  end
end
