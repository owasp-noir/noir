require "file_utils"
require "../../../../spec_helper"
require "../../../../../src/models/code_locator"
require "../../../../../src/analyzer/analyzers/asp/classic"

private def classic_endpoints(files : Hash(String, String)) : Array(Endpoint)
  temp_dir = File.tempname("noir_asp_method")
  Dir.mkdir_p(temp_dir)

  locator = CodeLocator.instance
  locator.clear_all
  files.each do |name, source|
    path = File.join(temp_dir, name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, source)
    locator.register_file(path, source)
  end

  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
  Analyzer::Asp::Classic.new(options).analyze
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(temp_dir) if temp_dir
end

describe "Classic ASP request method detection" do
  it "detects POST guarded by Request.ServerVariables.Item" do
    endpoints = classic_endpoints({"method.asp" => <<-ASP})
      <%
      If Request.ServerVariables.Item("REQUEST_METHOD") = "POST" Then
        Response.Write "posted"
      End If
      %>
      ASP

    endpoints.map(&.method).sort!.should eq(["GET", "POST"])
  end

  it "does not infer POST from request-method text in a VBScript string" do
    endpoints = classic_endpoints({"method.asp" => <<-ASP})
      <%
      Response.Write "Request.ServerVariables.Item(""REQUEST_METHOD"") = ""POST"""
      %>
      ASP

    endpoints.map(&.method).should eq(["GET"])
  end

  it "preserves quote characters in doubled-quote request and wrapper keys" do
    endpoints = classic_endpoints({"escaped.asp" => <<-ASP})
      <%
      display = Request.QueryString("display""name")
      wrapped = getRequest("wrapper""name")
      %>
      ASP

    get = endpoints.find! { |endpoint| endpoint.method == "GET" }
    get.params.map { |param| {param.name, param.param_type} }.should eq([
      {"display\"name", "query"},
      {"wrapper\"name", "query"},
    ])

    post = endpoints.find! { |endpoint| endpoint.method == "POST" }
    post.params.map { |param| {param.name, param.param_type} }.should eq([
      {"wrapper\"name", "form"},
      {"display\"name", "query"},
      {"wrapper\"name", "query"},
    ])
  end

  it "resolves literal request keys assigned to variables in source order" do
    endpoints = classic_endpoints({"variable-keys.asp" => <<-ASP})
      <%
      key = "first"
      first = Request.QueryString(key)
      direct = Request.QueryString("direct")
      key = "late"
      late = Request.QueryString(key)
      aliasKey = "aliased"
      copyKey = aliasKey
      aliased = Request.QueryString(copyKey)
      Const constKey = "constant"
      constant = Request.QueryString(constKey)
      quoteKey = "display""name"
      quoted = Request.QueryString(quoteKey)
      typedKey$ = "typed"
      typed = Request.QueryString(typedKey$)
      formKey = "token"
      token = Request.Form(formKey)
      wrapperKey = "wrapper"
      wrapped = getRequest(wrapperKey)
      dynamicKey = "not-a-route"
      dynamicKey = runtimeKey
      dynamic = Request.QueryString(dynamicKey)
      unknown = Request.QueryString(inputKey)
      %>
      ASP

    get = endpoints.find! { |endpoint| endpoint.method == "GET" }
    get.params.map(&.name).should eq(["first", "direct", "late", "aliased", "constant", "display\"name", "typed", "wrapper"])

    post = endpoints.find! { |endpoint| endpoint.method == "POST" }
    post.params.map { |param| {param.name, param.param_type} }.should eq([
      {"token", "form"},
      {"wrapper", "form"},
      {"first", "query"},
      {"direct", "query"},
      {"late", "query"},
      {"aliased", "query"},
      {"constant", "query"},
      {"display\"name", "query"},
      {"typed", "query"},
      {"wrapper", "query"},
    ])
  end

  it "keeps procedure-local request key assignments from leaking into page code" do
    endpoints = classic_endpoints({"scope.asp" => <<-ASP})
      <%
      key = "page"
      Sub Helper()
        key = "inside"
        value = Request.QueryString(key)
      End Sub
      pageValue = Request.QueryString(key)
      %>
      ASP

    get = endpoints.find! { |endpoint| endpoint.method == "GET" }
    get.params.map(&.name).should eq(["inside", "page"])
  end

  it "keeps query, form, cookie, server-variable and wrapper reads distinct" do
    endpoints = classic_endpoints({"collections.asp" => <<-ASP})
      <%
      query = Request.QueryString("q")
      body = Request.Form.Item("csrf")
      cookie = Request.Cookies("session")
      header = Request.ServerVariables("HTTP_X_FORWARDED_FOR")
      fallback = Request("fallback")
      wrapped = getRequest("wrapped")
      %>
      ASP

    get = endpoints.find! { |endpoint| endpoint.method == "GET" }
    get.params.map { |param| {param.name, param.param_type} }.should eq([
      {"q", "query"},
      {"fallback", "query"},
      {"wrapped", "query"},
      {"session", "cookie"},
      {"x-forwarded-for", "header"},
    ])

    post = endpoints.find! { |endpoint| endpoint.method == "POST" }
    post.params.map { |param| {param.name, param.param_type} }.should eq([
      {"csrf", "form"},
      {"fallback", "form"},
      {"wrapped", "form"},
      {"q", "query"},
      {"fallback", "query"},
      {"wrapped", "query"},
      {"session", "cookie"},
      {"x-forwarded-for", "header"},
    ])
  end

  it "keeps Unicode markup out of the server-code request scan" do
    endpoints = classic_endpoints({"unicode.asp" => <<-ASP})
      <p>café 🧪 Request.QueryString("ghost")</p>
      <%
      Response.Write "l'été"
      ' café Request.QueryString("commented")
      Rem café Request.QueryString("rem")
      : Rem café Request.QueryString("inline")
      value = Request.QueryString("real")
      %>
      ASP

    get = endpoints.find! { |endpoint| endpoint.method == "GET" }
    get.params.map(&.name).should eq(["real"])
  end

  it "resolves include targets without case sensitivity" do
    endpoints = classic_endpoints({
      "default.asp" => %(<!-- #InClUdE file="shared.asp" -->),
      "Shared.ASP"  => %(<% value = Request.QueryString("fragment") %>),
    })

    endpoints.map(&.url).sort!.should eq(["/", "/default.asp"])
  end

  it "requires an exact runat=server attribute and reads quoted greater-than values" do
    endpoints = classic_endpoints({
      "client-script.asp" => %(<script data-runat="server">Request.QueryString("ghost")</script>),
      "server-script.asp" => %(<p>café</p><script data-note="x > y" runat="server">value = Request.QueryString("real")</script>),
    })

    client = endpoints.find! { |endpoint| endpoint.url == "/client-script.asp" }
    client.params.should be_empty

    server = endpoints.find! { |endpoint| endpoint.url == "/server-script.asp" }
    server.params.map(&.name).should eq(["real"])
  end

  it "scans large pages close to linearly while preserving every request key" do
    scan = ->(count : Int32) do
      source = String.build do |io|
        io << "<p>café 🧪 Request.QueryString(\"ghost\")</p>\n<%\n"
        count.times { |index| io << "value#{index} = Request.QueryString(\"key#{index}\")\n" }
        io << "%>"
      end

      endpoints = [] of Endpoint
      elapsed = Time.measure { endpoints = classic_endpoints({"large.asp" => source}) }
      endpoints.first.params.size.should eq(count)
      elapsed
    end

    small = scan.call(500)
    large = scan.call(2_000)
    large.should be < (small * 8 + 500.milliseconds)
  end

  it "only treats an explicitly self-posting method=post form as POST" do
    endpoints = classic_endpoints({
      "default-method.asp"  => %(<form action=""></form>),
      "get-method.asp"      => %(<form method="GET" action=""></form>),
      "data-attributes.asp" => %(<form data-method="post" data-action=""></form>),
      "post-method.asp"     => %(<form method=POST action=""></form>),
      "other-target.asp"    => %(<form method="post" action="/handler.asp"></form>),
      "external-target.asp" => %(<form method="post" action="https://example.test/handler.asp"></form>),
      "query-action.asp"    => %(<form method="post" action="?continue=1"></form>),
      "commented-form.asp"  => %(<!-- <form method="post" action=""></form> -->),
      "quoted-handler.asp"  => %(<form method="post" action="/handler.asp?x=>y"></form>),
      "quoted-self.asp"     => %(<form method="post" action="/quoted-self.asp?x=>y"></form>),
    })

    endpoints.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!.should eq([
      "GET /commented-form.asp",
      "GET /data-attributes.asp",
      "GET /default-method.asp",
      "GET /external-target.asp",
      "GET /get-method.asp",
      "GET /other-target.asp",
      "GET /post-method.asp",
      "GET /query-action.asp",
      "GET /quoted-handler.asp",
      "GET /quoted-self.asp",
      "POST /post-method.asp",
      "POST /query-action.asp",
      "POST /quoted-self.asp",
    ])
  end
end
