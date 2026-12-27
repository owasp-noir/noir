require "./python_source_index"

module Noir::PythonRegistrationExtractor
  extend self

  alias Index = PythonSourceIndex
  record Instance, name : String, constructor : String, module_level : Bool, parameter : Bool, call : Index::Call?
  record Mapping, call : Index::Call, wrapper : Bool

  def instances(index : Index, constructors : Array(String), module_name : String, parameter_type : String? = nil) : Array(Instance)
    aliases = {} of String => String
    index.imports.each do |item|
      next if item.scope
      aliases[item.name] = item.target if item.target == module_name || item.target.starts_with?("#{module_name}.")
    end
    # A framework router subclass declared inside a function belongs
    # only to that function. Do not add its name to the project index.
    local_routers = {} of Tuple(Int32, String) => Int32
    if module_name == "fastapi" && constructors.includes?("APIRouter")
      index.classes.each do |klass|
        owner = klass.scope || next
        next unless klass.bases.any? { |base| constructor(base, aliases, module_name) == "APIRouter" }
        local_routers[{owner, klass.name}] = klass.row
      end
    end
    result = [] of Instance
    index.calls.each do |call|
      binding = call.binding || next
      next unless binding.matches?(/\A[A-Za-z_]\w*\z/)
      name = constructor(call.callee, aliases, module_name)
      if (owner = call.scope) && (row = local_routers[{owner, call.callee}]?) && row < call.row
        name = "APIRouter"
      end
      next unless constructors.includes?(name)
      result << Instance.new(binding, name, call.scope.nil?, false, call)
    end
    if parameter_type
      index.functions.each do |function|
        function.params.each do |param|
          name, type = param.name, param.type
          next unless constructor(type, aliases, module_name) == parameter_type
          result << Instance.new(name, parameter_type, false, true, nil)
        end
      end
    end
    result
  end

  private def constructor(expression : String, aliases : Hash(String, String), module_name : String) : String
    head, dot, tail = expression.partition('.')
    qualified = "#{aliases[head]? || head}#{dot}#{tail}"
    # FastAPI re-exports both classes at its package root. Resolve only
    # the actual defining modules, not an arbitrary dotted suffix.
    if module_name == "fastapi"
      return "APIRouter" if qualified == "fastapi.routing.APIRouter"
      return "FastAPI" if qualified == "fastapi.applications.FastAPI"
    end
    qualified.lchop("#{module_name}.")
  end

  # Every list in a urlconf shares the module's imports.
  def django_route_aliases(source : String) : Set(String)
    aliases = Set(String).new
    if source.includes?(" as ")
      Index.parse(source).imports.each do |item|
        next if item.scope
        aliases << item.name if item.target.in?("django.urls.path", "django.urls.re_path", "django.conf.urls.url")
      end
    end
    aliases
  end

  # Retain immediate URL entries, leaving inline include lists for recursion.
  def django_mappings(fragment : String, source : String) : Array(Mapping)
    django_mappings(fragment, django_route_aliases(source))
  end

  def django_mappings(fragment : String, aliases : Set(String)) : Array(Mapping)
    result = [] of Mapping
    through = -1
    Index.parse(fragment).calls.each do |call|
      next if call.start_byte < through
      wrapper = call.name.ends_with?("_path") && call.name != "re_path"
      next unless wrapper || call.name.in?("path", "url", "register", "re_path") || aliases.includes?(call.callee)
      through = call.end_byte
      result << Mapping.new(call, wrapper)
    end
    result
  end
end
