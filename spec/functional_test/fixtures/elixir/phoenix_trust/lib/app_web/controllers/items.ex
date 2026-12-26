defmodule AppWeb.Api.Items do
  use AppWeb, :controller
  use OpenApiSpex.ControllerSpecs

  operation(:index,
    summary: "List items",
    parameters: [
      limit: [in: :query, type: :integer],
      cursor: [
        in: :query,
        type: :string
      ]
    ]
  )

  def index(conn, _params) do
    json(conn, App.Items.list(conn.assigns.api_key, conn.query_params))
  end

  operation :update,
    summary: "Update an item ]",
    parameters: [
      Operation.parameter(:locale, :header, :string, "Locale"),
      # ignored: [in: :query]
      notify: [description: "With [brackets], commas", in: :query, type: :boolean],
      metadata: [schema: [in: :query]]
    ]

  @doc """
  Example from a different API:
  operation(:index, parameters: [ghost: [in: :query]])
  """
  def update(
        %Plug.Conn{
          assigns: %{api_key: key}
        } = conn,
        %{"name" => name}
      ) do
    json(conn, App.Items.rename(key, name))
  end

  defmodule Internal do
    operation(:index, parameters: [unrelated: [in: :query]])
  end
end
