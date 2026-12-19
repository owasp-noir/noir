require "toml"

module Noir
  # Reads Cargo's runtime dependency tables for both the Rust detectors and
  # the RustEngine crate gate. A renamed dependency is identified by its
  # package name when Cargo specifies one.
  module CargoDependency
    extend self

    def declares?(manifest : String, name : String) : Bool
      # A basic quoted TOML key or value may encode a name with escapes.
      return false unless manifest.includes?(name) || manifest.includes?('\\')

      root = parse_manifest(manifest)
      return true if declares_in?(root["dependencies"]?, name)

      workspace = root["workspace"]?.try(&.as_h?)
      return true if declares_in?(workspace.try(&.["dependencies"]?), name)

      targets = root["target"]?.try(&.as_h?)
      return false unless targets
      targets.any? do |_, target|
        declares_in?(target.as_h?.try(&.["dependencies"]?), name)
      end
    rescue TOML::ParseException
      false
    end

    # Whether a package actually depends on this crate at runtime. A
    # workspace-level declaration alone is only an available version; a
    # package must reference it from its own `[dependencies]` table.
    def declares_package_dependency?(manifest : String, name : String, workspace_manifest : String? = nil) : Bool
      workspace_content = workspace_manifest || ""
      return false unless manifest.includes?(name) || workspace_content.includes?(name) || manifest.includes?('\\') || workspace_content.includes?('\\')

      root = parse_manifest(manifest)
      return true if declares_in?(root["dependencies"]?, name)
      workspace_dependencies = workspace_manifest.try do |content|
        parse_manifest(content)["workspace"]?.try(&.as_h?).try(&.[]?("dependencies"))
      end
      return true if declares_inherited?(root["dependencies"]?, workspace_dependencies, name)

      targets = root["target"]?.try(&.as_h?)
      return false unless targets
      targets.any? do |_, target|
        dependencies = target.as_h?.try(&.["dependencies"]?)
        declares_in?(dependencies, name) || declares_inherited?(dependencies, workspace_dependencies, name)
      end
    rescue TOML::ParseException
      false
    end

    private def parse_manifest(manifest : String) : TOML::Table
      TOML.parse(manifest)
    rescue e : TOML::ParseException
      # The locked shard rejects heterogeneous arrays and empty inline
      # tables. The lexer distinguishes values from table headers and ignores
      # delimiters in strings and comments. Neither array elements nor a
      # placeholder in an empty table contribute dependency names.
      recoverable = e.message.try(&.matches?(/\A(?:cannot mix types in array|unexpected token '\}')/))
      raise e unless recoverable
      TOML.parse(normalize_manifest_values(manifest))
    end

    private def normalize_manifest_values(manifest : String) : String
      line_starts = [0]
      manifest.each_char_with_index { |char, i| line_starts << i + 1 if char == '\n' }
      lexer = TOML::Lexer.new(manifest)
      previous = :NEWLINE
      depth = 0
      cursor = 0
      String.build do |output|
        loop do
          token = lexer.next_token
          break if token.type == :EOF
          if token.type == :"[" && (depth > 0 || previous == :"=")
            if depth == 0
              start = line_starts[token.line_number - 1] + token.column_number - 1
              output << manifest[cursor..start]
            end
            depth += 1
          elsif token.type == :"]" && depth > 0
            depth -= 1
            cursor = line_starts[token.line_number - 1] + token.column_number - 1 if depth == 0
          elsif token.type == :"}" && previous == :"{" && depth == 0
            finish = line_starts[token.line_number - 1] + token.column_number - 1
            output << manifest[cursor...finish] << %("" = true)
            cursor = finish
          end
          previous = token.type
        end
        output << manifest[cursor..]
      end
    end

    private def declares_in?(dependencies : TOML::Any?, name : String) : Bool
      table = dependencies.try(&.as_h?)
      return false unless table

      table.any? do |key, entry|
        if spec = entry.as_h?
          if package = spec["package"]?
            package.as_s? == name
          else
            key == name
          end
        else
          key == name && !entry.as_s?.nil?
        end
      end
    end

    private def declares_inherited?(dependencies : TOML::Any?, workspace_dependencies : TOML::Any?, name : String) : Bool
      dependencies_table = dependencies.try(&.as_h?) || return false
      workspace_table = workspace_dependencies.try(&.as_h?) || return false

      dependencies_table.any? do |key, entry|
        inherited = entry.as_h?.try(&.[]?("workspace")).try(&.as_bool?) == true
        next false unless inherited
        workspace_entry = workspace_table[key]?
        workspace_package = workspace_entry.try(&.as_h?).try(&.[]?("package")).try(&.as_s?)
        workspace_package ? workspace_package == name : key == name
      end
    end
  end
end
