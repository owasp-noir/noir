require "./ruby_source_index"

module Noir::RubyRequestExtractor
  extend self

  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode

  record Parameter, name : String, type : String
  ACCESSORS   = {"fetch", "dig", "fetch_values", "values_at"}
  COLLECTIONS = {"param" => "query", "params" => "query", "headers" => "header", "cookies" => "cookie"}

  @@cache = Hash({UInt64, UInt64}, Array(Parameter)).new
  @@mutex = Mutex.new

  ExtractionResultCache.register_clearer do
    @@mutex.synchronize { @@cache.clear }
  end

  def extract(source : String, collections : Hash(String, String) = COLLECTIONS, *, shadowed : Array(String)? = nil) : Array(Parameter)
    # Cache only the extracted fields, not every call/body in the handler.
    # The mapping hash includes key/value associations and ignores order.
    context = shadowed ? {collections, shadowed}.hash : collections.hash
    key = {ExtractionResultCache.source_fingerprint(source), context.to_u64!}
    if cached = @@mutex.synchronize { @@cache[key]? }
      return cached.dup
    end

    # Most handlers have no request reads. A permissive text gate avoids a
    # parse and a retained whole-source index for those handlers. Receiver
    # roots also admit wrapped/whitespace-separated chains in custom maps.
    candidate = collections.any? do |receiver, _|
      root = receiver.includes?('.') ? receiver.partition('.').first : receiver
      source.includes?(root)
    end
    unless candidate || source.includes?("HTTP_")
      # Negative results need caching too: repeated substring scans cost
      # more than a warm fingerprint lookup for handlers with no fields.
      return @@mutex.synchronize { ExtractionResultCache.store_capped(@@cache, key, [] of Parameter) }.dup
    end

    reads = [] of Parameter
    calls = [] of Parameter
    TS.parse_ruby(source) { |root| visit(root, source, collections, reads, calls, shadowed || [] of String) }
    result = reads.concat(calls).uniq!
    @@mutex.synchronize { ExtractionResultCache.store_capped(@@cache, key, result) }.dup
  end

  private def visit(node : Node, source : String, collections : Hash(String, String), reads : Array(Parameter), calls : Array(Parameter), shadowed : Array(String))
    kind = TS.node_type(node)
    # A declaration inside a handler has its own request context.
    return if kind.in?("method", "singleton_method", "class", "module")

    if kind.in?("block", "do_block", "lambda") && (parameters = TS.field(node, "parameters"))
      shadowed = shadowed + RubyParameterBindings.names(parameters, source)
    end

    if kind == "element_reference"
      unless RubySourceIndex.write_only?(node)
        if object = TS.field(node, "object")
          key = nil.as(Node?)
          TS.each_named_arg(node) { |child| key ||= child unless child.id == object.id }
          if key && (param = parameter(RubySourceIndex.receiver_name(object, source), key, source, collections, shadowed))
            reads << param
          end
        end
      end
    elsif kind == "call"
      method = AST.field_text(node, "method", source)
      if ACCESSORS.includes?(method) && (object = TS.field(node, "receiver"))
        receiver = RubySourceIndex.receiver_name(object, source)
        each_accessor_key(node, method) do |key|
          parameter(receiver, key, source, collections, shadowed).try { |param| calls << param }
        end
      end
    end
    TS.each_named_child(node) { |child| visit(child, source, collections, reads, calls, shadowed) }
  end

  # Hash#dig/fetch identify one top-level key; the plural accessors read all.
  def each_accessor_key(node : Node, method : String, & : Node ->)
    arguments = TS.field(node, "arguments") || return
    multiple = method.in?("fetch_values", "values_at")
    TS.each_named_arg(arguments) do |key|
      yield key
      break unless multiple
    end
  end

  private def parameter(receiver : String, key : Node, source : String, collections : Hash(String, String), shadowed : Array(String)) : Parameter?
    return if shadowed.any? { |name| receiver == name || receiver.starts_with?("#{name}.") }
    type = collections[receiver]?
    return unless type || receiver == "request.env"
    name = RubySourceIndex.literal(key, source) || return
    return if name.empty?
    return Parameter.new(name, type) if type && type != "rack_env"
    if name.starts_with?("HTTP_") && name != "HTTP_VERSION"
      Parameter.new(name.lchop("HTTP_").split('_').map(&.capitalize).join('-'), "header")
    end
  end
end
