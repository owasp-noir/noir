require "file_utils"
require "../../../../spec_helper"
require "../../../../../src/models/code_locator"
require "../../../../../src/analyzer/analyzers/asp/classic"

private def classic_method_endpoints(source : String) : Array(Endpoint)
  temp_dir = File.tempname("noir_asp_method")
  Dir.mkdir_p(temp_dir)
  path = File.join(temp_dir, "method.asp")
  File.write(path, source)

  locator = CodeLocator.instance
  locator.clear_all
  locator.register_file(path, source)

  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Asp::Classic.new(options).analyze
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe "Classic ASP request method detection" do
  it "detects POST guarded by Request.ServerVariables.Item" do
    endpoints = classic_method_endpoints(<<-ASP)
      <%
      If Request.ServerVariables.Item("REQUEST_METHOD") = "POST" Then
        Response.Write "posted"
      End If
      %>
      ASP

    endpoints.map(&.method).sort.should eq(["GET", "POST"])
  end

  it "does not infer POST from request-method text in a VBScript string" do
    endpoints = classic_method_endpoints(<<-ASP)
      <%
      Response.Write "Request.ServerVariables.Item(""REQUEST_METHOD"") = ""POST"""
      %>
      ASP

    endpoints.map(&.method).should eq(["GET"])
  end
end
