require "./python_source_index"

module Noir
  class PythonGradio
    alias Call = PythonSourceIndex::Call
    alias Declaration = PythonSourceIndex::Declaration
    record Api, path : String, row : Int32, handler : Declaration?

    private record Registration, name : String, owner : Int32?, row : Int32, handler : Declaration?

    private LISTENERS = %w[click submit change input select upload clear play pause stop stream edit
      release tick load unload focus blur like retry undo start_recording stop_recording]

    @blocks : Array(PythonSourceIndex::WithCall)
    @mounts = {} of Int32 => Array(String)

    def initialize(@index : PythonSourceIndex)
      @blocks = @index.with_calls.select do |context|
        init = @index.call_at_byte(context.start_byte)
        init && target(init) == "gradio.Blocks"
      end
    end

    def apis : Array(Api)
      registrations = [] of Registration
      @mounts.clear
      @index.calls.each_with_index do |call, i|
        next if call.branch.inactive?
        callee = target(call)
        if callee == "gradio.mount_gradio_app"
          register_mount(call)
          next
        end
        kind = registration(call, i, callee) || next
        next unless visible?(call)
        fn = call.definition_row.try { |row| @index.function_rows[row]? }
        arg = call.argument(kind == "gradio.on" ? 1 : 0, "fn")
        unless fn
          next if !arg || arg.value == "None"
          fn = @index.visible_binding(arg.value, call.scope, call.row).as?(Declaration)
        end
        name = api_name(call, kind, fn, arg) || next
        owner = case kind
                when "gradio.Interface", "gradio.ChatInterface" then call.start_byte
                when "server"                                   then binding_byte(call.receiver, call.scope, call.row)
                else                                                 block_at(call.row)
                end
        registrations << Registration.new(name, owner, call.row, fn)
      end
      @index.bare_decorators.each do |row, refs|
        fn = @index.function_rows[row]? || next
        refs.each do |ref|
          if @index.import_target(ref, fn.scope, row) == "gradio.api"
            registrations << Registration.new(fn.name, block_at(row), row, fn)
          elsif (receiver = ref.rchop?(".api")) && instance_type(receiver, fn.scope, row) == "gradio.Server"
            registrations << Registration.new(fn.name, binding_byte(receiver, fn.scope, row), row, fn)
          end
        end
      end
      expand_paths(registrations)
    end

    private def target(call)
      @index.import_target(call.callee, call.scope, call.row)
    end

    private def binding_byte(name, scope, row)
      binding = @index.visible_binding(name, scope, row)
      binding.start_byte if binding.is_a?(PythonSourceIndex::Assignment) && !binding.conditional
    end

    private def instance_type(name, scope, row)
      byte = binding_byte(name, scope, row) || return
      init = @index.call_at_byte(byte) || return
      target(init) if init.binding
    end

    private getter blocks_by_name : Hash(String?, Array(PythonSourceIndex::WithCall)) do
      @blocks.group_by(&.name)
    end

    # Blocks are in source order. When a nested block has just ended,
    # walk back through its parents, skipping unrelated siblings.
    private getter parents : Array(Int32) do
      stack = [] of Int32
      @blocks.map_with_index do |block, i|
        while (last = stack.last?) && @blocks[last].end_row < block.row
          stack.pop
        end
        parent = stack.last? || -1
        stack << i
        parent
      end
    end

    private def block_at(row)
      i = (@blocks.bsearch_index { |block| block.row > row } || @blocks.size) - 1
      while i >= 0
        block = @blocks[i]
        return block.start_byte if row <= block.end_row
        i = parents[i]
      end
    end

    private def registration(call, i, kind)
      return kind if kind.in?("gradio.Interface", "gradio.ChatInterface", "gradio.api", "gradio.on")
      if call.name == "api"
        return "server" if instance_type(call.receiver, call.scope, call.row) == "gradio.Server"
      end
      return unless LISTENERS.includes?(call.name)
      type = instance_type(call.receiver, call.scope, call.row)
      if !type && call.receiver.ends_with?(')')
        # The receiver in Button().click(...) is visited immediately after the outer call.
        init = @index.calls[i + 1]?
        type = target(init) if init && init.start_byte == call.start_byte && init.end_byte < call.end_byte
      end
      return "listener" if type.try(&.starts_with?("gradio."))
      "listener" if blocks_by_name[call.receiver]?.try(&.any? { |block| block.start_byte < call.start_byte && call.row <= block.end_row })
    end

    private def api_name(call, kind, fn, arg)
      key = kind == "server" ? "name" : "api_name"
      option = kind == "listener" ? call.argument(3, key) : call.args.find(&.keyword.==(key))
      if option && option.value != "None"
        name = @index.string_argument(option, call) || return
        return name unless name.strip.empty?
      end
      return fn.name if fn
      return unless arg && arg.kind.in?("identifier", "attribute")
      @index.import_target(arg.value, call.scope, call.row).try(&.split('.').last)
    end

    private def visible?(call)
      arg = call.args.find(&.keyword.==("api_visibility"))
      !arg || @index.string_argument(arg, call).in?("public", "undocumented")
    end

    private def register_mount(call)
      app = call.argument(1, "blocks") || return
      owner = binding_byte(app.value, call.scope, call.row) ||
              blocks_by_name[app.value]?.try(&.reverse_each.find { |block| block.scope == call.scope && block.row < call.row }).try(&.start_byte)
      return unless owner
      # Keep an empty list for dynamic mounts to avoid inventing a root path.
      paths = @mounts[owner] ||= [] of String
      path = call.argument(2, "path") || return
      prefix = @index.string_argument(path, call) || return
      paths << prefix.rstrip('/')
    end

    # Gradio disambiguates duplicate API names per app in registration order.
    private def expand_paths(registrations)
      result = [] of Api
      used = Hash(Int32, Hash(String, Int32)).new { |hash, key| hash[key] = {} of String => Int32 }
      registrations.sort_by!(&.row).each do |entry|
        name = entry.name.lstrip('/')
        next if name.empty? || name.includes?('/')
        if owner = entry.owner
          names = used[owner]
          # Each reserved name also tracks its last suffix. Explicit names
          # such as "run_1" can occupy a candidate between registrations.
          base = name
          if suffix = names[base]?
            loop do
              suffix += 1
              name = "#{base}_#{suffix}"
              break unless names.has_key?(name)
            end
            names[base] = suffix
          end
          names[name] = 0
        end
        prefixes = entry.owner.try { |id| @mounts[id]? } || [""]
        prefixes.each do |prefix|
          result << Api.new("#{prefix}/gradio_api/call/#{name}", entry.row, entry.handler)
        end
      end
      result
    end
  end
end
