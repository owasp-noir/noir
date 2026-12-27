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
      aliases = workspace_manifest.try { |content| workspace_aliases(content) }
      package_uses?(manifest, name, aliases)
    end

    # Only renames change the spelling a member must mention. Keep those
    # small strings, not the workspace's entire TOML tree, for the scan.
    def workspace_aliases(content : String) : Hash(String, String)
      aliases = {} of String => String
      return aliases unless content.includes?("package") || content.includes?('\\')
      workspace = parse_manifest(content)["workspace"]?.try(&.as_h?)
      dependencies = workspace.try(&.["dependencies"]?).try(&.as_h?)
      dependencies.try &.each do |key, entry|
        package = entry.as_h?.try(&.["package"]?).try(&.as_s?)
        aliases[key] = package if package && key != package
      end
      aliases
    rescue TOML::ParseException
      {} of String => String
    end

    def package_uses?(manifest : String, name : String, aliases : Hash(String, String)?) : Bool
      unless manifest.includes?(name) || manifest.includes?('\\')
        return false unless aliases.try &.any? { |key, package| package == name && manifest.includes?(key) }
      end

      root = parse_manifest(manifest)
      return true if declares_in?(root["dependencies"]?, name, aliases)
      targets = root["target"]?.try(&.as_h?)
      return false unless targets
      targets.any? do |_, target|
        declares_in?(target.as_h?.try(&.["dependencies"]?), name, aliases)
      end
    rescue TOML::ParseException
      false
    end

    private def parse_manifest(manifest : String) : TOML::Table
      TOML.parse(manifest)
    rescue e : TOML::ParseException
      # This lexer reads up to eight digits after \u, so a following
      # hex character in a dependency name (e.g. "w\u0065b") can make
      # a valid four-digit escape fail. Retry once, only at that error
      # position and only for characters safe inside an identifier.
      if e.message.try(&.starts_with?("expecting hexadecimal number"))
        lines = manifest.lines(chomp: false)
        line = lines[e.line_number - 1]? || raise e
        prefix = line[0, e.column_number - 1]
        escape = prefix.match(/\\u([0-9a-fA-F]{4})[0-9a-fA-F]{1,3}\z/) || raise e
        code = escape[1].to_i(16)
        raise e if code > 127
        char = code.chr
        raise e unless char.ascii_alphanumeric? || char.in?('-', '_')
        start = escape.begin(0)
        lines[e.line_number - 1] = line[0, start] + char + line[start + 6..]
        return TOML.parse(lines.join)
      end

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

    private def declares_in?(dependencies : TOML::Any?, name : String, aliases : Hash(String, String)? = nil) : Bool
      table = dependencies.try(&.as_h?)
      return false unless table

      table.any? do |key, entry|
        if spec = entry.as_h?
          if package = spec["package"]?
            package.as_s? == name
          elsif aliases && spec["workspace"]?.try(&.as_bool?) == true
            (aliases[key]? || key) == name
          else
            key == name
          end
        else
          key == name && !entry.as_s?.nil?
        end
      end
    end
  end
end
