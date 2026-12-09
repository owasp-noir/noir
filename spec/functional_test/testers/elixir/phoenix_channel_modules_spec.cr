require "../../func_spec.cr"

build = ->(url : String) do
  ep = Endpoint.new(url, "SEND", [] of Param)
  ep.protocol = "ws"
  ep
end

expected_endpoints = [
  build.call("ws://other:*/other_event"),
  build.call("ws://room:*/room_event"),
  build.call("ws://room:*/room_later"),
]

tester = FunctionalTester.new("fixtures/elixir/phoenix_channel_modules/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)

tester.perform_tests
