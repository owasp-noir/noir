require "../ext/windows_paths"

def get_relative_path(base_path : String, path : String) : String
  # First, determine the path relative to the base_path, without other normalization.
  unstripped_path = if base_path == "."
                      # When base_path is ".", the path is already relative.
                      # This avoids an issue where `.sub(".", "")` would remove the dot from file extensions.
                      path
                    else
                      # Remove the base path prefix, anchored to the START only.
                      # `String#sub` replaces the first match anywhere, so an
                      # unanchored double-sub corrupted paths where base_path
                      # recurred inside a dir/file name.
                      base = base_path.ends_with?("/") ? base_path : "#{base_path}/"
                      if path.starts_with?(base)
                        path[base.size..]
                      elsif path.starts_with?(base_path)
                        path[base_path.size..]
                      else
                        path
                      end
                    end

  # Then, normalize the resulting path.
  unstripped_path
    .sub(/^\.\//, "") # Remove leading "./" only at the start
    .sub("//", "/")
    .lstrip('/')
end

def any_to_bool(any) : Bool
  {"true", "yes"}.includes?(any.to_s.downcase)
end

# Escapes glob metacharacters in a path string.
# This is necessary when the path contains characters like { } [ ] * ? \
# which would otherwise be interpreted as glob patterns.
# Example: "/path/{{cookiecutter}}/file" -> "/path/\\{\\{cookiecutter\\}\\}/file"
def escape_glob_path(path : String) : String
  path.gsub(/([{}\[\]*?\\])/) { |match| "\\#{match}" }
end

# `Dir.glob(File.join(dir, pattern))` with `dir` taken literally: a project
# under `proj [old]/` or `br[1]/` must not have its own path read as a glob
# character class and silently match nothing. Joined by hand, not with
# `File.join`: on Windows that rewrites every `\` to `/`
# (src/ext/windows_paths.cr), escapes included.
def glob_under(dir : String, pattern : String) : Array(String)
  return Dir.glob(pattern) if dir.empty?
  Dir.glob("#{escape_glob_path(dir.chomp('/'))}/#{pattern}")
end

# A match that hits the PCRE2 limit counts as a miss. The native match never yields,
# so a Crystal fiber timer cannot interrupt it.
def regex_matches_bounded?(regex : Regex, input : String) : Bool
  regex.matches?(input)
rescue Regex::Error
  # Match limit exhausted (or another PCRE2 runtime error). The line is not
  # a hit, and one pathological line must not end the scan.
  false
end
