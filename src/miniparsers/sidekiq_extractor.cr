require "./entry_point_syntax"

module Noir::SidekiqExtractor
  extend self
  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter

  record Job, queue : String, resolved : Bool, line : Int32, handler : String, params : Array(String)
  record ClassInfo, name : String, parent : String?, worker : Bool, queue_set : Bool, queue : String,
    resolved : Bool, line : Int32?, handler : String?, params : Array(String)

  def extract(source : String) : Array(Job)
    classes = [] of ClassInfo
    TS.parse_ruby(source) do |root|
      TS.walk(root) do |klass|
        next unless TS.node_type(klass) == "class" && (body = TS.field(klass, "body"))
        name = qualified_class_name(klass, source)
        next if name.empty?
        parent_text = AST.field_text(klass, "superclass", source).strip
        parent = parent_text.split(/[<\s]+/).last?.try(&.lchop("::"))
        parent = nil if parent == name
        worker = false
        queue_set = false
        queue = "default"
        resolved = true
        perform = nil.as(LibTreeSitter::TSNode?)
        TS.each_named_child(body) do |item|
          case TS.node_type(item)
          when "call"
            next if TS.field(item, "receiver")
            case AST.field_text(item, "method", source)
            when "include"
              worker ||= AST.arguments(item).any? { |arg| TS.node_text(arg, source).lchop("::").in?("Sidekiq::Job", "Sidekiq::Worker") }
            when "sidekiq_options"
              AST.arguments(item).each do |arg|
                key = AST.field_text(arg, "key", source)
                next unless key.in?("queue", ":queue", %("queue"), %('queue'))
                queue_set = true
                value = AST.field_text(arg, "value", source)
                literal = AST.quoted(value)
                literal ||= value.lchop(':') if value.matches?(/\A:\w+\z/)
                queue = literal || value
                resolved = !literal.nil?
              end
            end
          when "method"
            perform = item if AST.field_text(item, "name", source) == "perform"
          end
        end
        params = [] of String
        line = nil.as(Int32?)
        handler = nil.as(String?)
        if method = perform
          TS.field(method, "parameters").try do |list|
            TS.each_named_arg(list) do |parameter|
              param_name = TS.node_type(parameter) == "identifier" ? TS.node_text(parameter, source) : AST.field_text(parameter, "name", source)
              params << param_name unless param_name.empty?
            end
          end
          line = TS.node_start_row(method) + 1
          handler = "#{name}#perform"
        end
        classes << ClassInfo.new(name, parent, worker, queue_set, queue, resolved, line, handler, params)
      end
    end

    by_name = classes.to_h { |klass| {klass.name, klass} }
    jobs = [] of Job
    classes.each do |klass|
      worker = false
      queue = "default"
      resolved = true
      line = klass.line
      handler = klass.handler
      params = klass.params
      seen = Set(String).new
      current = klass
      while seen.add?(current.name)
        worker ||= current.worker
        if current.queue_set
          queue = current.queue
          resolved = current.resolved
        end
        if line.nil? && current.line
          line = current.line
          handler = current.handler
          params = current.params
        end
        parent = sidekiq_parent(current, by_name)
        break unless parent
        current = parent
      end
      next unless worker && (method_line = line) && (method_handler = handler)
      jobs << Job.new(queue, resolved, method_line, method_handler, params)
    end

    jobs
  end

  private def qualified_class_name(node : LibTreeSitter::TSNode, source : String) : String
    raw = AST.field_text(node, "name", source).lchop("::")
    return raw if raw.includes?("::")

    scopes = [] of String
    parent = TS.parent(node)
    while parent
      if TS.node_type(parent).in?("class", "module")
        scope = AST.field_text(parent, "name", source).lchop("::")
        scopes.unshift(scope) unless scope.empty?
      end
      parent = TS.parent(parent)
    end
    (scopes + [raw]).join("::")
  end

  private def sidekiq_parent(klass : ClassInfo, by_name : Hash(String, ClassInfo)) : ClassInfo?
    parent_name = klass.parent || return
    return by_name[parent_name]? if by_name.has_key?(parent_name)

    scopes = klass.name.split("::")
    scopes.pop
    until scopes.empty?
      candidate = "#{scopes.join("::")}::#{parent_name}"
      return by_name[candidate]? if by_name.has_key?(candidate)
      scopes.pop
    end
    nil
  end
end
