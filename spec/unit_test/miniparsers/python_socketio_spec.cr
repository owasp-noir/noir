require "spec"
require "../../../src/miniparsers/python_socketio"

private def socketio_events(source : String)
  Noir::PythonSocketIO.new(Noir::PythonSourceIndex.parse(source)).events
end

describe Noir::PythonSocketIO do
  it "distinguishes bare and called decorators on the same function" do
    events = socketio_events(<<-PY)
      from socketio import Server as Serve
      server = Serve()
      @server.event(namespace="/chat")
      @server.event
      def send(sid): pass
      server.on("submit", send, "/forms")
      PY
    events.map { |event| {event.namespace, event.name} }.sort!.should eq [
      {"", "send"}, {"chat", "send"}, {"forms", "submit"},
    ]
    events.map(&.handler.try(&.row)).uniq!.should eq [4]
  end

  it "only lists methods of registered, compatible namespaces" do
    events = socketio_events(<<-PY)
      import socketio
      server = socketio.AsyncServer()
      class Room(socketio.AsyncNamespace):
          async def on_join(self, sid): pass
          async def on_disconnect(self, sid): pass
      class Other(socketio.AsyncNamespace):
          async def on_unused(self, sid): pass
      room = Room(namespace='/chat')
      server.register_namespace(room)
      PY
    events.map { |event| {event.namespace, event.name} }.should eq [{"chat", "join"}]
  end

  it "ignores clients, lifecycle, dynamic values, shadowed servers and unused decorators" do
    socketio_events(<<-PY).should be_empty
      import socketio
      server = socketio.Server()
      @server.event
      def connect(sid, env): pass
      if False:
          @server.event
          def inactive(sid): pass
      server.on("not_registered")
      server.on("*", connect)
      server.on("unknown", connect, get_namespace())
      server.on(get_event(), connect)
      server.emit("sent", data)
      def register(server):
          @server.on("unrelated")
          def handler(): pass
      server = socketio.Client()
      @server.event
      def client_only(): pass
      PY
  end
end
