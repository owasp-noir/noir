require "html"
require "../models/output_builder"

@[Noir::OutputFormat(name: "junit", description: "JUnit XML", order: 72, structured: true)]
class OutputBuilderJunit < OutputBuilder
  # Reporting an inventory does not run an assertion per endpoint. A clean
  # scan yields one passing case. Otherwise each issue has its own case.
  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    failures = passive_results.size
    errors = analyzer_failures.size
    tests = Math.max(1, failures + errors)
    counts = %(tests="#{tests}" failures="#{failures}" errors="#{errors}" skipped="0")
    stream_document(rows: tests) do |io|
      io.puts %(<?xml version="1.0" encoding="UTF-8"?>)
      io.puts %(<testsuites name="Noir" #{counts}>)
      io.puts %(  <testsuite name="Noir" #{counts}>)
      io.puts %(    <properties><property name="endpoints" value="#{endpoints.size}"/></properties>)
      if failures.zero? && errors.zero?
        io.puts %(    <testcase classname="Noir" name="Scan completed"/>)
      else
        write_cases(io, passive_results)
      end
      io.puts "  </testsuite>"
      io.puts "</testsuites>"
    end
  end

  private def write_cases(io : IO, results : Array(PassiveScanResult))
    results.each_with_index(1) do |result, i|
      io << %(    <testcase classname="Noir.Passive" name=")
      xml(io, result.id)
      io << " #" << i << %(">\n      <failure type=")
      xml(io, result.info.severity)
      io << %(" message=")
      xml(io, result.info.name)
      io << %(">)
      xml(io, result.file_path)
      io << ':' << result.line_number << "</failure>\n    </testcase>\n"
    end
    analyzer_failures.each_with_index(1) do |error, i|
      io << %(    <testcase classname="Noir.Analyzer" name=")
      xml(io, error.tech)
      io << " #" << i << %(">\n      <error type="AnalyzerFailure" message=")
      xml(io, error.message)
      io << %("/>\n    </testcase>\n)
    end
  end

  # HTML.escape uses the five XML-safe entities. XML 1.0 also excludes
  # U+FFFE and U+FFFF even when they are valid UTF-8.
  private def xml(io : IO, value : String)
    text = ControlChars.escape(value.valid_encoding? ? value : value.scrub)
    if text.includes?('\uFFFE') || text.includes?('\uFFFF')
      text = text.gsub('\uFFFE', '\uFFFD').gsub('\uFFFF', '\uFFFD')
    end
    HTML.escape(text, io)
  end
end
