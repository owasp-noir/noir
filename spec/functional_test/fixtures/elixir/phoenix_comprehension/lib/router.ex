defmodule LoopsWeb.Router do
  use Phoenix.Router

  @legal_pages [
    {"/legal/privacy", :privacy},
    {"/legal/cookies", :cookies}
  ]

  defmacro macro_pages do
    quote do
      for page <- ["/m/one", "/m/two"] do
        get page, PageController, :macro_page
      end
    end
  end

  scope "/", LoopsWeb do
    for {path, action} <- [{"/about", :about}, {"/terms", :terms}] do
      get path, PageController, action
    end
  end

  scope "/" do
    for {p, ctrl, act} <- [{"/ctl/files", LoopsWeb.FileController, :listing}, {"/ctl/teams", LoopsWeb.TeamController, :roster}] do
      get p, ctrl, act
    end
  end

  scope "/", LoopsWeb do
    for name <- ["daily", "weekly"] do
      get "/reports/#{name}", PageController, :report
    end

    for {prefix, act} <- [{"/s1", :scoped_one}, {"/s2", :scoped_two}] do
      scope prefix do
        get "/x", PageController, act
      end
    end

    for {path, action} <- @legal_pages do
      get path, PageController, action
    end

    for {path, action} <- [{"/help", :help}, {"/faq", :faq}] do
      get path, PageController, action
    end

    for {path, action} <- [{"/hooks/a", :hook_a}] do
      post path, PageController, action
    end

    for {p, a} <- [{"/vis", :vis}, {"/hid", :hidden}], a != :hidden do
      get p, PageController, a
    end

    for path <- ~w(/multi/a /multi/b) do
      get path, PageController, :multi
    end

    Enum.each(["/each/a", "/each/b"], fn p ->
      get p, PageController, :each
    end)

    for res <- ["/things"] do
      resources res, PageController, only: [:index, :show]
    end

    macro_pages()
  end

  # Not literal tables: nothing is reported for these.
  scope "/", LoopsWeb do
    for {p, a} <- LoopsWeb.RouteTable.pages() do
      get p, PageController, a
    end

    for {p, a} <- [{"/gated", :gated}], allowed?(a) do
      get p, PageController, a
    end

    scope base_path() do
      get "/leak", PageController, :leak
    end
  end

  scope "/mixed", LoopsWeb do
    get "/lit-before", PageController, :lit_before

    for {path, action} <- [{"/in-loop", :in_loop}] do
      get path, PageController, action
    end

    get "/lit-after", PageController, :lit_after
  end
end
