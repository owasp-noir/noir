require "../../models/analyzer"
require "../../miniparsers/kotlin_source_mask"
require "../../miniparsers/kotlin_source_patterns"

# Shared helpers for Kotlin analyzers (CLI / ktor / spring / http4k).
# They each extend `Analyzer` directly rather than a
# language-specific engine, so the helpers live as class methods on
# `Analyzer::Kotlin::KotlinEngine` and the callers import it
# explicitly. Promoting to a real engine class would be churn for
# little gain — three analyzers, one helper.
module Analyzer::Kotlin
  module KotlinEngine
    # Standard Kotlin/JUnit/Gradle test-source conventions:
    #
    #   * `/src/test/`                — Maven/Gradle JVM test root
    #   * `/testFixtures/`            — Gradle test-fixture source set
    #   * `/jvmTest/` `/commonTest/`  — Gradle Kotlin Multiplatform test source sets
    #   * `/jsTest/` `/nativeTest/`
    #   * `/src/<target>Test/`        — target-specific Gradle test source sets
    #     such as `androidUnitTest` and `iosSimulatorArm64Test`
    #   * `/test/` anywhere under a Gradle `kotlin { }` source dir (KMP
    #     uses `<target>/test/` rather than the `src/test/` Maven layout)
    #   * `/testData/`                — Kotlin compiler-plugin fixture dir
    #     used by `ktor-compiler-plugin/testData/...`
    #   * Filenames ending in `Test.kt` / `Tests.kt` — JUnit/Kotest
    #
    # ktor's own repo registers ~370 phantom endpoints from
    # `ktor-client/...-tests/` modules and `*/jvm/test/...` directories
    # that exercise the routing DSL under inline test servers.
    #
    # Takes the scan-base-relative path (`Analyzer#base_relative_path`),
    # never the absolute one. `/test/` is generic enough that matching the
    # absolute path made the answer depend on where the checkout lived:
    # the same tree under `~/work/test/` reported 0 endpoints instead of
    # 93.
    #
    # One precompiled `Regex.union` (PCRE2 JIT, auto-escapes each literal)
    # replaces the eight OR-ed `String#includes?` passes — equivalent to
    # any of those substrings. Basename `Test.kt` / `Tests.kt` checks stay
    # separate: putting them in the union would also match mid-path
    # segments like `.../FooTest.kt/bar.kt`.
    TEST_PATH_RE = Regex.union(
      "/src/test/",
      "/testFixtures/",
      "/jvmTest/",
      "/commonTest/",
      "/jsTest/",
      "/nativeTest/",
      "/test/",
      "/testData/",
      %r{/src/[^/]*Test/},
    )

    TEST_SOURCES               = Noir::FileRole::Convention.new(:test, path: TEST_PATH_RE, name: /Tests?\.kt\z/)
    JAVA_TYPE_REFERENCE_RE     = /\b([A-Z][A-Za-z0-9_]*)\./
    JAVA_TYPE_ALIAS_RE         = /^[ \t]*import[ \t]+[\w.]+\.([A-Z][A-Za-z0-9_]*)[ \t]+as[ \t]+([A-Za-z_][A-Za-z0-9_]*)/m
    POTENTIAL_KTOR_ROUTE_RE    = /\brouting\b|\b(?:Route|Routing)\s*\./
    KOTLIN_TYPE_DECLARATION_RE = /\b(?:class|object)\b/

    def self.test_path?(relative_path : String) : Bool
      Noir::FileRole.classify(relative_path, TEST_SOURCES).test?
    end

    # Collect references during the Kotlin pass, retaining type names
    # instead of every source buffer. No Java files means no masking or
    # basename lookups are needed, even for large Kotlin-only projects.
    class JavaReferences
      @by_base = Hash(String, Set(String)).new
      @enabled = !CodeLocator.instance.files_by_extension(".java").empty?

      def add(base : String, source : String) : Nil
        return unless @enabled
        names = KotlinEngine.referenced_java_type_names(source)
        (@by_base[base] ||= Set(String).new).concat(names) unless names.empty?
      end

      def files(&configured_base_for : String -> String) : Array(String)
        return [] of String if @by_base.empty?
        referenced = Set(String).new
        @by_base.each do |base, names|
          names.each do |name|
            CodeLocator.instance.files_by_basename("#{name}.java").each do |path|
              referenced << path if configured_base_for.call(path) == base
            end
          end
        end
        referenced.to_a.sort!
      end
    end

    # All supported http4k registrations use one of these identifiers.
    # Reject model and client files before allocating masks or parsing.
    def self.http4k_source_roles(content : String) : Tuple(Bool, Bool)
      return {false, false} unless content.includes?("bind") || content.includes?("routes") || content.includes?("contract")
      return {false, false} unless content.includes?("org.http4k") || content.includes?("bindContract")
      code = Noir::KotlinSourceMask.visible(content)
      contract = code.includes?("bindContract")
      routes = code.includes?("org.http4k") && (code.includes?("bind") || code.includes?("routes") || code.includes?("contract"))
      {routes, contract}
    end

    # Only executable Kotlin references can pull a Java file into the
    # constant index. Documentation and examples often name Java types too.
    def self.referenced_java_type_names(source : String) : Set(String)
      return Set(String).new unless source.matches?(JAVA_TYPE_REFERENCE_RE)

      names = Set(String).new
      visible = Noir::KotlinSourceMask.visible(source, include_template_code: true)
      visible.scan(JAVA_TYPE_REFERENCE_RE) do |match|
        names << match[1]
      end
      if visible.includes?("as")
        visible.scan(JAVA_TYPE_ALIAS_RE) do |match|
          # A fully qualified use can name a real Java class with the alias's
          # spelling too. Preserve that candidate while adding the import owner.
          names << match[1] if names.includes?(match[2])
        end
      end
      names
    end

    # Ktor route extraction parses full Kotlin trees, so keep comment and
    # string examples out of its prefilter while preserving a cheap rejection
    # for files that contain no route marker at all.
    def self.potential_ktor_route_file?(content : String) : Bool
      return false unless content.matches?(POTENTIAL_KTOR_ROUTE_RE)
      Noir::KotlinSourceMask.visible(content).matches?(POTENTIAL_KTOR_ROUTE_RE)
    end

    # Ktor resolves request body properties from class/object declarations.
    # Ignore declarations shown only in examples before retaining or parsing
    # the source in that secondary index.
    def self.potential_type_declaration_file?(content : String) : Bool
      return false unless content.matches?(KOTLIN_TYPE_DECLARATION_RE)
      Noir::KotlinSourceMask.visible(content).matches?(KOTLIN_TYPE_DECLARATION_RE)
    end

    # Ktor builds three indexes over the same files. Resolve their gates
    # together so a route file with models and resources is masked once.
    def self.ktor_source_roles(content : String) : Tuple(Bool, Bool, Bool)
      ktor_source_roles(content) { |_visible| }
    end

    # Yield the shared mask for model declarations while it is still local,
    # so adapters can index names without retaining a captured source buffer.
    def self.ktor_source_roles(content : String, & : String ->) : Tuple(Bool, Bool, Bool)
      resource = Noir::KotlinSourcePatterns.ktor_resource_annotation?(content)
      routes = content.matches?(POTENTIAL_KTOR_ROUTE_RE)
      models = content.matches?(KOTLIN_TYPE_DECLARATION_RE)
      return {false, false, false} unless resource || routes || models

      visible = Noir::KotlinSourceMask.visible(content)
      model_source = models && visible.matches?(KOTLIN_TYPE_DECLARATION_RE)
      yield visible if model_source
      {
        resource && Noir::KotlinSourcePatterns.ktor_resource_annotation?(visible),
        routes && visible.matches?(POTENTIAL_KTOR_ROUTE_RE),
        model_source,
      }
    end
  end
end
