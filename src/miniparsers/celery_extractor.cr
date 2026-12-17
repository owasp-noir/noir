require "./entry_point_syntax"
require "./python_declarations"

module Noir::CeleryExtractor
  extend self

  alias AST = Noir::EntryPointSyntax
  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  record Task, name : String, resolved : Bool, queue : String?, handler : String, line : Int32, params : Array(String)

  def extract(source : String) : Array(Task)
    tasks = [] of Task
    TS.parse_python(source) do |root|
      modules = [] of String
      constructors = [] of String
      decorators = [] of String
      TS.each_named_child(root) do |item|
        case TS.node_type(item)
        when "import_statement"
          TS.node_text(item, source).scan(/\bcelery\b(?:\s+as\s+(\w+))?/) do |match|
            modules << (match[1]? || "celery")
          end
        when "import_from_statement"
          text = TS.node_text(item, source)
          next unless text.matches?(/\Afrom\s+celery(?:\.app|\.app\.base)?\s+import\b/)
          text.scan(/\b(Celery|shared_task)\b(?:\s+as\s+(\w+))?/) do |match|
            (match[1] == "Celery" ? constructors : decorators) << (match[2]? || match[1])
          end
        end
      end
      constructors.concat(modules.map { |owner| "#{owner}.Celery" })
      decorators.concat(modules.map { |owner| "#{owner}.shared_task" })
      if !constructors.empty? && source.includes?(".task")
        bindings = PythonDeclarations.parse(source).attributes
        apps = Set(String).new
        aliases = Hash(String, Array(String)).new
        bindings.each do |name, value|
          owner = value.partition('(')[0].strip
          if constructors.includes?(owner)
            apps << name
          elsif value.strip == owner && bindings.has_key?(owner)
            (aliases[owner] ||= [] of String) << name
          end
        end
        pending_apps = apps.to_a
        index = 0
        while index < pending_apps.size
          if children = aliases[pending_apps[index]]?
            children.each do |name|
              pending_apps << name if apps.add?(name)
            end
          end
          index += 1
        end
        decorators.concat(apps.map { |name| "#{name}.task" })
      end
      next if decorators.empty?
      TS.walk(root) do |node|
        next unless TS.node_type(node) == "decorated_definition" && (function = TS.field(node, "definition"))
        next unless TS.node_type(function) == "function_definition"
        handler = AST.field_text(function, "name", source)
        TS.each_named_child(node) do |marker|
          next unless TS.node_type(marker) == "decorator" && (expr = TS.first_named_arg(marker))
          callable = TS.field(expr, "function") || expr
          next unless decorators.includes?(TS.node_text(callable, source))
          options = AST.arguments(expr).select { |arg| TS.node_type(arg) == "keyword_argument" }
            .to_h { |arg| {AST.field_text(arg, "name", source), AST.field_text(arg, "value", source)} }
          explicit = options["name"]?
          name = explicit.try { |text| AST.quoted(text) }
          queue = options["queue"]?.try { |text| AST.quoted(text) }
          fields = function_params(function, source)
          fields.shift if options["bind"]? == "True" && !fields.empty?
          tasks << Task.new(name || explicit || handler, !name.nil?, queue, handler, TS.node_start_row(marker) + 1, fields)
        end
      end
    end
    tasks
  end

  private def function_params(function : Node, source : String) : Array(String)
    fields = [] of String
    TS.field(function, "parameters").try do |parameters|
      TS.each_named_child(parameters) do |parameter|
        name = case TS.node_type(parameter)
               when "identifier"                                   then parameter
               when "typed_parameter"                              then TS.first_named_arg(parameter)
               when "default_parameter", "typed_default_parameter" then TS.field(parameter, "name")
               end
        fields << TS.node_text(name, source) if name && TS.node_type(name) == "identifier"
      end
    end
    fields
  end
end
