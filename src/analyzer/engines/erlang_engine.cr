require "../../models/analyzer"
require "./file_scan_engine"
require "../analyzers/erlang/erlang_helper"

module Analyzer::Erlang
  # Shared base for Erlang framework analyzers (Cowboy, Elli).
  # Supplies the Erlang source file set, filters out rebar3 test trees and
  # Common Test / EUnit modules through Noir::FileRole, and provides
  # deterministic parallel file scanning via FileScanEngine.
  abstract class ErlangEngine < FileScanEngine
    ERLANG_SOURCE_EXTENSIONS = [".erl", ".hrl"]

    protected def scan_target_files : Array(String)
      get_files_by_extensions(ERLANG_SOURCE_EXTENSIONS)
    end

    protected def scan_accepts?(path : String) : Bool
      !file_role(path, Helper::REBAR_TEST).test?
    end
  end
end
