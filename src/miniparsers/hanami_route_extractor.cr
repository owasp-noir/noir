require "./ruby_source_index"
require "../utils/url_path"

module Noir::HanamiRouteExtractor
  extend self

  record Route, path : String, method : String, line : Int32, target : String?, slice : String?
  VERBS = %w[get post put delete patch head options trace]

  def extract(source : String) : Array(Route)
    index = RubySourceIndex.parse(source)
    routes = [] of Route
    index.calls.each do |call|
      next unless call.receiver.empty?
      next unless VERBS.includes?(call.name) || call.name.in?("root", "mount", "resources", "resource")
      next if call.ancestors.any? { |parent| VERBS.includes?(index.calls[parent].name) }
      prefixes = [] of String
      actions = [] of String
      slice = nil.as(String?)
      call.ancestors.each do |parent|
        scope = index.calls[parent]
        next unless scope.receiver.empty?
        name = scope.arguments.first?.try(&.value)
        case scope.name
        when "slice"
          next unless name
          slice = name
          prefixes << (scope.keyword("at").try(&.value) || name)
        when "namespace", "scope"
          prefixes << (scope.keyword("path").try(&.value) || name || "")
        when "resources", "resource"
          next unless name
          prefixes << (scope.name == "resources" ? "#{name}/:#{singular(name)}_id" : name)
          actions << name
        end
      end

      name = call.arguments.first?.try(&.value)
      if VERBS.includes?(call.name)
        name = call.arguments.first?.try(&.string_template)
        next unless name
        routes << Route.new(route_scope_path(prefixes + [URLPath.brace_interpolation(name)]), call.name.upcase,
          call.line, call.keyword("to").try(&.value), slice)
      elsif call.name == "root"
        routes << Route.new(route_scope_path(prefixes), "GET", call.line, call.keyword("to").try(&.value), slice)
      elsif call.name == "mount"
        path = call.keyword("at").try(&.value)
        routes << Route.new(route_scope_path(prefixes + [path]), "GET", call.line, nil, slice) if path
      elsif name
        only = call.keyword("only").try(&.values)
        except = call.keyword("except").try(&.values) || [] of String
        resource_routes(call.name, name).each do |action, method, suffix|
          next if only && !only.includes?(action)
          next if except.includes?(action)
          target = (actions + [name, action]).join('.')
          routes << Route.new(route_scope_path(prefixes + [suffix]), method, call.line, target, slice)
        end
      end
    end
    routes
  end

  private def route_scope_path(parts : Array(String)) : String
    URLPath.normalize(parts.join('/'), collapse: true, trim: true)
  end

  private def singular(name : String) : String
    return name[0...-3] + "y" if name.ends_with?("ies") && name.size > 3
    return name[0...-1] if name.ends_with?('s') && name.size > 1
    name
  end

  private def resource_routes(kind : String, name : String) : Array(Tuple(String, String, String))
    if kind == "resource"
      [
        {"show", "GET", name}, {"new", "GET", "#{name}/new"}, {"create", "POST", name},
        {"edit", "GET", "#{name}/edit"}, {"update", "PATCH", name}, {"destroy", "DELETE", name},
      ]
    else
      [
        {"index", "GET", name}, {"new", "GET", "#{name}/new"}, {"create", "POST", name},
        {"show", "GET", "#{name}/:id"}, {"edit", "GET", "#{name}/:id/edit"},
        {"update", "PATCH", "#{name}/:id"}, {"destroy", "DELETE", "#{name}/:id"},
      ]
    end
  end
end
