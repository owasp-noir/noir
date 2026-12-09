defmodule MyAppWeb.UserSocket do
  use Phoenix.Socket

  channel "other:*", MyAppWeb.OtherChannel
  channel "room:*", MyAppWeb.RoomChannel
end
