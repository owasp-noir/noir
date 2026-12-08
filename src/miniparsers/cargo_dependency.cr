module Noir
  # Whether a `Cargo.toml` declares a crate as a runtime dependency, read from
  # the manifest's dependency tables rather than any mention of the name. The
  # one reader both the Rust detectors and `RustEngine`'s crate gate use, so a
  # detector never fires on less than the gate accepts ("detect loose, gate
  # strict").
  #
  #   [dependencies]                           [workspace.dependencies]
  #   axum = "0.7"                             axum.workspace = true
  #   "axum" = "0.7"                           web = { package = "axum" }
  #   [dependencies.axum]                      [target.'cfg(unix)'.dependencies.axum]
  #   [dependencies.web]
  #   package = "axum"
  module CargoDependency
    extend self

    private enum Section
      Other
      Dependencies
      DependencySubtable
    end

    def declares?(manifest : String, name : String) : Bool
      return false unless manifest.includes?(name)

      section = Section::Other
      multiline_delim : String? = nil

      manifest.each_line do |raw_line|
        code, multiline_delim = strip_line(raw_line, multiline_delim)
        line = code.strip
        next if line.empty?

        if line.starts_with?('[')
          section, matched = parse_section_header(line, name)
          return true if matched
          next
        end

        case section
        when Section::Dependencies
          return true if dependency_entry_matches?(line, name)
        when Section::DependencySubtable
          return true if package_assignment_matches?(line, name)
        end
      end

      false
    end

    # Strips `#` comments outside quoted strings and tracks TOML multiline
    # strings (`"""` / `'''`) across lines so text inside descriptions cannot
    # mimic a `[dependencies]` header or dependency assignment.
    private def strip_line(line : String, multiline_delim : String?) : {String, String?}
      bytes = line.to_slice
      i = 0
      delim = multiline_delim
      out = String::Builder.new(bytes.size)

      while i < bytes.size
        if d = delim
          if matches_triple?(bytes, i, d[0].ord.to_u8)
            delim = nil
            i += 3
          elsif d == %(""") && bytes[i] == '\\'.ord
            i += 2
          else
            i += 1
          end
          next
        end

        b = bytes[i]
        if b == '#'.ord
          break
        elsif b == '"'.ord
          if matches_triple?(bytes, i, '"'.ord.to_u8)
            delim = %(""")
            i += 3
          else
            start = i
            i += 1
            while i < bytes.size
              if bytes[i] == '\\'.ord
                i += 2
                next
              end
              if bytes[i] == '"'.ord
                i += 1
                break
              end
              i += 1
            end
            out.write(bytes[start...Math.min(i, bytes.size)])
          end
        elsif b == '\''.ord
          if matches_triple?(bytes, i, '\''.ord.to_u8)
            delim = "'''"
            i += 3
          else
            start = i
            i += 1
            while i < bytes.size
              if bytes[i] == '\''.ord
                i += 1
                break
              end
              i += 1
            end
            out.write(bytes[start...Math.min(i, bytes.size)])
          end
        else
          out.write_byte(b)
          i += 1
        end
      end

      {out.to_s, delim}
    end

    private def matches_triple?(bytes : Slice(UInt8), idx : Int32, quote : UInt8) : Bool
      idx + 2 < bytes.size && bytes[idx] == quote && bytes[idx + 1] == quote && bytes[idx + 2] == quote
    end

    private def parse_section_header(line : String, target : String) : {Section, Bool}
      # Array-of-tables (`[[bin]]`, `[[package]]`) is never a dependency table.
      return {Section::Other, false} if line.starts_with?("[[") || !line.ends_with?(']')

      segments = split_toml_key_path(line[1...-1])
      return {Section::Other, false} if segments.empty?

      case segments.size
      when 1
        return {Section::Dependencies, false} if segments[0] == "dependencies"
      when 2
        return {Section::Dependencies, false} if segments[0] == "workspace" && segments[1] == "dependencies"
        if segments[0] == "dependencies"
          return {Section::DependencySubtable, segments[1] == target}
        end
      when 3
        if segments[0] == "target" && segments[2] == "dependencies"
          return {Section::Dependencies, false}
        end
        if segments[0] == "workspace" && segments[1] == "dependencies"
          return {Section::DependencySubtable, segments[2] == target}
        end
      when 4
        if segments[0] == "target" && segments[2] == "dependencies"
          return {Section::DependencySubtable, segments[3] == target}
        end
      end

      {Section::Other, false}
    end

    private def split_toml_key_path(path : String) : Array(String)
      segments = [] of String
      current = String::Builder.new
      quote : Char? = nil
      escaped = false

      path.each_char do |ch|
        if q = quote
          if escaped
            current << ch
            escaped = false
          elsif q == '"' && ch == '\\'
            escaped = true
          elsif ch == q
            quote = nil
          else
            current << ch
          end
        else
          case ch
          when '"', '\''
            quote = ch
          when '.'
            seg = current.to_s.strip
            return [] of String if seg.empty?
            segments << seg
            current = String::Builder.new
          else
            current << ch
          end
        end
      end

      return [] of String if quote
      last = current.to_s.strip
      return [] of String if last.empty?
      segments << last
      segments
    end

    private def dependency_entry_matches?(line : String, name : String) : Bool
      eq_idx = find_top_level_equals(line)
      return false unless eq_idx

      lhs = line[0...eq_idx].strip
      rhs = line[(eq_idx + 1)..].strip
      segments = split_toml_key_path(lhs)
      return false if segments.empty?

      # `axum = "0.7"`, `"axum" = "0.7"`, `axum.workspace = true`
      return true if segments[0] == name

      # `web.package = "axum"`
      return true if segments.size == 2 && segments[1] == "package" && unquote_toml_string(rhs) == name

      # `web = { package = "axum", version = "0.7" }`
      if rhs.starts_with?('{') && rhs.includes?("package")
        return inline_table_package_matches?(rhs, name)
      end

      false
    end

    private def package_assignment_matches?(line : String, name : String) : Bool
      eq_idx = find_top_level_equals(line)
      return false unless eq_idx

      lhs = split_toml_key_path(line[0...eq_idx].strip)
      return false unless lhs.size == 1 && lhs[0] == "package"

      unquote_toml_string(line[(eq_idx + 1)..].strip) == name
    end

    private def find_top_level_equals(line : String) : Int32?
      quote : Char? = nil
      escaped = false
      line.each_char_with_index do |ch, idx|
        if q = quote
          if escaped
            escaped = false
          elsif q == '"' && ch == '\\'
            escaped = true
          elsif ch == q
            quote = nil
          end
        else
          case ch
          when '"', '\''
            quote = ch
          when '='
            return idx
          end
        end
      end
      nil
    end

    private def inline_table_package_matches?(rhs : String, name : String) : Bool
      rhs.scan(/(?:\{|,)\s*package\s*=\s*(?:"([^"\\]*)"|'([^']*)')/) do |match|
        value = match[1]? || match[2]?
        return true if value == name
      end
      false
    end

    private def unquote_toml_string(value : String) : String?
      return if value.size < 2
      if (value.starts_with?('"') && value.ends_with?('"')) ||
         (value.starts_with?('\'') && value.ends_with?('\''))
        value[1...-1]
      end
    end
  end
end
