defmodule SegmentPlug.AdminRouter do
  use Plug.Router

  plug :match
  plug :dispatch

  get "/r:ver/users" do
    send_resp(conn, 200, "")
  end
end
