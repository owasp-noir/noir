defmodule MyAppWeb.OtherChannel do
  use Phoenix.Channel

  # This commented handler is not an event.
  # def handle_in("commented", _payload, socket), do: {:noreply, socket}

  @doc """
  def handle_in("documented", _payload, socket), do: {:noreply, socket}
  """
  def handle_in("other_event", _payload, socket), do: {:noreply, socket}
end

defmodule MyAppWeb.RoomChannel do
use(Phoenix.Channel)

def handle_in("room_event", _payload, socket) do
  {:noreply, socket}
end
def handle_in("room_later", _payload, socket), do: {:noreply, socket}
end

defmodule MyAppWeb.Helper do
  def handle_in("helper_event", _payload, socket), do: {:noreply, socket}
end
