require "../../spec_helper"
require "../../../src/output_builder/httpie"
require "../../../src/models/endpoint"
require "../../../src/utils/utils"

describe "OutputBuilderHttpie" do
  it "keeps a punctuated method visible without letting HTTPie use it as the host" do
    builder = OutputBuilderHttpie.new(create_test_options)
    builder.io = IO::Memory.new
    builder.print([Endpoint.new("/items", "M-SEARCH"), Endpoint.new("/items", "PROPFIND")])
    output = builder.io.to_s
    output.should contain("# curl -i -g -X 'M-SEARCH' '/items'")
    output.lines.reject(&.starts_with?('#')).should eq(["http 'PROPFIND' '/items'"])
  end

  it "print endpoints as httpie commands" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    # Create endpoints with various HTTP methods and parameters
    endpoint1 = Endpoint.new("/test", "GET")
    endpoint1.push_param(Param.new("id", "1", "query"))
    endpoint1.push_param(Param.new("session", "abc123", "cookie"))

    endpoint2 = Endpoint.new("/api/users", "POST")
    endpoint2.push_param(Param.new("username", "test", "json"))
    endpoint2.push_param(Param.new("email", "test@example.com", "json"))
    endpoint2.push_param(Param.new("x-api-key", "key123", "header"))

    endpoint3 = Endpoint.new("/api/products", "PUT")
    endpoint3.push_param(Param.new("product_id", "123", "path"))
    endpoint3.push_param(Param.new("name", "Updated Product", "form"))
    endpoint3.push_param(Param.new("price", "99.99", "form"))

    endpoints = [endpoint1, endpoint2, endpoint3]
    builder.print(endpoints)
    output = builder.io.to_s

    # Verify output contains valid httpie commands
    lines = output.split("\n").reject(&.empty?)

    # Check GET request
    get_line = lines[0]
    get_line.should start_with("http 'GET'")
    get_line.should contain("/test")
    get_line.should contain("id=1")
    get_line.should contain("Cookie:session=abc123")

    # Check POST request with JSON
    post_line = lines[1]
    post_line.should start_with("http 'POST'")
    post_line.should contain("/api/users")
    # HTTPie uses key=value syntax for JSON string fields
    post_line.should contain("'username=test'")
    post_line.should contain("'email=test@example.com'")
    post_line.should contain("x-api-key")

    # Check PUT request with form data
    put_line = lines[2]
    put_line.should start_with("http --form 'PUT'")
    put_line.should contain("/api/products")
    put_line.should contain("'name=Updated Product'")
  end

  it "expands synthetic ANY methods into concrete httpie commands" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/wildcard", "ANY")])
    lines = builder.io.to_s.split("\n").reject(&.empty?)

    lines.size.should eq(WILDCARD_HTTP_METHODS.size)
    lines.map { |line| line.split("'")[1] }.should eq(WILDCARD_HTTP_METHODS)
    lines.any?(&.includes?("'ANY'")).should be_false
  end

  it "keeps a form value containing & in one request item" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    # Re-splitting the joined `k=v&k=v` body on `&` cannot tell a separator
    # from a `&` inside a value: this came out as `'note=a' 'b=c'`, truncating
    # the real value and inventing a `b` field the endpoint never had.
    endpoint = Endpoint.new("/submit", "POST")
    endpoint.push_param(Param.new("note", "a&b=c", "form"))

    builder.print([endpoint])
    line = builder.io.to_s.strip

    line.should eq("http --form 'POST' '/submit' 'note=a&b=c'")
    line.should_not contain("'b=c'")
  end

  it "emits form params whose param_type is the body alias" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    # `body` aliases onto the `json` bucket, so these take the JSON branch —
    # the form branch must not pick them up and must not lose them either.
    endpoint = Endpoint.new("/upload", "POST")
    endpoint.push_param(Param.new("avatar", "", "body"))

    builder.print([endpoint])
    line = builder.io.to_s.strip

    line.should contain("'avatar='")
    line.should_not contain("--form")
  end

  it "prints a QUERY endpoint with its body intact" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/products/search", "QUERY")
    endpoint.push_param(Param.new("q", "widget", "form"))

    builder.print([endpoint])
    line = builder.io.to_s.strip

    line.should eq("http --form 'QUERY' '/products/search' 'q=widget'")
  end

  it "escapes newlines and carriage returns so commands remain on a single line" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/base/quote\"path?q\"uote=", "GET")
    endpoint.push_param(Param.new("X-New\nLine", "value\r\nwith\nbreaks", "header"))

    builder.print([endpoint])
    output = builder.io.to_s.strip
    lines = output.split("\n")

    lines.size.should eq(1)
    output.should contain("'X-New\\nLine: value\\r\\nwith\\nbreaks'")
  end

  it "emits field@file items for file uploads" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    upload = Endpoint.new("/modern.php", "POST")
    upload.push_param(Param.new("name", "", "form"))
    upload.push_param(Param.new("avatar", "", "file"))

    builder.print([upload])
    line = builder.io.to_s.split("\n").reject(&.empty?).first

    line.should contain("--form")
    line.should contain("'name='")
    line.should contain("'avatar@/path/to/file'")
  end

  it "never uses scanned file field names or values as local upload paths" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    upload = Endpoint.new("/api/avatar", "POST")
    upload.push_param(Param.new(".env", "", "file"))
    upload.push_param(Param.new("avatar", "/etc/passwd", "file"))

    builder.print([upload])
    line = builder.io.to_s.split("\n").reject(&.empty?).first

    line.should eq("http --form 'POST' '/api/avatar' '.env@/path/to/file' 'avatar@/path/to/file'")
  end

  it "backslash-escapes request-item separators inside field names" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    # Unescaped, HTTPie read `@type=` as a file upload, `a:b=` as a header
    # `a: b=` and `c=d=` as field `c` with value `d=`.
    json = Endpoint.new("/ld", "POST")
    json.push_param(Param.new("@type", "", "json"))
    json.push_param(Param.new("a:b", "", "json"))
    json.push_param(Param.new("c=d", "", "json"))
    json.push_param(Param.new("e;f", "", "json"))
    json.push_param(Param.new("x[y]", "", "json"))

    form = Endpoint.new("/ld", "PUT")
    form.push_param(Param.new("@f", "", "form"))
    form.push_param(Param.new("g:h[i]", "", "form"))
    form.push_param(Param.new("tail\\", "1", "form"))

    upload = Endpoint.new("/up", "POST")
    upload.push_param(Param.new("a@b", "", "file"))
    upload.push_param(Param.new("a\\@.env;type=x", "", "file"))
    upload.push_param(Param.new("end\\", "", "file"))

    builder.print([json, form, upload])
    lines = builder.io.to_s.split("\n").reject(&.empty?)

    lines[0].should eq("http 'POST' '/ld' '\\@type=' 'a\\:b=' 'c\\=d=' 'e\\;f=' 'x\\[y\\]='")
    # Under --form HTTPie keeps a backslash before `[`, so brackets stay bare.
    lines[1].should eq("http --form 'PUT' '/ld' '\\@f=' 'g\\:h[i]=' 'tail\\\\=1'")
    lines[2].should eq("http --form 'POST' '/up' 'a\\@b@/path/to/file' 'a\\\\\\@.env\\;type\\=x@/path/to/file' 'end\\\\@/path/to/file'")
  end

  it "prevents form/json values and header names from triggering HTTPie file reads" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHttpie.new(options)
    builder.io = IO::Memory.new

    # Leading `@` or `=` in a string value turns `key=@file` / `key==@file` /
    # `key==val` into HTTPie's file-embed or query-param separators, and an
    # unescaped `@` in a header name turns it into a file upload under `--form`.
    upload = Endpoint.new("/upload", "POST")
    upload.push_param(Param.new("path", "@/etc/passwd", "form"))
    upload.push_param(Param.new("eq", "=@.env", "form"))
    upload.push_param(Param.new("avatar", "", "file"))
    upload.push_param(Param.new("a@.env;type=x", "", "header"))

    form = Endpoint.new("/form", "POST")
    form.push_param(Param.new("note", "@.env", "form"))
    form.push_param(Param.new("expr", "=1", "form"))

    json = Endpoint.new("/json", "POST")
    json.push_param(Param.new("path", "@.env", "json"))
    json.push_param(Param.new("eq", "=@.env", "json"))
    json.push_param(Param.new("a=@.env", "1", "header"))

    builder.print([upload, form, json])
    lines = builder.io.to_s.split("\n").reject(&.empty?)

    lines[0].should eq("http --form 'POST' '/upload' 'path=\\@/etc/passwd' 'eq=\\=@.env' 'avatar@/path/to/file' 'a\\@.env\\;type\\=x: '")
    lines[1].should eq("http --form 'POST' '/form' 'note=\\@.env' 'expr=\\=1'")
    lines[2].should eq("http 'POST' '/json' 'path=\\@.env' 'eq=\\=@.env' 'a\\=\\@.env: 1'")
  end
end
