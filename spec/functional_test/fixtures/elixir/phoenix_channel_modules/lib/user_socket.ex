defmodule MyAppWeb.UserSocket do
  use Phoenix.Socket

  @doc """
  Example socket mapping:
  channel "documented:*", MyAppWeb.DocumentedChannel
  """

  # channel "commented:*", MyAppWeb.CommentedChannel
  channel "other:*", MyAppWeb.OtherChannel
  channel "room:*", MyAppWeb.RoomChannel
end

defmodule MyAppWeb.DocumentedChannel do
  use Phoenix.Channel

  def handle_in("documented_event", _payload, socket), do: {:noreply, socket}
end
