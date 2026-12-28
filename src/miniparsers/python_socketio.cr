require "./python_source_index"

module Noir
  class PythonSocketIO
    alias Call = PythonSourceIndex::Call
    alias Declaration = PythonSourceIndex::Declaration
    record Event, name : String, namespace : String, row : Int32, handler : Declaration?

    @constructors : Hash(Int32, Call)

    def initialize(@index : PythonSourceIndex)
      @constructors = @index.calls.select(&.binding).to_h { |call| {call.start_byte, call} }
    end

    def events : Array(Event)
      result = [] of Event
      @index.calls.each do |call|
        next if call.branch.inactive?
        next unless call.name.in?("event", "on", "on_event", "register_namespace", "on_namespace")
        server = server_type(call.receiver, call.scope, call.row) || next
        if call.name.in?("register_namespace", "on_namespace")
          namespace_events(result, call, server)
        else
          add_registration(result, call, server == "flask_socketio.SocketIO")
        end
      end

      @index.bare_decorators.each do |row, decorators|
        fn = @index.function_rows[row]? || next
        decorators.each do |ref|
          next unless receiver = ref.rchop?(".event")
          next unless server_type(receiver, fn.scope, row)
          add_event(result, fn.name, "", row, fn)
        end
      end
      result
    end

    private def constructor(name, scope, row) : Call?
      binding = @index.visible_binding(name, scope, row)
      return unless binding.is_a?(PythonSourceIndex::Assignment)
      return if binding.conditional
      @constructors[binding.start_byte]?
    end

    private def server_type(name, scope, row)
      init = constructor(name, scope, row) || return
      target = @index.import_target(init.callee, init.scope, init.row)
      target if target.in?("socketio.Server", "socketio.AsyncServer", "flask_socketio.SocketIO")
    end

    private def string(arg, call) : String?
      return arg.literal if arg.literal
      return unless arg.kind == "identifier"
      binding = @index.visible_binding(arg.value, call.scope, call.row)
      binding.literal if binding.is_a?(PythonSourceIndex::Assignment) && !binding.conditional
    end

    private def namespace(call, position) : String?
      arg = call.argument(position, "namespace")
      return "" if !arg || arg.value == "None"
      string(arg, call).try(&.strip('/'))
    end

    private def add_registration(result, call, flask)
      return if call.name == "on_event" && !flask
      row = call.definition_row
      if row
        fn = @index.function_rows[row]? || return
        return if call.name == "on_event"
      else
        return if flask && call.name == "on"
        handler = call.argument(call.name == "event" ? 0 : 1, "handler") || return
        return if handler.value == "None"
        binding = @index.visible_binding(handler.value, call.scope, call.row)
        fn = binding.as?(Declaration)
      end
      if call.name == "event"
        event = fn.try(&.name) || return
      else
        arg = call.argument(0, flask ? "message" : "event") || return
        event = string(arg, call) || return
      end
      # Flask's on(message, namespace) differs from on(event, handler, namespace).
      position = flask && call.name == "on" ? 1 : 2
      # event() supplies the event name when forwarding arguments to on().
      position = flask ? 0 : 1 if row && call.name == "event"
      ns = namespace(call, position) || return
      add_event(result, event, ns, row || call.row, fn)
    end

    private def namespace_events(result, call, server)
      flask = server == "flask_socketio.SocketIO"
      return unless call.name == (flask ? "on_namespace" : "register_namespace")
      arg = call.argument(0, "namespace_handler") || return
      init = if arg.kind == "call"
               @index.calls.find { |item| item.start_byte == arg.start_byte }
             else
               constructor(arg.value, call.scope, call.row)
             end
      return unless init
      klass = @index.visible_binding(init.callee, init.scope, init.row)
      return unless klass.is_a?(Declaration) && @index.class_rows.has_key?(klass.row)
      base = case server
             when "flask_socketio.SocketIO" then "flask_socketio.Namespace"
             when "socketio.AsyncServer"    then "socketio.AsyncNamespace"
             else                                "socketio.Namespace"
             end
      return unless klass.bases.any? { |ref| @index.import_target(ref, klass.scope, klass.row) == base }
      ns = namespace(init, 0) || return
      methods = @index.methods_by_scope[klass.row]? || return
      methods.each do |fn|
        next unless name = fn.name.lchop?("on_")
        add_event(result, name, ns, fn.row, fn)
      end
    end

    private def add_event(result, name, namespace, row, fn)
      return if name.in?("", "connect", "disconnect", "connect_error", "*") || namespace == "*"
      result << Event.new(name, namespace, row, fn)
    end
  end
end
