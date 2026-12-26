require "./python_source_index"

module Noir
  class PythonSourceIndex
    # A factory can expose a different signature on a returned wrapper.
    # Only accept a single unconditional write, optionally through an alias.
    def factory_signature(row : Int32) : Array(Parameter)?
      handler = @function_rows[row]? || return
      scope = handler.scope || return
      writes = @assignments.select do |a|
        next false unless a.scope == scope && a.row > handler.end_row && a.name.ends_with?(".__signature__")
        receiver = a.name.rchop(".__signature__")
        next true if receiver == handler.name
        binding = visible_binding(receiver, scope, a.row)
        binding.is_a?(Assignment) && binding.value == handler.name && binding.row > handler.end_row && !binding.conditional
      end
      return unless writes.size == 1
      write = writes.first
      return if write.conditional
      call = @calls.find(&.start_byte.==(write.start_byte)) || return
      case import_target(call.callee, scope, call.row)
      when "inspect.signature"
        arg = call.argument(0, "obj") || return
        target = visible_binding(arg.value, scope, call.row)
        return unless target.is_a?(Declaration) && @function_rows.has_key?(target.row)
        return if @decorators.has_key?(target.row)
        target.params
      when "inspect.Signature"
        return [] of Parameter if call.args.empty?
        arg = call.argument(0, "parameters") || return
        list = arg.value
        if arg.kind == "identifier"
          binding = collection_binding(list, scope, call.row) || return
          list = binding.value
          row = binding.row
        else
          row = call.row
        end
        signature_parameters(list, scope, row)
      end
    end

    private def signature_parameters(list, scope, row) : Array(Parameter)?
      return if list.bytesize > 16384 || !list[0]?.in?('[', '(')
      source = "f(#{list})"
      syntax = PythonSourceIndex.parse(source)
      elements = syntax.calls.first?.try(&.args.first?).try(&.elements) || return
      return if elements.size > 64
      calls = syntax.calls.select(&.parent.==(0))
      return unless calls.size == elements.size
      params = [] of Parameter
      calls.each_with_index do |call, i|
        return unless elements[i] == source.byte_slice(call.start_byte, call.end_byte - call.start_byte)
        return unless import_target(call.callee, scope, row) == "inspect.Parameter"
        name = call.argument(0, "name").try(&.literal) || return
        return unless name.matches?(/\A[a-zA-Z_]\w*\z/) && params.none?(&.name.==(name))
        kind = call.argument(1, "kind").try(&.value) || return
        return unless import_target(kind, scope, row).in?("inspect.Parameter.POSITIONAL_OR_KEYWORD", "inspect.Parameter.KEYWORD_ONLY")
        type = call.keyword("annotation") || ""
        default = call.keyword("default") || ""
        default = "" if import_target(default, scope, row) == "inspect.Parameter.empty"
        params << Parameter.new(name, type, default)
      end
      params
    end
  end
end
