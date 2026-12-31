require "./crystal_source_index"

module Noir
  # Declaration ownership and bodies from the same statement boundaries used
  # for routes. No file access or framework knowledge belongs in this index.
  class CrystalDefinitionIndex
    record Entry, namespace : String, name : String, kind : String, index : Int32, class_method : Bool
    getter entries = [] of Entry

    NAMESPACE = /\A(?:abstract\s+)?(module|class|struct)\s+((?:::)?[A-Z]\w*(?:::[A-Z]\w*)*)/
    METHOD    = /\A(?:(?:private|protected)\s+)?def\s+(self\.)?([A-Za-z_]\w*[!?=]?)(?=\s|\(|:|$)/

    def initialize(source : CrystalSourceIndex)
      scopes = [] of NamedTuple(name: String, kind: String, finish: Int32)
      source.lines.each_with_index do |line, index|
        while (scope = scopes.last?) && scope[:finish] <= index
          scopes.pop
        end
        content = line.lstrip
        if declaration = content.match(NAMESPACE)
          name = declaration[2]
          if name.starts_with?("::")
            name = name[2..]
          elsif parent = scopes.last?
            name = "#{parent[:name]}::#{name}"
          end
          scopes << {name: name, kind: declaration[1], finish: source.ends[index]? || source.lines.size}
        elsif (scope = scopes.last?) && (method = content.match(METHOD)) && source.ends.has_key?(index)
          @entries << Entry.new(scope[:name], method[2], scope[:kind], index, !method[1]?.nil?)
        end
      end
    end
  end
end
