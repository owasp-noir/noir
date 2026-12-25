require "spec"
require "../../../src/miniparsers/ruby_route_extractor"
require "../../../src/miniparsers/ruby_request_extractor"
require "../../../src/miniparsers/ruby_body_extractor"
require "../../../src/miniparsers/hanami_route_extractor"
require "../../../src/miniparsers/padrino_route_extractor"
require "../../../src/miniparsers/webrick_extractor"

private def ruby_followup_paths(source : String) : Array(String)
  Noir::RubyRouteExtractor.extract(source).map(&.path)
end

private def ruby_followup_argument(source : String) : Noir::RubySourceIndex::Argument
  Noir::RubySourceIndex.parse(source).calls.first.arguments.first
end

describe "Ruby followup literal precision" do
  it "decodes escaped percent delimiters without leaking backslashes" do
    ruby_followup_paths(%q(get %Q{/a\}b} do end)).should eq(["/a}b"])
    ruby_followup_paths("get %(/a\\)b) do end").should eq(["/a)b"])
    ruby_followup_paths(%q(get %q{/a\}b} do end)).should eq(["/a}b"])
  end

  it "decodes Ruby hexadecimal bytes in paths and input names" do
    ruby_followup_paths(%q(get "\x2fapi\x2fusers" do end)).should eq(["/api/users"])
    Noir::RubyRequestExtractor.extract(%q(params["\x70age"])).map(&.name).should eq(["page"])
  end

  it "decodes Ruby octal bytes without reading past three digits" do
    ruby_followup_paths(%q(get "\057api\057users" do end)).should eq(["/api/users"])
    ruby_followup_argument(%q(get "\1412")).value.should eq("a2")
  end

  it "decodes fixed Unicode codepoints" do
    ruby_followup_paths(%q(get "/\u0061\u0062" do end)).should eq(["/ab"])
  end

  it "decodes multiple braced Unicode codepoints and supplementary characters" do
    ruby_followup_paths(%q(get "/\u{D55C AE00}/\u{1F600}" do end)).should eq(["/한글/😀"])
  end

  it "combines escaped UTF-8 bytes and rejects invalid byte sequences" do
    ruby_followup_paths(%q(get "/\xC3\xA9/\303\251" do end)).should eq(["/é/é"])
    ruby_followup_paths(%q(get "/\xff" do end)).should be_empty
    ruby_followup_argument(%q(get "/\xff")).string_template.should be_nil
  end

  it "does not guess paths from invalid Unicode and unresolved control escapes" do
    ruby_followup_paths(%q(get "/\uD800" do end)).should be_empty
    ruby_followup_paths(%q(get "/\u{110000}" do end)).should be_empty
    ruby_followup_paths(%q(get "/\M-a" do end)).should be_empty
    ruby_followup_paths(%q(get "/\M-a/#{id}" do end)).should be_empty
  end

  it "decodes standard Ruby double-quoted escape characters" do
    ruby_followup_argument(%q(get "\a\b\e\f\n\r\s\t\v")).value.should eq("\a\b\e\f\n\r \t\v")
    ruby_followup_argument(%q(get %Q{X\sKey})).value.should eq("X Key")
  end

  it "preserves unknown single-quoted escapes and decodes double-quoted ones" do
    ruby_followup_argument(%q(get '\n\q')).value.should eq(%q(\n\q))
    ruby_followup_argument(%q(get "\q")).value.should eq("q")
  end

  it "consumes LF and CRLF continuations in a double-quoted path" do
    ruby_followup_paths("get \"/one\\\ntwo\" do end").should eq(["/onetwo"])
    ruby_followup_paths("get \"/one\\\r\ntwo\" do end").should eq(["/onetwo"])
  end

  it "distinguishes escaped markers from actual interpolation in one literal" do
    source = %q(get %Q{/\#{fixed}/#{live}/\#@literal/#@current} do end)
    ruby_followup_paths(source).should eq([%q(/#{fixed}/{live}/#@literal/{current})])
  end

  it "preserves a decoded backslash immediately before actual interpolation" do
    ruby_followup_paths(%q(get "/\\#{id}" do end)).should eq(["/\\{id}"])
  end

  it "uses byte spans correctly after non-ASCII content and Unicode escapes" do
    ruby_followup_paths(%q(get "/한글/\u{1F600}/#{key}" do end)).should eq(["/한글/😀/{key}"])
  end

  it "recognizes bare class and global variable interpolation" do
    ruby_followup_paths(%q(get "/#@@tenant/#$suffix" do end)).should eq(["/{tenant}/{suffix}"])
  end

  it "normalizes actual regex interpolation while preserving regex escapes" do
    ruby_followup_paths(%q(get %r{/\#{fixed}/#{live}} do end)).should eq([%q(/\#{fixed}/{live})])
  end

  it "decodes quoted symbol keys while keeping interpolated keys unknown" do
    source = <<-'RUBY'
      params[:"\x6eame"]; cookies[%s(session\)id)]; params[:"#{runtime}"]
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(["name", "session)id"])
  end

  it "does not classify interpolated percent-array elements as literal values" do
    index = Noir::RubySourceIndex.parse(%q(verbs = %W[get #{runtime}]; names = %I[known #{computed}]))
    index.assignments["verbs"].values.should eq(["get"])
    index.assignments["names"].values.should eq(["known"])
  end

  it "retains raw dynamic string templates for Rails binding substitution" do
    argument = ruby_followup_argument(%q(get "/\x61/#{kind}"))
    argument.value.should be_nil
    argument.string_template.should eq(%q(/\x61/#{kind}))
    ruby_followup_paths(%q(get "/\x61/#{kind}" do end)).should eq(["/a/{kind}"])
  end

  it "keeps Hanami escaped literal markers separate from dynamic placeholders" do
    source = %q(class Routes < Hanami::Routes; get %Q{/\#{fixed}/#{live}}, to: 'show'; end)
    Noir::HanamiRouteExtractor.extract(source).map(&.path).should eq([%q(/#{fixed}/{live})])
  end

  it "decodes Padrino namespace and mapped paths once" do
    source = <<-'RUBY'
      class App < Padrino::Application
        namespace %Q{/\x61pi/#{version}} do
          get :show, map: %Q{/\#{fixed}/#{id}}
          get %Q{/items/\u0061}
        end
      end
      RUBY
    Noir::PadrinoRouteExtractor.extract(source).map(&.path).should eq([
      %q(/#{fixed}/{id}), "/api/{version}/items/a",
    ])
  end
end

describe "Ruby followup binding precision" do
  it "hides optional parameter bindings without hiding identifiers in defaults" do
    source = "->(params = cookies[:fallback]) { params[:local]; headers[:inside] }; params[:outside]"
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[fallback inside outside])
  end

  it "hides rest, keyword rest and captured block request names" do
    source = <<-RUBY
      ->(*params) { params[:rest] }
      ->(**headers) { headers[:keyword_rest] }
      ->(&cookies) { cookies[:block] }
      params[:outside]
      headers[:real_header]
      cookies[:real_cookie]
      RUBY
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[outside real_header real_cookie])
  end

  it "hides required keyword bindings while visiting their default expressions" do
    source = "->(params:, headers: cookies[:fallback]) { params[:local]; headers[:local] }; cookies[:real]"
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[fallback real])
  end

  it "hides nested destructured bindings and restores their outer receivers" do
    source = "rows.each { |(params, (request, other))| params[:local]; request.env['HTTP_FAKE']; cookies[:live] }; params[:real]"
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[live real])
  end

  it "restores parsed aliases hidden by optional and destructured parameters" do
    source = <<-RUBY
      data = JSON.parse(request.body.read)
      ->(data = {}) { data[:optional] }
      rows.each { |(data, other)| data[:destructured] }
      data[:real]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["real"])
  end

  it "ignores a request hidden in keyword or rest parameters" do
    source = <<-RUBY
      ->(request:) { JSON.parse(request.body.read)[:keyword] }
      ->(*request) { JSON.parse(request.body.read)[:rest] }
      JSON.parse(request.body.read)[:real]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["real"])
  end

  it "follows exactly one expression through wrapped body and parsed aliases" do
    source = <<-RUBY
      io = (request.body)
      data = (::JSON.parse((io).read))
      (data).fetch(:name)
      JSON.parse((request.body).read)[:direct]
      JSON.parse((other; request.body.read))[:uncertain]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(%w[name direct])
  end

  it "reads all literal keys from query and cookie plural accessors" do
    source = "params.values_at(:one, :two); cookies.fetch_values('sid', 'csrf'); params.fetch(:page, :not_a_key); params.dig(:filter, :nested)"
    Noir::RubyRequestExtractor.extract(source).map(&.name).should eq(%w[one two sid csrf page filter])
  end

  it "reads all parsed-body keys while leaving dynamic keys unresolved" do
    source = "data = JSON.parse(request.body.read); data.values_at(:one, :two, dynamic); data.fetch_values('three', 'four')"
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(%w[one two three four])
  end

  it "does not confuse a parser namespace with a different parse method" do
    source = <<-RUBY
      JSON.parse_query(request.body.read)[:fake]
      Custom.parse(request.body.read)[:custom]
      Rack::Utils.parse_query(request.body.read)[:form]
      JSON.parse!(request.body.read)[:json]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map { |p| {p.name, p.type} }.should eq([{"form", "form"}, {"json", "json"}])
  end

  it "identifies a servlet request whose method parameter has a default" do
    source = <<-RUBY
      class Api < WEBrick::HTTPServlet::AbstractServlet
        def do_GET(incoming = nil, response = nil)
          incoming.query.fetch(:page)
        end
      end
      RUBY
    handler = Noir::WebrickExtractor.servlet_methods(Noir::RubySourceIndex.parse(source).types.first).first
    Noir::WebrickExtractor.parameters(handler).map(&.name).should eq(["page"])
  end

  it "does not retain mutable body results or confuse request variable names" do
    source = "JSON.parse(request.body.read)[:one]; JSON.parse(req.body.read)[:two]"
    first = Noir::RubyBodyExtractor.extract(source)
    first.clear
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["one"])
    Noir::RubyBodyExtractor.extract(source, "req").map(&.name).should eq(["two"])
    Noir::ExtractionResultCache.clear_all
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(["one"])
  end
end

describe "Ruby followup method visibility" do
  it "honors quoted symbol and string visibility lists" do
    source = %(class Channel; def hidden; end; def also_hidden; end; private :"hidden", 'also_hidden'; end)
    type = Noir::RubySourceIndex.parse(source).types.first
    type.methods.select { |method| method.visibility == "public" }.should be_empty
  end

  it "restores public visibility from a decoded literal name" do
    source = %q(class Channel; def visible; end; private :visible; public "\x76isible"; end)
    Noir::RubySourceIndex.parse(source).types.first.methods.first.visibility.should eq("public")
  end
end
