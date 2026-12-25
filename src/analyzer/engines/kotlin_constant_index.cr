require "../../miniparsers/kotlin_route_extractor_ts"
require "../../miniparsers/kotlin_source_mask"

module Analyzer::Kotlin
  # Project string constants, scoped like Kotlin source imports. The index
  # keeps ambiguous short names out of project-wide resolution while still
  # resolving same-package and explicitly imported references per file.
  class ConstantIndex
    KOTLIN_PACKAGE_RE    = /^[ \t]*package[ \t]+([\w.]+)/m
    KOTLIN_IMPORT_RE     = /^[ \t]*import[ \t]+([\w.]+)(\*)?(?:[ \t]+as[ \t]+(\w+))?/m
    KOTLIN_IDENTIFIER_RE = /\b[A-Za-z_][A-Za-z0-9_]*/
    KOTLIN_NAVIGATION_RE = /\b[A-Za-z_][A-Za-z0-9_.]*\.[A-Za-z_][A-Za-z0-9_]*\b/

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
    end

    def add(base : String, source : String, constants : Hash(String, String)) : Nil
      return if constants.empty?
      code = Noir::KotlinSourceMask.visible_declarations(source)
      package = code.match(KOTLIN_PACKAGE_RE).try(&.[1]) || ""
      prefix = package.empty? ? "" : "#{package}."
      candidates = @candidates_by_base[base] ||= CandidateValues.new

      constants.each do |name, value|
        next unless name.includes?('.')

        candidates.add(name, value)
        next unless name.starts_with?(prefix)

        relative_name = name[prefix.bytesize..]
        packages = @package_candidates_by_base[base] ||= Hash(String, CandidateValues).new
        package_candidates = packages[package] ||= CandidateValues.new
        package_candidates.add(relative_name, value)
      end
    end

    # Java constants are already qualified by their declaring type. Keep
    # them in the project table so source imports and same-package type
    # references can resolve them without treating Java declarations as
    # Kotlin package-level constants.
    def add_qualified(base : String, constants : Hash(String, String)) : Nil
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
      code = Noir::KotlinSourceMask.visible_declarations(source, include_template_code: true)
      scopes = [] of Hash(String, String)
      navigations = Set(String).new
      star_imports = [] of String
      code.scan(KOTLIN_NAVIGATION_RE) { |match| navigations << match[0] }

      code.scan(KOTLIN_IMPORT_RE) do |match|
        qualified = match[1]
        if match[2]?
          owner = qualified.ends_with?('.') ? qualified.rchop('.') : qualified
          star_imports << owner
          owners[owner]?.try { |scope| scopes << scope }
          next
        end

        dot = qualified.rindex('.')
        next unless dot
        alias_name = match[3]? || qualified[(dot + 1)..]
        if value = project_constants[qualified]?
          local[alias_name] ||= value
        elsif scope = owners[qualified]?
          navigations.each do |navigation|
            next unless navigation.starts_with?("#{alias_name}.")
            name = navigation[(alias_name.bytesize + 1)..]
            if value = scope[name]?
              local[navigation] ||= value
            end
          end
        end
      end

      package = code.match(KOTLIN_PACKAGE_RE).try(&.[1]) || ""
      unless package.empty?
        navigations.each do |navigation|
          if value = project_constants["#{package}.#{navigation}"]?
            local[navigation] ||= value
          end
        end
      end
      same_package_scope : Hash(String, String)? = nil
      if constants = package_constants[package]?
        navigations.each do |navigation|
          if value = constants[navigation]?
            local[navigation] ||= value
          end
        end
        same_package_scope = constants
      end

      unless star_imports.empty? || navigations.empty?
        navigations.each do |navigation|
          next if local.has_key?(navigation)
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
          next if local.has_key?(name)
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
