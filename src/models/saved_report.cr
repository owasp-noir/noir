require "json"
require "./endpoint"
require "./analyzer_failure"
require "../output_builder/json"

module Noir
  # A `noir scan -f json` report read back from disk, for `noir diff`.
  #
  # Only what a diff compares is kept: the endpoints and the analyzer errors
  # that say which of them may be missing. Fields the reader does not know
  # are ignored, so a report from a newer Noir with the same
  # `schema_version` still loads; that is the promise an unchanged version
  # makes. A newer `schema_version` is refused instead of misread.
  struct SavedReport
    class Invalid < Exception
    end

    # Endpoint fields version 1 always writes that earlier releases did not:
    # v0.22 has none of them and v0.29 only `internal`. Filled in for an
    # unversioned report, with the value that means nothing was recorded.
    UNVERSIONED_DEFAULTS = {
      "internal" => JSON::Any.new(false),
      "kind"     => JSON::Any.new(""),
      "callees"  => JSON::Any.new([] of JSON::Any),
    }

    getter path : String
    getter endpoints : Array(Endpoint)
    # nil when the release that wrote the report did not record them, which
    # is not the same as a scan without any.
    getter recorded_errors : Array(AnalyzerFailure)?
    # nil for a report written before reports carried `schema_version`.
    getter schema_version : Int32?

    def initialize(@path : String, @endpoints : Array(Endpoint), @recorded_errors : Array(AnalyzerFailure)?, @schema_version : Int32?)
    end

    def errors : Array(AnalyzerFailure)
      recorded_errors || [] of AnalyzerFailure
    end

    # The report itself says every analyzer ran.
    def complete? : Bool
      !!recorded_errors.try(&.empty?)
    end

    def versioned? : Bool
      !schema_version.nil?
    end

    def self.load(path : String) : SavedReport
      raise Invalid.new("#{path}: no such file") unless File.exists?(path)
      raise Invalid.new("#{path}: is a directory, expected a `noir scan -f json` report") if File.directory?(path)
      parse(File.read(path), path)
    rescue ex : IO::Error
      raise Invalid.new("#{path}: #{ex.message}")
    end

    def self.parse(text : String, path : String) : SavedReport
      document = begin
        JSON.parse(text)
      rescue JSON::ParseException
        raise Invalid.new("#{path}: not a JSON document. noir diff reads `noir scan -f json` reports; JSONL streams are not supported")
      end
      fields = document.as_h? || raise Invalid.new("#{path}: expected a JSON object, as `noir scan -f json` writes")
      if !fields.has_key?("endpoints") && %w[added removed changed].all? { |key| fields[key]?.try(&.as_a?) }
        raise Invalid.new("#{path}: is a diff report. noir diff compares two `noir scan -f json` reports")
      end

      version = schema_version(fields, path)
      list = fields["endpoints"]? || raise Invalid.new("#{path}: has no `endpoints` field, so it is not a `noir scan -f json` report")
      items = list.as_a? || raise Invalid.new("#{path}: expected `endpoints` to be an array")
      endpoints = items.map_with_index { |item, index| endpoint(item, index, path, version.nil?) }

      errors = nil
      if raw = fields["errors"]?
        entries = raw.as_a? || raise Invalid.new("#{path}: expected `errors` to be an array")
        errors = entries.map_with_index { |item, index| failure(item, index, path) }
      elsif version
        raise Invalid.new("#{path}: has no `errors` field, which every version #{version} report has")
      end

      new(path, endpoints, errors, version)
    end

    private def self.schema_version(fields : Hash(String, JSON::Any), path : String) : Int32?
      raw = fields["schema_version"]?
      return if raw.nil?
      version = raw.as_i64?
      raise Invalid.new("#{path}: expected `schema_version` to be a positive integer, got #{raw.to_json}") if version.nil? || version < 1
      supported = OutputBuilderJson::SCHEMA_VERSION
      if version > supported
        raise Invalid.new("#{path}: uses report schema version #{version}, and this noir reads version #{supported}. " \
                          "Upgrade noir, or compare reports written by the same version")
      end
      version.to_i32
    end

    private def self.endpoint(item : JSON::Any, index : Int32, path : String, unversioned : Bool) : Endpoint
      fields = item.as_h?
      unless fields && fields["url"]?.try(&.as_s?) && fields["method"]?.try(&.as_s?)
        raise Invalid.new("#{path}: expected `endpoints[#{index}]` to be an endpoint with a string `url` and `method`")
      end
      fields = UNVERSIONED_DEFAULTS.merge(fields) if unversioned
      Endpoint.from_json(fields.to_json)
    rescue ex : JSON::SerializableError | JSON::ParseException | TypeCastError | ArgumentError
      raise Invalid.new("#{path}: `endpoints[#{index}]` #{ex.message}")
    end

    private def self.failure(item : JSON::Any, index : Int32, path : String) : AnalyzerFailure
      AnalyzerFailure.from_json(item.to_json)
    rescue ex : JSON::SerializableError | JSON::ParseException | TypeCastError
      raise Invalid.new("#{path}: `errors[#{index}]` should have a string `tech` and `message` (#{ex.message})")
    end
  end
end
