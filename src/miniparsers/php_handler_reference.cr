require "./php_calls"
require "./php_names"

# The class and method a route's handler argument names: `Action::class`,
# `[Home::class, 'index']`, `Home::class . ':index'` and the string forms
# `'App\Home:index'` (Slim), `'App\Home->index'` and `'App\Home::index'`
# (Flight). nil for a closure, a variable, a function name or a call.
#
# PHP resolves `X::class` through the file's imports, but takes a string as a
# fully qualified name.
record Noir::PhpHandlerReference, class_name : String, method_name : String do
  CLASS_NAME   = /\\?[A-Za-z_\x80-\x{10ffff}][\w\\\x80-\x{10ffff}]*/
  METHOD_NAME  = /[A-Za-z_\x80-\x{10ffff}][\w\x80-\x{10ffff}]*/
  CLASS_RE     = /\A(#{CLASS_NAME})\s*::\s*class\z/i
  SUFFIXED_RE  = /\A(#{CLASS_NAME})\s*::\s*class\s*\.\s*(['"])(?::{1,2}|->)(#{METHOD_NAME})\2\z/i
  STRING_RE    = /\A(#{CLASS_NAME})(?::{1,2}|->)(#{METHOD_NAME})\z/
  INVOCABLE_RE = /\A#{CLASS_NAME}\z/

  def self.read(parser : PhpBlockParser, span : Range(Int32, Int32)?, imports : Hash(String, String), namespace : String?) : self?
    return unless span
    if text = parser.static_literal(span)
      if match = text.match(STRING_RE)
        return new(match[1].lchop('\\'), match[2])
      end
      # A bare word is a function or a container id. Only a qualified name
      # says that it is a class.
      return new(text.lchop('\\'), "__invoke") if text.includes?('\\') && text.matches?(INVOCABLE_RE)
      return
    end

    source = parser.text(span)
    if match = source.match(CLASS_RE)
      return new(PhpNames.qualify(match[1], imports, namespace), "__invoke")
    elsif match = source.match(SUFFIXED_RE)
      return new(PhpNames.qualify(match[1], imports, namespace), match[3])
    end

    entries = parser.entries(span)
    return unless entries.size == 2 && entries.all?(&.key.nil?)
    method = parser.static_literal(entries[1].value)
    return unless method && method.matches?(/\A#{METHOD_NAME}\z/)
    if name = parser.static_literal(entries[0].value)
      new(name.lchop('\\'), method) if name.matches?(INVOCABLE_RE)
    elsif match = parser.text(entries[0].value).match(CLASS_RE)
      new(PhpNames.qualify(match[1], imports, namespace), method)
    end
  end
end
