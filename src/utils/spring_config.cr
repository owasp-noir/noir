require "yaml"
require "./spring_property_path"
require "./spring_config_inputs"
require "./top_level_split"

module Noir
  # Resolve Spring Boot application files and explicitly supplied deployment
  # inputs without consulting the host environment or making network calls.
  class SpringConfig
    private alias Values = Hash(String, String)
    private alias Documents = Array(Values)

    ON_PROFILE   = "spring.config.activate.on-profile"
    PROFILE      = /\A[\p{L}\p{N}][\p{L}\p{N}_.+@-]*\z/
    MAX_PROFILES = 64
    EXPRESSION   = TopLevelSplit::Rules.new(nest: TopLevelSplit::Nest::Paren)

    MAX_IMPORTS = 64
    ENV_IMPORT  = /\Aenv:([A-Za-z_][A-Za-z0-9_]*)(?:\[\.?(properties|ya?ml)\])?\z/

    @remaining_nodes = 0
    @imports = Hash(String, Documents).new

    def initialize(@inputs = SpringConfigInputs.new, &@read : String -> String?)
    end

    # Locations within a group are peers. A profile file overrides the
    # entire group's base files, but an external base file still wins over
    # a packaged profile file. Each application file is parsed only once.
    def load(root : String) : Values
      packaged = [File.join(root, "src/main/resources"), File.join(root, "resources")]
      groups = [packaged, [root]].map do |locations|
        directories = locations.flat_map { |dir| [dir, File.join(dir, "config")] }
        {directories, documents(directories, "application")}
      end
      # Deployment-level imports take precedence over packaged and
      # external files, including profile-specific application files.
      if location = @inputs.overrides["spring.config.import"]?
        groups << {[] of String, [{"spring.config.import" => location}]}
      end
      # Imports in unguarded documents can select profiles. Revisit the
      # cached documents with those profiles to apply conditional imports.
      @imports.clear
      base_docs = groups.flat_map(&.[1])
      profiles = select_profiles(expand(base_docs))
      seen = Set(String).new
      result = Values.new
      groups.each do |dirs, base|
        merge_active(result, base, profiles, seen)
        profiles.each do |profile|
          merge_active(result, documents(dirs, "application-#{profile}"), profiles, seen)
        end
      end
      result.merge!(@inputs.overrides)
      # Resolve before normalizing a prefix. A value may already include
      # its leading slash. Preserve unresolved prefixes for diagnostics.
      %w[server.servlet.context-path spring.mvc.servlet.path spring.webflux.base-path].each do |key|
        if (path = result[key]?) && path.includes?("${")
          value, missing = SpringPropertyPath.resolve_with_status(path, result, @inputs.environment)
          result[key] = value unless missing
        end
      end
      result
    end

    private def documents(dirs : Array(String), name : String) : Documents
      docs = Documents.new
      dirs.each do |dir|
        # Low to high priority within the same location.
        %w[yaml yml properties].each do |ext|
          content = @read.call(File.join(dir, "#{name}.#{ext}"))
          next unless content
          if ext == "properties"
            docs.concat(property_documents(content))
          else
            docs.concat(yaml_documents(content))
          end
        end
      end
      prepare(docs)
    end

    private def prepare(docs : Documents) : Documents
      # No cloud platform is assumed for a local scan.
      docs.reject! { |doc| doc.has_key?("spring.config.activate.on-cloud-platform") || doc.has_key?("spring.config.activate.onCloudPlatform") }
      docs.each { |doc| bind_indexed_lists(doc) }
      docs
    end

    # Bind indexed profile and import lists before combining documents. A later source
    # replaces the entire list, including any longer lower-priority tail.
    private def bind_indexed_lists(doc : Values)
      doc.keys.each do |key|
        next unless key.ends_with?("[0]")
        next unless key.starts_with?("spring.profiles.") || key.starts_with?("spring.config.activate.") || key == "spring.config.import[0]"
        name = key.rchop("[0]")
        items = [] of String
        while item = doc["#{name}[#{items.size}]"]?
          items << item
        end
        doc[name] = items.join(',')
      end
    end

    private def select_profiles(docs : Documents) : Set(String)
      base = Values.new
      included = [] of String
      docs.each do |doc|
        next if guard(doc)
        base.merge!(doc)
        if include_list = doc["spring.profiles.include"]?
          included << include_list
        end
      end
      base.merge!(@inputs.overrides)
      if extra = @inputs.overrides["spring.profiles.include"]?
        included << extra
      end
      # Includes accumulate from higher to lower priority, before active.
      included.reverse!
      included << (base["spring.profiles.active"]? || "")
      pending = profile_names(included.join(','), base)
      if pending.empty?
        pending = profile_names(base["spring.profiles.default"]? || "default", base)
      end

      # Expand groups depth first in declaration order. A group can refer
      # back to itself. Bound both file lookups and the set of names.
      pending.reverse!
      profiles = Set(String).new
      while (name = pending.pop?) && profiles.size < MAX_PROFILES
        next unless profiles.add?(name)
        if group = base["spring.profiles.group.#{name}"]?
          pending.concat(profile_names(group, base).reverse)
        end
      end
      profiles
    end

    private def profile_names(raw : String, base : Values)
      SpringPropertyPath.resolve(raw, base, @inputs.environment).split(',').map(&.strip).select { |name| name.bytesize <= 255 && PROFILE.matches?(name) }
    end

    private def guard(doc : Values) : String?
      doc[ON_PROFILE]? || doc["spring.config.activate.onProfile"]? || doc["spring.config.activate.onprofile"]?
    end

    private def merge_active(result : Values, docs : Documents, profiles : Set(String), seen : Set(String))
      expand(docs, profiles, seen).each do |doc|
        result.merge!(doc) if active?(doc, profiles)
      end
    end

    private def active?(doc : Values, profiles : Set(String)?) : Bool
      condition = guard(doc)
      return true unless condition
      return false unless profiles
      condition.split(',').any? { |expr| matches?(expr.strip, profiles) }
    end

    # Insert imports immediately after their declaring document in ascending
    # priority. Only active declarations consume an import location.
    private def expand(docs : Documents, profiles : Set(String)? = nil, seen = Set(String).new) : Documents
      return docs if @inputs.empty?
      expanded = Documents.new
      docs.each do |doc|
        expanded << doc
        raw = doc["spring.config.import"]?
        next unless raw && active?(doc, profiles)
        raw.split(',').each do |entry|
          break if seen.size >= MAX_IMPORTS
          location, missing = SpringPropertyPath.resolve_with_status(entry.strip, doc, @inputs.environment)
          next if missing
          location = location.lchop("optional:")
          next if location.empty? || !seen.add?(location)
          imported = @imports[location] ||= import_documents(location)
          expanded.concat(expand(imported, profiles, seen)) unless imported.empty?
        end
      end
      expanded
    end

    private def import_documents(location : String) : Documents
      if match = location.match(ENV_IMPORT)
        content = @inputs.environment[match[1]]? || return Documents.new
        yaml = match[2]? == "yaml" || match[2]? == "yml"
        prepare(yaml ? yaml_documents(content) : property_documents(content))
      elsif snapshot = @inputs.snapshot(location)
        prepare([snapshot])
      else
        Documents.new
      end
    end

    # Split valid Spring expressions only at the outermost parentheses.
    private def matches?(expr : String, profiles : Set(String), depth = 0) : Bool
      return false if depth > 32 || expr.empty?
      return profiles.includes?(expr) if PROFILE.matches?(expr)
      if expr.includes?('|')
        parts = TopLevelSplit.split(expr, '|', EXPRESSION)
        return parts.any? { |part| matches?(part, profiles, depth + 1) } if parts.size > 1
      end
      if expr.includes?('&')
        parts = TopLevelSplit.split(expr, '&', EXPRESSION)
        return parts.all? { |part| matches?(part, profiles, depth + 1) } if parts.size > 1
      end
      if expr.starts_with?('(') && expr.ends_with?(')')
        return matches?(expr[1...-1].strip, profiles, depth + 1)
      end
      expr.starts_with?('!') && !matches?(expr[1..].strip, profiles, depth + 1)
    end

    private def property_documents(content : String) : Documents
      docs = [Values.new]
      previous_comment = nil
      separator = false
      content.each_line do |line|
        stripped = line.strip
        if stripped.starts_with?('#') || stripped.starts_with?('!')
          # A separator must start in column zero and stand apart from
          # comments with the same prefix.
          marker = line.rstrip
          separator = (marker == "#---" || marker == "!---") && previous_comment != stripped[0]
          previous_comment = stripped[0]
          next
        end
        previous_comment = nil
        docs << Values.new if separator
        separator = false
        next if stripped.empty?
        if index = stripped.index(/[=:]/)
          key = stripped[...index].strip
          docs.last[key] = stripped[(index + 1)..].strip unless key.empty?
        end
      end
      docs
    end

    private def yaml_documents(content : String) : Documents
      # Bound expansion when multiple keys alias the same nested mapping.
      @remaining_nodes = content.bytesize + 1
      YAML.parse_all(content).map do |document|
        values = Values.new
        flatten("", document, values, 0)
        values
      end
    rescue YAML::Error
      Documents.new
    end

    private def flatten(prefix : String, node : YAML::Any, target : Values, depth : Int32)
      return if depth > 64 || @remaining_nodes <= 0
      @remaining_nodes -= 1
      if hash = node.as_h?
        hash.each do |key, value|
          break if @remaining_nodes <= 0
          flatten(prefix.empty? ? key.to_s : "#{prefix}.#{key}", value, target, depth + 1)
        end
      elsif scalar = yaml_scalar(node)
        target[prefix] = scalar unless prefix.empty?
      elsif items = node.as_a?
        scalars = items.compact_map { |item| yaml_scalar(item) }
        target[prefix] = scalars.join(',') unless prefix.empty? || scalars.empty?
      end
    end

    private def yaml_scalar(node : YAML::Any) : String?
      case raw = node.raw
      when String, Int64, Float64, Bool then raw.to_s
      end
    end
  end
end
