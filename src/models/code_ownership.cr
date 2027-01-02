require "json"
require "yaml"

# Ownership resolved for one repository-relative source path from a
# repository's CODEOWNERS file. Kept per source file so endpoints backed by
# multiple files preserve each file's matched evidence distinctly.
struct CodeOwnership
  include JSON::Serializable
  include YAML::Serializable

  getter path : String
  getter owners : Array(String)
  getter pattern : String
  getter source : String

  def initialize(@path : String, @owners : Array(String), @pattern : String, @source : String)
  end

  def_equals_and_hash @path, @owners, @pattern, @source
end
