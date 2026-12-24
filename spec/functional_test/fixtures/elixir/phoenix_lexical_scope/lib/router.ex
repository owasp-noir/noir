defmodule AppWeb.Router do
  use Phoenix.Router

  scope "/api" do
    get "/inside", A, :index
    end
  get "/outside", B, :show; post "/save", B, :create
end
