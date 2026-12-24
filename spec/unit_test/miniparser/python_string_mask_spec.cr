require "../../spec_helper"
require "../../../src/miniparsers/python_route_extractor_ts"

describe "Python triple-quoted string masking" do
  it "preserves code beside docstrings and UTF-8 byte coordinates" do
    source = <<-PYTHON
      text = """한글 documentation
      class Fake(BaseHTTPRequestHandler):
          pass
      """; self.headers.get("X-Closing")
      """inline docs"""; self.headers.get("X-Inline")
      PYTHON

    masked = Noir::TreeSitterPythonRouteExtractor.mask_triple_quoted_strings(source)
    masked.bytesize.should eq(source.bytesize)
    masked.count('\n').should eq(source.count('\n'))
    masked.should_not contain("Fake")
    masked.should_not contain("documentation")
    masked.should contain("self.headers.get(\"X-Closing\")")
    masked.should contain("self.headers.get(\"X-Inline\")")
  end

  it "keeps f-string expressions and ordinary quoted values" do
    source = <<-PYTHON
      text = f"""Tenant: {self.headers.get('X-Tenant')}"""
      path = "/live"
      PYTHON
    masked = Noir::TreeSitterPythonRouteExtractor.mask_triple_quoted_strings(source)
    masked.should contain("self.headers.get('X-Tenant')")
    masked.should contain("\"/live\"")
    masked.should_not contain("Tenant:")
    masked.bytesize.should eq(source.bytesize)
  end

  it "ignores delimiter examples inside comments and single-quoted strings" do
    source = "# \"\"\" documentation\ntext = '\"\"\"'\n"
    Noir::TreeSitterPythonRouteExtractor.mask_triple_quoted_strings(source).should eq(source)
  end

  it "optionally removes Python comments while preserving quoted hashes" do
    source = "value = '#kept' # gone\n"
    masked = Noir::TreeSitterPythonRouteExtractor.mask_triple_quoted_strings(source, strip_comments: true)
    masked.should contain("'#kept'")
    masked.should_not contain("gone")
    masked.bytesize.should eq(source.bytesize)
  end

  it "keeps triple-quoted literal route arguments" do
    source = "cherrypy.quickstart(Root(), script_name=((r\"\"\"/api\"\"\")))\n"
    Noir::TreeSitterPythonRouteExtractor.mask_triple_quoted_strings(source).should eq(source)
  end

  it "keeps prefix checks valid when the byte window cuts a UTF-8 character" do
    %w[r R u U f F rf fr].each do |prefix|
      source = "text = #{prefix}\"\"\"한글 설명\"\"\"\npath = '/한글'\nkeep()\n"
      masked = Noir::TreeSitterPythonRouteExtractor.mask_triple_quoted_strings(source)
      masked.should_not contain("설명")
      masked.should contain("'/한글'")
      masked.should contain("keep()")
      masked.bytesize.should eq(source.bytesize)
    end
  end
end
