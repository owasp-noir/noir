defmodule SegmentWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  scope "/", SegmentWeb do
    # A param may follow a literal prefix inside a segment.
    get "/api/v:version/pages/:id", VersionedPageController, :show
    get "/fam/pre-:slug/a", FamilyController, :a
    get "/fam/item_:sku", FamilyController, :b
    get "/fam/rel:major/:minor/c", FamilyController, :c
    get "/fam/x:one/y:two", FamilyController, :d
    match :get, "/fam/m:ver/e", FamilyController, :e
    resources "/fam/r:ver/items", FamilyItemController, only: [:index, :show]
    live "/fam/lv:ver/dash", FamLive, :index
    get "/fam/glob/pre*rest", FamilyController, :i

    # Whole-segment params and a forward mount read as before.
    get "/events/:id", EventController, :show
    get "/files/*path", FileController, :show
    forward "/jobs", JobsPlug
  end

  scope "/fam/s:tenant", SegmentWeb do
    get "/f", FamilyController, :f

    scope "/n:inner" do
      get "/g", FamilyController, :g
    end
  end
end
