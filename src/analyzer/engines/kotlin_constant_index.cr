require "../../miniparsers/kotlin_route_extractor_ts"
require "../../miniparsers/kotlin_source_mask"

module Analyzer::Kotlin
  # Project string constants, scoped like Kotlin source imports. The index
  # keeps ambiguous short names out of project-wide resolution while still
  # resolving same-package and explicitly imported references per file.
  class ConstantIndex
    KOTLIN_PACKAGE_RE    = /^[ \t]*package[ \t]+(\w+(?:[ \t]*\.[ \t]*\w+)*)/m
    KOTLIN_IMPORT_RE     = /^[ \t]*import[ \t]+(\w+(?:[ \t]*\.[ \t]*\w+)*)(?:[ \t]*\.[ \t]*(\*))?(?:[ \t]+as[ \t]+(\w+))?/m
    KOTLIN_IDENTIFIER_RE = /\b[A-Za-z_][A-Za-z0-9_]*/
    KOTLIN_NAVIGATION_RE = /\b[A-Za-z_][A-Za-z0-9_]*(?:\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)+/

    private record TemplateSource, context : String, prefix : String, constants : Hash(String, String)

    class CandidateValues
      def initialize
        @values = Hash(String, String).new
        @ambiguous = Set(String).new
      end

      def add(name : String, value : String)
        return if @ambiguous.includes?(name)
        if current = @values[name]?
          @ambiguous << name if current != value
        else
          @values[name] = value
        end
      end

      def unique : Hash(String, String)
        values = @values.dup
        @ambiguous.each { |name| values.delete(name) }
        values
      end
    end

    def initialize
      @candidates_by_base = Hash(String, CandidateValues).new
      @package_candidates_by_base = Hash(String, Hash(String, CandidateValues)).new
      @constants_by_base = Hash(String, Hash(String, String)).new
      @package_constants_by_base = Hash(String, Hash(String, Hash(String, String))).new
      @owners_by_base = Hash(String, Hash(String, Hash(String, String))).new
      @namespaces_by_base = Hash(String, Set(String)).new
      @template_sources_by_base = Hash(String, Array(TemplateSource)).new
    end

    def add(base : String, source : String, constants : Hash(String, String)) : Nil
      return if constants.empty?
      code = Noir::KotlinSourceMask.visible_declarations(source)
      package = code.match(KOTLIN_PACKAGE_RE).try { |match| compact_reference(match[1]) } || ""
      prefix = package.empty? ? "" : "#{package}."
      candidates = @candidates_by_base[base] ||= CandidateValues.new
      templates = false

      constants.each do |name, value|
        next unless name.includes?('.')

        next unless name.starts_with?(prefix)
        candidates.add(name, value)
        templates ||= value.includes?('$')

        relative_name = name[prefix.size..]
        packages = @package_candidates_by_base[base] ||= Hash(String, CandidateValues).new
        package_candidates = packages[package] ||= CandidateValues.new
        package_candidates.add(relative_name, value)
      end
      remember_template_source(base, code, package, prefix, constants) if templates
    end

    # Java constants are already qualified by their declaring type. Keep
    # them in the project table so source imports and same-package type
    # references can resolve them without treating Java declarations as
    # Kotlin package-level constants.
    def add_qualified(base : String, constants : Hash(String, String)) : Nil
      return if constants.empty?
      candidates = @candidates_by_base[base] ||= CandidateValues.new
      constants.each do |name, value|
        candidates.add(name, value) if name.includes?('.')
      end
    end

    def finalize : Nil
      @candidates_by_base.each do |base, candidates|
        constants = candidates.unique
        @constants_by_base[base] = Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants)
      end

      @package_candidates_by_base.each do |base, packages|
        project_constants = @constants_by_base[base]?
        resolved_packages = Hash(String, Hash(String, String)).new
        packages.each do |package, candidates|
          constants = candidates.unique
          resolved_packages[package] = Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants, project_constants)
        end
        @package_constants_by_base[base] = resolved_packages
      end

      @constants_by_base.each do |base, constants|
        @owners_by_base[base] = constant_owners(constants)
        namespaces = Set(String).new
        constants.each_key do |qualified|
          offset = 0
          while dot = qualified.index('.', offset)
            namespaces << qualified[...dot]
            offset = dot + 1
          end
        end
        @namespaces_by_base[base] = namespaces
      end
      resolve_template_sources
    end

    # Constant initializers have the imports of their declaring file. Keep
    # only that context and referenced names, rather than the source buffer.
    private def remember_template_source(base, code, package, prefix, constants)
      references = Set(String).new
      constants.each_value do |value|
        value.scan(Noir::TreeSitterKotlinRouteExtractor::TEMPLATE_REF_RE) { |match| references << (match[1]? || match[2]) }
      end
      return if references.empty?
      context = String.build do |io|
        io << "package " << package << '\n' unless package.empty?
        code.scan(KOTLIN_IMPORT_RE) { |match| io << match[0] << '\n' }
        references.each { |name| io << name << '\n' }
      end
      sources = @template_sources_by_base[base] ||= [] of TemplateSource
      sources << TemplateSource.new(context, prefix, constants.dup)
    end

    private def resolve_template_sources
      # As with local interpolation, cap transitive work and retain unknown
      # references. Updating the existing scopes avoids rebuilding namespaces.
      3.times do
        changed = false
        @template_sources_by_base.each do |base, sources|
          project = @constants_by_base[base]
          sources.each do |source|
            resolved = for_source(base, source.context, source.constants)
            source.constants.each_key do |name|
              next unless name.starts_with?(source.prefix) && project.has_key?(name)
              value = resolved[name]? || next
              next if project[name] == value
              project[name] = value
              changed = true
              if dot = name.rindex('.')
                @owners_by_base[base][name[...dot]]?.try { |scope| scope[name[(dot + 1)..]] = value }
              end
              package = source.prefix.rchop('.')
              if scope = @package_constants_by_base[base]?.try(&.[package]?)
                relative = name[source.prefix.size..]
                scope[relative] = value if scope.has_key?(relative)
              end
            end
          end
        end
        break unless changed
      end
    end

    def constants_for(base : String) : Hash(String, String)
      @constants_by_base[base]? || Hash(String, String).new
    end

    def for_source(base : String, source : String, source_constants : Hash(String, String)) : Hash(String, String)
      local = source_constants.dup
      project_constants = constants_for(base)
      # No project constants means no import can contribute a value. Keep
      # the caller's table independent, without scanning or copying source.
      return Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(local) if project_constants.empty?
      owners = @owners_by_base[base]? || Hash(String, Hash(String, String)).new
      package_constants = @package_constants_by_base[base]? || Hash(String, Hash(String, String)).new
      namespaces = @namespaces_by_base[base]?
      code = Noir::KotlinSourceMask.visible_declarations(source, include_template_code: true)
      scopes = [] of Hash(String, String)
      navigations = Set(String).new
      star_imports = [] of String
      explicit_imports = Hash(String, String).new
      conflicting_imports = Set(String).new

      code.scan(KOTLIN_IMPORT_RE) do |match|
        qualified = compact_reference(match[1])
        if match[2]?
          next unless namespaces.try(&.includes?(qualified))
          next if star_imports.includes?(qualified)
          star_imports << qualified
          owners[qualified]?.try { |scope| scopes << scope }
          next
        end

        dot = qualified.rindex('.')
        next unless dot
        alias_name = match[3]? || qualified[(dot + 1)..]
        if previous = explicit_imports[alias_name]?
          conflicting_imports << alias_name if previous != qualified
        else
          explicit_imports[alias_name] = qualified
        end
      end

      package = code.match(KOTLIN_PACKAGE_RE).try { |match| compact_reference(match[1]) } || ""
      same_package_scope = package_constants[package]?
      if !star_imports.empty? || namespaces.try(&.includes?(package)) ||
         explicit_imports.any? { |_, qualified| owners.has_key?(qualified) }
        code.scan(KOTLIN_NAVIGATION_RE) { |match| navigations << compact_reference(match[0]) }
      end

      # Reserve explicit names even when their declarations are missing from
      # the string index. A wildcard cannot replace an unknown or conflicting
      # import. Source-local bindings still take priority.
      explicit_imports.each do |alias_name, qualified|
        next if conflicting_imports.includes?(alias_name)
        if value = project_constants[qualified]?
          local[alias_name] ||= value
        elsif scope = owners[qualified]?
          prefix = "#{alias_name}."
          navigations.each do |navigation|
            next unless navigation.starts_with?(prefix)
            name = navigation[(alias_name.size + 1)..]
            if value = scope[name]?
              local[navigation] ||= value
            end
          end
        end
      end

      unless package.empty?
        navigations.each do |navigation|
          next if explicit_root?(navigation, explicit_imports)
          if value = project_constants["#{package}.#{navigation}"]?
            local[navigation] ||= value
          end
        end
      end
      if constants = package_constants[package]?
        navigations.each do |navigation|
          next if explicit_root?(navigation, explicit_imports)
          if value = constants[navigation]?
            local[navigation] ||= value
          end
        end
      end

      unless star_imports.empty? || navigations.empty?
        navigations.each do |navigation|
          next if local.has_key?(navigation)
          next if explicit_root?(navigation, explicit_imports)
          candidate : String? = nil
          ambiguous = false
          star_imports.each do |owner|
            next unless value = project_constants["#{owner}.#{navigation}"]?
            if candidate && candidate != value
              ambiguous = true
              break
            end
            candidate = value
          end
          local[navigation] = candidate if candidate && !ambiguous
        end
      end

      unless scopes.empty? && same_package_scope.nil?
        identifiers = Set(String).new
        code.scan(KOTLIN_IDENTIFIER_RE) { |match| identifiers << match[0] }
        identifiers.each do |name|
          next if local.has_key?(name) || explicit_imports.has_key?(name)
          if value = same_package_scope.try(&.[name]?)
            local[name] = value
            next
          end
          candidate : String? = nil
          ambiguous = false
          scopes.each do |scope|
            next unless value = scope[name]?
            if candidate && candidate != value
              ambiguous = true
              break
            end
            candidate = value
          end
          local[name] = candidate if candidate && !ambiguous
        end
      end

      Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(local, project_constants)
    end

    private def compact_reference(text : String) : String
      text.matches?(/\s/) ? text.gsub(/\s+/, "") : text
    end

    private def explicit_root?(reference : String, imports : Hash(String, String)) : Bool
      return false if imports.empty?
      dot = reference.index('.') || return false
      imports.has_key?(reference[...dot])
    end

    private def constant_owners(constants : Hash(String, String)) : Hash(String, Hash(String, String))
      owners = Hash(String, Hash(String, String)).new
      constants.each do |qualified, value|
        next unless dot = qualified.rindex('.')
        owner = qualified[...dot]
        name = qualified[(dot + 1)..]
        (owners[owner] ||= Hash(String, String).new)[name] ||= value
      end
      owners
    end
  end
end
