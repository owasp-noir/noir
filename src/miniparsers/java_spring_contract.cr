module Noir::TreeSitterJavaRouteExtractor
  # Keep the written arguments for each inheritance edge. Different
  # controllers can bind the same contract to unrelated request types.
  record ContractParent, name : String, arguments : Array(String)
  record Contract, parameters : Array(String), parents : Array(ContractParent), mapping : ClassMapping?

  def contract_parameters(decl, source) : Array(String)
    names = [] of String
    Noir::TreeSitter.each_named_child(decl) do |child|
      next unless Noir::TreeSitter.node_type?(child, "type_parameters")
      Noir::TreeSitter.each_named_arg(child) do |param|
        Noir::TreeSitter.each_named_child(param) do |identifier|
          next unless Noir::TreeSitter.node_type?(identifier, "type_identifier")
          names << Noir::TreeSitter.node_text(identifier, source)
          break
        end
      end
    end
    names
  end

  private def contract_parents(decl, source) : Array(ContractParent)
    parents = [] of ContractParent
    # Spring visits interfaces in declaration order before the superclass.
    Noir::TreeSitter.each_named_child(decl) do |clause|
      next unless Noir::TreeSitter.node_type(clause).in?("super_interfaces", "extends_interfaces")
      Noir::TreeSitter.each_named_arg(clause) do |list|
        Noir::TreeSitter.each_named_arg(list) { |node| parents << contract_parent(node, source) }
      end
    end
    if superclass = Noir::TreeSitter.field(decl, "superclass")
      if node = Noir::TreeSitter.first_named_arg(superclass)
        parents << contract_parent(node, source)
      end
    end
    parents
  end

  private def contract_parent(node, source) : ContractParent
    args = [] of String
    Noir::TreeSitter.each_named_child(node) do |child|
      next unless Noir::TreeSitter.node_type?(child, "type_arguments")
      Noir::TreeSitter.each_named_arg(child) { |arg| args << Noir::TreeSitter.node_text(arg, source) }
    end
    raw = strip_generic_arguments(Noir::TreeSitter.node_text(node, source))
    ContractParent.new(raw.split.last? || raw, args)
  end

  # Java dispatch uses erased parameter types. A varargs declaration is
  # already represented as an array by the parameter extractor.
  def erased_types(types : Array(String), bindings : Hash(String, String)? = nil, imports : Array(String)? = nil) : Array(String)
    types.map do |type|
      resolved = specialize(type, bindings)
      raw = resolved.includes?('<') ? strip_generic_arguments(resolved) : resolved
      # Preserve package identity for e.g. java.util.Date vs java.sql.Date.
      raw = raw.strip
      if imports && !raw.includes?('.')
        name = raw.partition('[')[0]
        if qualified = imports.find(&.ends_with?(".#{name}"))
          raw = qualified + raw.byte_slice(name.bytesize)
        end
      end
      raw
    end
  end

  # A type written with its package can override one written by simple
  # name, but two different explicit packages cannot be the same type.
  def same_signature?(left : Array(String), right : Array(String)) : Bool
    return false unless left.size == right.size
    left.each_with_index do |type, i|
      other = right[i]
      next if type == other
      return false if type.includes?('.') && other.includes?('.')
      return false unless type.rpartition('.')[2] == other.rpartition('.')[2]
    end
    true
  end

  # Substitute whole type variables, including in arrays and containers.
  # Bound expansion for a chain such as A<T> extends B<Pair<T,T>>.
  def specialize(type : String, bindings : Hash(String, String)?) : String
    return type if bindings.nil? || bindings.empty?
    if direct = bindings[type]?
      return direct
    end
    return type unless type.includes?('<') || type.includes?('[')
    size = type.bytesize
    type.gsub(/(?<![\w$.])[a-zA-Z_$][\w$]*/) do |name|
      value = bindings[name]? || name
      size += value.bytesize - name.bytesize
      return type if size > 4096
      value
    end
  end
end
