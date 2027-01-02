require "../../miniparsers/php_calls"
require "../../miniparsers/php_handler_reference"
require "../../miniparsers/php_names"
require "../../models/endpoint"

# Follows a route's controller reference to the method that serves it, for the
# micro-frameworks (such as Flight) whose routes name a class instead of holding
# a closure.
#
# It is a mixin because only some `PhpEngine` adapters dispatch this way. The
# includer supplies `read_file_content`, `get_files_by_basename` and
# `composer_project_root`.
module Analyzer::Php::HandlerClasses
  # A declared class, with what resolving the names inside it takes.
  record HandlerClass, path : String, parser : Noir::PhpBlockParser, node : Noir::PhpBlockParser::Node,
    imports : Hash(String, String), namespace : String? do
    def name : String
      node.name || ""
    end

    def text(node : Noir::PhpBlockParser::Node) : String
      parser.text(node.body)
    end

    def line(pos : Int32) : Int32
      parser.lexer.line_at(pos)
    end

    def qualify(ref : String) : String
      Noir::PhpNames.qualify(ref, imports, namespace)
    end

    def parent : String?
      head = parser.lexer.masked[node.start...node.body.begin].join
      head.match(/\bextends\s+(\\?[A-Za-z_\x80-\x{10ffff}][\w\\\x80-\x{10ffff}]*)/i).try { |m| qualify(m[1]) }
    end
  end

  # The method a route dispatches to. `bodies` holds its own body first, then
  # those of the methods of the same object it calls.
  record HandlerMethod, handler : Handler, path : String, line : Int32, bodies : Array(String)

  # Bounds for a hostile or cyclic class graph.
  MAX_HANDLER_PARENTS = 16
  MAX_HANDLER_BODIES  = 32

  @handler_classes = {} of Tuple(String, String) => HandlerClass?
  @handler_classes_lock = Mutex.new

  # The classes a route file declares itself, by lowercase qualified name.
  protected def local_handler_classes(path : String, content : String, parser : Noir::PhpBlockParser) : Hash(String, HandlerClass)
    found = {} of String => HandlerClass
    return found unless content.matches?(/\bclass\s/i)
    classes = parser.declarations.select(&.kind.class?)
    return found if classes.empty?
    imports = Noir::PhpNames.imports(content)
    namespace = handler_namespace(parser)
    classes.each do |node|
      klass = HandlerClass.new(path, parser, node, imports, namespace)
      found[klass.qualify("namespace\\#{klass.name}").downcase] ||= klass
    end
    found
  end

  # nil when the class is not in the scan or has no such concrete method.
  protected def handler_method(ref : Noir::PhpHandlerReference, from : String, local : Hash(String, HandlerClass)) : HandlerMethod?
    klass = handler_class(ref.class_name, from, local) || return
    owner, node = handler_member(klass, ref.method_name, from, local) || return
    line = owner.line(node.start)
    handler = Handler.new("#{klass.name}::#{node.name}", owner.path, line)
    HandlerMethod.new(handler, owner.path, owner.line(node.body.begin), handler_bodies(klass, owner, node, from, local))
  end

  private def handler_class(fqcn : String, from : String, local : Hash(String, HandlerClass)) : HandlerClass?
    local[fqcn.downcase]? || begin
      root = composer_project_root(from)
      @handler_classes_lock.synchronize do
        # The basename index uses the exact spelling of the PSR-4 filename.
        key = {root, fqcn}
        @handler_classes.fetch(key) { @handler_classes[key] = find_handler_class(fqcn, root) }
      end
    end
  end

  # PSR-4 names the file after the class. Two apps of a monorepo can declare
  # the same name: the route's own app wins, and a class outside it counts
  # only when there is no other candidate.
  private def find_handler_class(fqcn : String, root : String) : HandlerClass?
    found = get_files_by_basename("#{fqcn.rpartition('\\').last}.php").compact_map do |path|
      content = read_file_content(path)
      parser = Noir::PhpBlockParser.new(content)
      # Collected here, under the lock, and only read by the workers.
      parser.calls
      local_handler_classes(path, content, parser)[fqcn.downcase]?
    end
    found.find { |klass| composer_project_root(klass.path) == root } || (found.first if found.size == 1)
  end

  private def handler_namespace(parser : Noir::PhpBlockParser) : String?
    parser.lexer.masked.join.match(/\bnamespace\s+([A-Za-z_\x80-\x{10ffff}][\w\\\x80-\x{10ffff}]*)\s*[;{]/i).try(&.[1])
  end

  # The class of `klass`'s hierarchy that defines `name`, and the method.
  private def handler_member(klass : HandlerClass, name : String, from : String, local : Hash(String, HandlerClass)) : Tuple(HandlerClass, Noir::PhpBlockParser::Node)?
    MAX_HANDLER_PARENTS.times do
      node = klass.node.children.find { |child| child.kind.method? && child.name.try(&.compare(name, case_insensitive: true)) == 0 }
      return node.braced? ? {klass, node} : nil if node
      parent = klass.parent || return
      klass = handler_class(parent, from, local) || return
    end
    nil
  end

  # $this and static dispatch from the called class. self and parent are
  # relative to the class that declares the current method.
  private def handler_bodies(klass : HandlerClass, owner : HandlerClass, node : Noir::PhpBlockParser::Node,
                             from : String, local : Hash(String, HandlerClass)) : Array(String)
    bodies = [] of String
    seen = Set(Tuple(String, Int32)).new
    pending = Deque{ {owner, node} }
    while (current = pending.shift?) && bodies.size < MAX_HANDLER_BODIES
      owner, node = current
      next unless seen.add?({owner.path, node.start})
      bodies << owner.text(node)
      owner.parser.calls.each do |call|
        next unless node.body.includes?(call.start)
        target = case call.receiver.downcase
                 when "$this", "static" then klass
                 when "self"            then owner
                 when "parent"          then owner.parent.try { |name| handler_class(name, from, local) }
                 end
        target.try { |start| handler_member(start, call.name, from, local) }.try { |member| pending << member }
      end
    end
    bodies
  end
end
