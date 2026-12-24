require "../../miniparsers/scala_syntax"
require "../../models/analyzer"
require "../../miniparsers/scala_callee_extractor"
require "../../minilexers/scala_lexer"

require "./file_scan_engine"

module Analyzer::Scala
  abstract class ScalaEngine < FileScanEngine
    SCALA_ROUTE_INTERPOLATION_RE = /(?<!\$)\$\{([A-Za-z_]\w*)\}|(?<!\$)\$([A-Za-z_]\w*)/

    # `.scala` sources from the extension index, minus common test source sets
    # (Specs/Suites build throwaway route tables nothing serves). Subclasses
    # that need a custom scan shape can override `analyze` and call this
    # helper directly. Paths are detector-registered regular files — no
    # per-path `File.exists?` / `File.directory?`.
    protected def scan_target_files : Array(String)
      get_files_by_extension(".scala").reject { |path| file_role(path, SCALA_TEST_SOURCES).test? }
    end

    SCALA_TEST_SOURCES = Noir::FileRole::Convention.new(:test, path: Regex.union(
      "/src/test/", "/src/sbt-test/", "/src/it/", "/tests/src/", "/testserver/src/"
    ))

    protected def attach_scala_callees(endpoint : Endpoint, callees : Array(Noir::ScalaCalleeExtractor::Entry))
      Noir::ScalaCalleeExtractor.attach_to(endpoint, callees)
    end

    # Route interpolations that name a single variable are path parameters,
    # not literal `$` segments. Keep the route syntax used by each adapter.
    protected def normalize_scala_route_interpolations(route : String) : String
      route.gsub(SCALA_ROUTE_INTERPOLATION_RE) do |_, match|
        ":#{match[1]? || match[2]? || ""}"
      end
    end
  end
end
