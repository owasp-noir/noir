require "./python_source_index"

# Reads from a request object or an alias of one of its mapping attributes.
module Noir::PythonRequestFields
  extend self

  def extract(body : String, accessor : String, attrs : Hash(String, String),
              getters = {} of String => String) : Array(Tuple(String, String))
    result = [] of Tuple(String, String)
    return result unless body.includes?(accessor)
    index = PythonSourceIndex.parse(body)
    readers = Set{accessor}
    reads_from = ->(receiver : String) { readers.includes?(receiver) || receiver.ends_with?(".#{accessor}") }
    aliases = {} of String => String
    index.assignments.each do |assignment|
      if reads_from.call(assignment.receiver)
        readers << assignment.name
      else
        owner, _, attr = assignment.receiver.rpartition('.')
        if reads_from.call(owner) && (type = attrs[attr]?)
          aliases[assignment.name] = type
        end
      end
    end
    index.reads.each do |read|
      owner, _, attr = read.receiver.rpartition('.')
      type = aliases[read.receiver]? || (attrs[attr]? if reads_from.call(owner))
      result << {read.key, type} if type
    end
    if result.none? { |_, type| type == "json" } && index.attributes.any? { |attr| attr.name == "json_body" && reads_from.call(attr.receiver) }
      result << {"body", "json"}
    end
    index.calls.each do |call|
      type = getters[call.name]? || next
      next unless reads_from.call(call.receiver)
      key = call.argument(0, "name").try(&.literal) || next
      result << {key, type}
    end
    result.uniq
  end
end
