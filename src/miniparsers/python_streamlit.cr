require "./python_source_index"

module Noir
  # Streamlit pages are navigable documents. Buttons and other widget
  # callbacks rerun a script and do not create additional HTTP routes.
  class PythonStreamlit
    alias TS = TreeSitter
    alias Call = PythonSourceIndex::Call

    record Page, path : String?, script : String?, row : Int32, scope : Int32?, default : Bool = false

    private RENDER = %w[set_page_config title header subheader write write_stream markdown text html
      dataframe table image audio video plotly_chart line_chart bar_chart map metric chat_input
      button selectbox text_input slider number_input checkbox form tabs columns radio]

    @page_calls = {} of Int32 => Call
    @visited = Set(Int32).new
    getter navigation : Call?
    getter entry_row : Int32?

    def initialize(@index : PythonSourceIndex)
      @index.calls.each do |call|
        next if call.branch.inactive?
        target = @index.import_target(call.callee, call.scope, call.row) || next
        case target
        when "streamlit.navigation"
          @navigation ||= call
        when "streamlit.Page"
          @page_calls[call.start_byte] = call
        else
          next if call.scope
          widget = target.lchop?("streamlit.") || next
          @entry_row ||= call.row if RENDER.includes?(widget.lchop("sidebar."))
        end
      end
    end

    # https://docs.streamlit.io/develop/concepts/multipage-apps/overview
    def self.script_name(script : String) : String?
      return unless script.ends_with?(".py")
      stem = File.basename(script, ".py")
      return if stem.starts_with?('.')
      match = stem.match(/\A([0-9]*)[_ -]*(.*)\z/) || return
      name = match[2].gsub(/[_ ]+/, "_").strip
      name = match[1] if name.empty?
      name = name.sub(/\A\p{So}\x{FE0F}?_?/, "")
      name unless name.empty?
    end

    def page_scripts
      @page_calls.each_value.compact_map do |call|
        arg = call.argument(0, "page") || next
        @index.string_argument(arg, call)
      end.to_a
    end

    def pages : Array(Page)
      result = [] of Page
      nav = @navigation || return result
      arg = nav.argument(0, "pages") || return result
      @visited.clear
      collect(result, arg.value, arg.start_byte, nav.scope, nav.row, 0)
      # The explicitly selected page, or otherwise the first page in
      # navigation order, is served only at the app root.
      unless result.empty?
        default = result.index(&.default) || 0
        result[default] = result[default].copy_with(path: "", default: true)
      end
      result
    end

    # Resolve only entries actually passed to navigation, including grouped
    # sections. Byte offsets join inline Page calls back to the source index.
    private def collect(result, text, offset, scope, row, depth) : Nil
      return if depth > 12 || !@visited.add?(offset)
      # An assigned Page already has its arguments indexed. Only an exact
      # span can bypass parsing, since chained calls share the start byte.
      if (call = @page_calls[offset]?) && call.end_byte == offset + text.bytesize
        registered_page(call).try { |page| result << page }
        return
      end
      TS.parse_python(text) do |root|
        statement = TS.first_named_arg(root) || next
        node = TS.first_named_arg(statement) || next
        visit(result, node, text, offset, scope, row, depth)
      end
    end

    private def visit(result, node, text, offset, scope, row, depth) : Nil
      return if depth > 12
      case TS.python_node_type(node)
      when "list", "tuple", "dictionary", "parenthesized_expression"
        TS.each_named_arg(node) { |child| visit(result, child, text, offset, scope, row, depth + 1) }
      when "pair"
        value = TS.field(node, "value") || return
        visit(result, value, text, offset, scope, row, depth + 1)
      when "call"
        call = @page_calls[offset + LibTreeSitter.ts_node_start_byte(node).to_i]? || return
        return unless call.end_byte == offset + LibTreeSitter.ts_node_end_byte(node).to_i
        page = registered_page(call) || return
        result << page
      when "identifier"
        name = TS.node_text(node, text)
        case binding = @index.visible_binding(name, scope, row)
        when PythonSourceIndex::Assignment
          return if binding.conditional
          collect(result, binding.value, binding.start_byte, binding.scope, binding.row, depth + 1)
        when PythonSourceIndex::Declaration
          result << Page.new(name, nil, binding.row, binding.row)
        end
      when "string"
        script = TreeSitterPythonRouteExtractor.string_literal(node, text) || return
        name = PythonStreamlit.script_name(script) || return
        result << Page.new(name, script, row, nil)
      end
    end

    private def registered_page(call)
      arg = call.argument(0, "page") || return
      if script = @index.string_argument(arg, call)
        return if script.includes?("://")
        name = PythonStreamlit.script_name(script) || return
      elsif arg.kind.in?("identifier", "attribute")
        fn = @index.visible_binding(arg.value, call.scope, call.row).as?(PythonSourceIndex::Declaration)
        name = fn.try(&.name) || @index.import_target(arg.value, call.scope, call.row).try(&.split('.').last)
      else
        return
      end
      if option = call.args.find(&.keyword.==("url_path"))
        name = @index.string_argument(option, call).try(&.strip.strip('/')) unless option.value == "None"
      end
      return if name.try(&.includes?('/'))
      Page.new(name, script, call.row, fn.try(&.row), call.keyword("default") == "True")
    end

    def query_keys(scope : Int32? = nil) : Array(String)
      query_keys_by_scope[scope]?.try(&.dup) || [] of String
    end

    # Collect shared and per-page reads in one traversal, even for apps
    # that register hundreds of function pages in a single module.
    private getter query_keys_by_scope : Hash(Int32?, Array(String)) do
      keys = Hash(Int32?, Array(String)).new { |h, k| h[k] = [] of String }
      @index.events.each do |event|
        case event.kind
        when .read?
          read = @index.reads[event.index]
          keys[read.scope] << read.key if query_params?(read)
        when .attribute?
          attr = @index.attributes[event.index]
          keys[attr.scope] << attr.name if !attr.invoked && query_params?(attr)
        when .call?
          call = @index.calls[event.index]
          next unless call.name == "get_all" && query_params?(call)
          arg = call.argument(0, "key") || next
          key = @index.string_argument(arg, call) || next
          keys[call.scope] << key
        end
      end
      keys.each_value(&.uniq!)
      keys
    end

    private def query_params?(access)
      @index.import_target(access.receiver, access.scope, access.row) == "streamlit.query_params"
    end
  end
end
