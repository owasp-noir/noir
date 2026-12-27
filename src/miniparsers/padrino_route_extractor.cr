require "./ruby_route_extractor"
require "../utils/url_path"

module Noir::PadrinoRouteExtractor
  extend self

  record Route, path : String, method : String, line : Int32, body : String, body_line : Int32, app : String, parameters : Array(String) = [] of String
  record Mount, keys : Array(String), prefix : String

  def extract(source : String) : Array(Route)
    index = RubySourceIndex.parse(source)
    index.calls.compact_map do |call|
      next unless RubyRouteExtractor::HTTP_VERBS.includes?(call.name) && call.receiver.in?("", "self")
      next if call.ancestors.any? { |parent| RubyRouteExtractor::HTTP_VERBS.includes?(index.calls[parent].name) }
      argument = call.arguments.first? || next
      prefixes = [] of String
      app = call.owner
      call.ancestors.each do |parent|
        scope = index.calls[parent]
        if scope.name == "namespace" && scope.receiver.empty?
          scope.arguments.first?.try(&.path_template).try { |value| prefixes << value }
        elsif scope.name.in?("controllers", "controller")
          app = scope.receiver unless scope.receiver.empty?
          if name = scope.keyword("parent").try(&.value)
            prefixes << name << ":#{name}_id"
          end
          scope.arguments.first?.try(&.value).try { |value| prefixes << value }
        end
      end
      path = if argument.kind == "simple_symbol"
               name = argument.value || next
               if map = call.keyword("map").try(&.path_template)
                 controller_path([map])
               else
                 prefixes << name unless name == "index"
                 call.keyword("with").try(&.values).try { |values| values.each { |value| prefixes << ":#{value}" } }
                 controller_path(prefixes)
               end
             elsif value = RubyRouteExtractor.path_value(argument)
               controller_path(prefixes + [value])
             else
               next
             end
      Route.new(path, call.name.upcase, call.line, call.body.to_s, call.body_line, app, call.parameters)
    end
  end

  def mounts(source : String) : Array(Mount)
    index = RubySourceIndex.parse(source)
    index.calls.each_with_index.compact_map do |call, id|
      next unless call.name == "to"
      prefix = call.arguments.first?.try(&.value) || next
      mount = index.calls.find { |part| part.name == "mount" && part.receiver.lchop("::") == "Padrino" && part.ancestors.last? == id }
      next unless mount
      name = mount.arguments.first?.try(&.value) || next
      camelized = name.split(/[_\-]/).reject(&.empty?).map { |part| part[0].upcase.to_s + part[1..] }.join
      keys = [name, camelized]
      mount.keyword("app_class").try(&.value).try { |value| keys << value }
      prefix = prefix.empty? || prefix == "/" ? "" : controller_path([prefix]).rstrip('/')
      Mount.new(keys.uniq!, prefix)
    end.to_a
  end

  private def controller_path(parts : Array(String)) : String
    URLPath.normalize(parts.join('/'), collapse: true, trim: true)
  end
end
