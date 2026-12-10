require "../../spec_helper"
require "yaml"
require "../../../src/models/deliver"
require "../../../src/models/endpoint"

# Filling a path template is pure string work, so it gets direct coverage here
# rather than being inferred from whatever a capturing server happened to
# receive. `probe_url` is protected; this subclass is the only reason it can
# be called from a spec.
private class ProbeUrlProbe < Deliver
  def url_for(endpoint : Endpoint, request_method : String = "GET") : String?
    probe_url(endpoint, request_method)
  end
end

private def path_endpoint(url : String, *names : String) : Endpoint
  endpoint = Endpoint.new(url, "GET")
  names.each { |name| endpoint.params << Param.new(name, "", "path") }
  endpoint
end

describe "Deliver#probe_url" do
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(".")])
  probe = ProbeUrlProbe.new(options.merge({"url" => YAML::Any.new("http://h")}))

  it "scopes probe URLs independently of analyzer contributions" do
    scoped_options = options.dup
    scoped_options["url"] = YAML::Any.new("http://127.0.0.1:8000/base")
    scoped = ProbeUrlProbe.new(scoped_options)
    same_url = "http://127.0.0.1:8000/users"
    other_url = "http://127.0.0.1:8001/users"
    ai = Details.new
    ai.technology = "ai"
    scoped.url_for(Endpoint.new(other_url, "GET", details: ai)).should be_nil
    scoped.url_for(Endpoint.new(same_url, "GET", details: ai)).should eq(same_url)

    ai.technology = nil
    ai.origins = [Origin.new("ai", "implementation")]
    scoped.url_for(Endpoint.new(other_url, "GET", details: ai)).should be_nil
    ai.technologies = ["ai", "oas3"]
    scoped.url_for(Endpoint.new(other_url, "GET", details: ai)).should be_nil
    ai.technologies = ["ai"]
    ai.origins = [Origin.new("ai", "implementation"), Origin.new("oas3", "declaration")]
    scoped.url_for(Endpoint.new(other_url, "GET", details: ai)).should be_nil
  end

  it "requires a valid configured origin for any HTTP probe" do
    scoped_options = options.dup
    scoped_options["url"] = YAML::Any.new("http://127.0.0.1:8000")
    scoped = ProbeUrlProbe.new(scoped_options)
    scoped.url_for(Endpoint.new("http://127.0.0.1:8000/users", "GET")).should eq("http://127.0.0.1:8000/users")
    scoped.url_for(Endpoint.new("http://127.0.0.1:8001/users", "GET")).should be_nil
    scoped.url_for(Endpoint.new("https://127.0.0.1:8000/users", "GET")).should be_nil
    scoped.url_for(Endpoint.new("http://user@127.0.0.1:8000/users", "GET")).should be_nil
    ProbeUrlProbe.new(options).url_for(Endpoint.new("http://127.0.0.1:8000/users", "GET")).should be_nil
  end

  it "accepts matching origins with an explicit default port and mixed case" do
    scoped = ProbeUrlProbe.new(options.merge({"url" => YAML::Any.new("http://Example.test:80/base")}))
    scoped.url_for(Endpoint.new("HTTP://EXAMPLE.TEST/a", "GET")).should eq("http://example.test/a")
  end

  it "builds the request using the configured IPv6 origin" do
    scoped = ProbeUrlProbe.new(options.merge({"url" => YAML::Any.new("http://[::1]:8080/base")}))
    scoped.url_for(Endpoint.new("http://[::1]:8080/a", "GET")).should eq("http://[::1]:8080/a")
  end

  it "treats camelCase numeric names (userId, orderNumber, pageIndex) as numbers" do
    endpoint = path_endpoint("http://h/u/{userId}/{orderNumber}/{pageIndex}/{userName}", "userId", "orderNumber", "pageIndex", "userName")
    probe.url_for(endpoint).should eq("http://h/u/1/1/1/noir")
  end

  describe "the Express-style :name form" do
    it "fills a lone :name" do
      probe.url_for(path_endpoint("http://h/users/:id", "id")).should eq("http://h/users/1")
    end

    # The bug: `:name` has no closing delimiter, so `:id` matched the head of
    # `:idx`. Params are visited in declaration order, so the shorter name won
    # and the probe went to `/u/1/1x` — a path the app does not route.
    it "does not let a shorter param name eat a longer one that starts with it" do
      endpoint = path_endpoint("http://h/u/:id/:idx", "id", "idx")
      probe.url_for(endpoint).should eq("http://h/u/1/1")
    end

    it "fills the same pair correctly with the names declared the other way round" do
      endpoint = path_endpoint("http://h/u/:idx/:id", "idx", "id")
      probe.url_for(endpoint).should eq("http://h/u/1/1")
    end

    # The trailing boundary has to admit the suffixes the no-boundary version
    # existed to support, so it stops at the first character that cannot be
    # part of a name rather than requiring `/` or end-of-string.
    it "still fills Play-style /:lang.json" do
      probe.url_for(path_endpoint("http://h/:lang.json", "lang")).should eq("http://h/noir.json")
    end

    it "still fills a :name followed by a - suffix" do
      probe.url_for(path_endpoint("http://h/posts/:id-preview", "id")).should eq("http://h/posts/1-preview")
    end

    it "leaves a longer name alone when only the shorter one is declared" do
      # Only `:id` is a real param here, so `:idx` is not a placeholder this
      # endpoint knows about and must survive untouched.
      probe.url_for(path_endpoint("http://h/u/:id/:idx", "id")).should eq("http://h/u/1/:idx")
    end

    it "treats a name containing regex metacharacters literally" do
      # `Regex.escape` is what keeps `.` from matching any character; the
      # trailing lookahead must not undo that.
      probe.url_for(path_endpoint("http://h/f/:a.b/x", "a.b")).should eq("http://h/f/noir/x")
      probe.url_for(path_endpoint("http://h/f/:a+b", "a+b")).should eq("http://h/f/noir")
    end

    it "fills params joined by - or . in one segment" do
      probe.url_for(path_endpoint("http://h/flights/:from-:to", "from", "to")).should eq("http://h/flights/noir-noir")
      probe.url_for(path_endpoint("http://h/plantae/:genus.:species", "genus", "species")).should eq("http://h/plantae/noir.noir")
    end

    it "keeps the port colon and mid-segment text out of it" do
      scoped = ProbeUrlProbe.new(options.merge({"url" => YAML::Any.new("http://host:8080")}))
      endpoint = path_endpoint("http://host:8080/profiles/celeb_:USERNAME", "USERNAME")
      scoped.url_for(endpoint).should eq("http://host:8080/profiles/celeb_:USERNAME")
    end
  end

  describe "the delimited forms" do
    it "fills {name} and <name> without prefix collisions" do
      braces = path_endpoint("http://h/u/{id}/{idx}", "id", "idx")
      probe.url_for(braces).should eq("http://h/u/1/1")

      angles = path_endpoint("http://h/u/<id>/<idx>", "id", "idx")
      probe.url_for(angles).should eq("http://h/u/1/1")
    end

    # The bug: only the bare `{name}` / `<name>` spellings were filled, so
    # every framework that types or constrains the placeholder was probed as
    # a literal template. NetBox alone reports 165 such routes.
    it "fills a Django/Flask converter placeholder" do
      probe.url_for(path_endpoint("http://h/dcim/devices/<int:pk>/", "pk"))
        .should eq("http://h/dcim/devices/1/")
      probe.url_for(path_endpoint("http://h/media/<path:path>", "path"))
        .should eq("http://h/media/noir")
    end

    it "fills two converter placeholders sharing one segment" do
      endpoint = path_endpoint("http://h/extras/scripts/<str:module>.<str:name>/", "module", "name")
      probe.url_for(endpoint).should eq("http://h/extras/scripts/noir.noir/")
    end

    # The constraint carries its own braces, so the closing delimiter cannot
    # be found by scanning to the first `}`.
    it "fills a chi/gorilla regex-constrained placeholder" do
      endpoint = path_endpoint("http://h/{user}/repo/commit/{sha:[a-f0-9]{7,64}}", "user", "sha")
      probe.url_for(endpoint).should eq("http://h/noir/repo/commit/noir")
    end

    it "fills a FastAPI typed placeholder" do
      probe.url_for(path_endpoint("http://h/files/{file_path:path}", "file_path"))
        .should eq("http://h/files/noir")
    end

    it "fills tail-card and catch-all decorations" do
      probe.url_for(path_endpoint("http://h/static/{segments...}", "segments"))
        .should eq("http://h/static/noir")
      probe.url_for(path_endpoint("http://h/blob/{*slug}", "slug"))
        .should eq("http://h/blob/noir")
      probe.url_for(path_endpoint("http://h/blob/{slug*}", "slug"))
        .should eq("http://h/blob/noir")
    end

    it "leaves a typed placeholder naming an undeclared param alone" do
      # Only `pk` is a real param, so the neighbouring converter is not a
      # placeholder this endpoint knows about and must survive untouched.
      endpoint = path_endpoint("http://h/a/<int:pk>/<slug:other>/", "pk")
      probe.url_for(endpoint).should eq("http://h/a/1/<slug:other>/")
    end

    it "leaves an unbalanced brace alone" do
      probe.url_for(path_endpoint("http://h/u/{id", "id")).should eq("http://h/u/{id")
    end
  end

  it "leaves the template alone for destructive verbs" do
    endpoint = path_endpoint("http://h/u/:id/:idx", "id", "idx")
    probe.url_for(endpoint, "DELETE").should eq("http://h/u/:id/:idx")
  end

  it "does not touch a param --set-pvalue-path already resolved" do
    endpoint = Endpoint.new("http://h/u/42/:idx", "GET")
    endpoint.params << Param.new("id", "42", "path")
    endpoint.params << Param.new("idx", "", "path")

    probe.url_for(endpoint).should eq("http://h/u/42/1")
  end

  # A fragment never goes on the wire, and a raw space splits the request
  # line. GraphQL operations are reported as `/graphql#Query.user`.
  describe "the wire form" do
    it "cuts a display-only fragment for every verb" do
      probe.url_for(Endpoint.new("http://h/graphql#Query.user", "POST"), "POST").should eq("http://h/graphql")
      probe.url_for(path_endpoint("http://h/u/:id#Query.user", "id")).should eq("http://h/u/1")
    end

    it "percent-encodes whitespace and control bytes" do
      probe.url_for(Endpoint.new("http://h/sp ace\r\nX: y", "GET")).should eq("http://h/sp%20ace%0D%0AX:%20y")
    end

    it "leaves an already-clean URL untouched" do
      probe.url_for(Endpoint.new("http://h/a?b=c", "GET")).should eq("http://h/a?b=c")
    end
  end
end
