require "../../spec_helper"
require "../../../src/miniparsers/c_http_support"

describe Noir::CHttpSupport do
  describe ".strip_disabled_blocks" do
    it "blanks #if 0 blocks while preserving line numbers and #else branches" do
      src = <<-C
        int a = 1;
        #if 0
        if (strcmp(url, "/disabled") == 0) {
        #ifdef NESTED
          if (strcmp(url, "/nested") == 0) {}
        #endif
        }
        #else
        if (strcmp(url, "/enabled") == 0) {}
        #endif
        int b = 2;
        C

      unit = Noir::CHttpSupport.unit(src)
      unit.source.includes?("/disabled").should be_false
      unit.source.includes?("/nested").should be_false
      unit.source.includes?("/enabled").should be_true
      unit.source.lines.size.should eq(src.lines.size)
      offset = unit.source.byte_index("/enabled").not_nil!
      Noir::CHttpSupport.line_of(unit, offset).should eq(9)
    end

    it "handles #if (0) and #if false and #elif 1" do
      src = <<-C
        #if (0)
        if (strcmp(url, "/paren_zero") == 0) {}
        #elif 1
        if (strcmp(url, "/elif_enabled") == 0) {}
        #endif
        #if false
        if (strcmp(url, "/false_block") == 0) {}
        #endif
        C

      unit = Noir::CHttpSupport.unit(src)
      unit.source.includes?("/paren_zero").should be_false
      unit.source.includes?("/false_block").should be_false
      unit.source.includes?("/elif_enabled").should be_true
    end
    it "masks inactive macro definitions and branches after a guaranteed elif" do
      src = <<-C
        #define PATH "/original"
        #if ( 0 )
        #define PATH "/inactive"
        #elif 1
        const char *active = "/active";
        #if 0
        const char *nested = "/nested";
        #endif
        #else
        #define PATH "/also-inactive"
        #endif
        #ifdef UNKNOWN
        const char *possible = "/possible";
        #elif 0
        const char *impossible = "/impossible";
        #endif
        C

      unit = Noir::CHttpSupport.unit(src)
      Noir::CHttpSupport.string_value("PATH", unit).should eq("/original")
      unit.source.should contain("/active")
      unit.source.should contain("/possible")
      unit.source.should_not contain("/nested")
      unit.source.should_not contain("/impossible")
      unit.source.bytesize.should eq(src.bytesize)
    end
  end

  describe ".each_code_match" do
    it "skips matches inside string and char literals but keeps real code matches" do
      src = <<-C
        const char *doc = "mg_match(hm->uri, mg_str(\\"/in_string\\"), NULL)";
        const char *raw = R"help("mg_match(hm->uri, mg_str("/in_raw_string"), NULL)")help";
        char c = '"';
        int n = 1'000'000;
        if (mg_match(hm->uri, mg_str("/real"), NULL)) {}
        C

      matches = [] of Int32
      Noir::CHttpSupport.each_code_match(src, /\bmg_match\s*\(/) do |m|
        matches << m.byte_begin(0)
      end

      matches.size.should eq(1)
      src.byte_slice(matches.first, 45).should contain("/real")
    end
  end

  describe ".route_path" do
    it "normalizes valid route patterns" do
      Noir::CHttpSupport.route_path("/api/items").should eq("/api/items")
      Noir::CHttpSupport.route_path("/files/#").should eq("/files/*")
      Noir::CHttpSupport.route_path("/res/**$").should eq("/res/*")
      Noir::CHttpSupport.route_path("/a%20foo/%2F").should eq("/a%20foo/%2F")
    end

    it "rejects non-route paths, traversal guards, whitespace, and printf formats" do
      Noir::CHttpSupport.route_path("**.php$").should be_nil
      Noir::CHttpSupport.route_path("").should be_nil
      Noir::CHttpSupport.route_path("/..").should be_nil
      Noir::CHttpSupport.route_path("/../").should be_nil
      Noir::CHttpSupport.route_path("/.").should be_nil
      Noir::CHttpSupport.route_path("//").should be_nil
      Noir::CHttpSupport.route_path("/foo bar").should be_nil
      Noir::CHttpSupport.route_path("/%s").should be_nil
      Noir::CHttpSupport.route_path("/items/%.*s").should be_nil
    end
  end

  describe ".string_value" do
    it "resolves mg_str variants, casts, std::string, macro aliases, and const char forms" do
      src = <<-C
        #define BASE "/api"
        #define ALIAS BASE
        char const *USERS = ALIAS "/users";
        const char ITEM[32] = "/item;active";
        C

      unit = Noir::CHttpSupport.unit(src.gsub("\n", "\r\n"))
      Noir::CHttpSupport.string_value(%(mg_str("/a")), unit).should eq("/a")
      Noir::CHttpSupport.string_value(%(mg_str_s("/b")), unit).should eq("/b")
      Noir::CHttpSupport.string_value(%(mg_str_n("/c", 2)), unit).should eq("/c")
      Noir::CHttpSupport.string_value(%(mg_str_n("/c,extra", 2)), unit).should eq("/c")
      Noir::CHttpSupport.string_value(%(mg_str_n("/c", length)), unit).should be_nil
      Noir::CHttpSupport.string_value(%(mg_mk_str("/d")), unit).should eq("/d")
      Noir::CHttpSupport.string_value(%(MG_STR("/e")), unit).should eq("/e")
      Noir::CHttpSupport.string_value(%(std::string("/f")), unit).should eq("/f")
      Noir::CHttpSupport.string_value(%((const char *)"/g"), unit).should eq("/g")
      Noir::CHttpSupport.string_value("USERS", unit).should eq("/api/users")
      Noir::CHttpSupport.string_value("ITEM", unit).should eq("/item;active")
    end
  end

  it "keeps shared headers and scopes helper calls to positive method guards" do
    unit = Noir::CHttpSupport.unit(<<-C)
      static int read_item(void *conn) { return mg_get_header(conn, "Read-Only"); }
      static int dispatch(void *conn) {
        mg_get_header(conn, "Common");
        if (strcmp(ri->request_method, "GET") == 0) {
          return read_item(conn);
        }
        if (0 == strcmp(ri->request_method, "POST")) {
          return mg_get_header(conn, "Write-Only");
        }
      }
      C
    body = Noir::CHttpSupport.body_of(unit, "dispatch")
    routes = Noir::CHttpSupport.handler_route(unit, "example.c", "/item", 1, body, true)
    by_verb = routes.to_h { |route| {route.method, route.params.map(&.name).sort!} }
    by_verb.should eq({"GET" => ["Common", "Read-Only"], "POST" => ["Common", "Write-Only"]})
  end

  describe ".methods_in" do
    it "extracts methods from C comparisons, MHD macros, and C++ equality" do
      Noir::CHttpSupport.methods_in(%(if (mg_match(hm->method, mg_str_s("PATCH"), NULL)))).should eq(["PATCH"])
      Noir::CHttpSupport.methods_in(%(if (method == "DELETE" || "PUT" == method))).should eq(["DELETE", "PUT"])
      Noir::CHttpSupport.methods_in(%(strcmp(method, MHD_HTTP_METHOD_HEAD))).should eq(["HEAD"])
    end
  end

  describe ".params_in" do
    it "extracts MHD defined param names, MHD_HTTP_HEADER_* macros, and post processor keys" do
      src = <<-C
        #define COOKIE_NAME "session_id"

        static enum MHD_Result iterate_post(void *cls, enum MHD_ValueKind kind,
                                            const char *key, const char *filename,
                                            const char *ct, const char *te,
                                            const char *data, uint64_t off, size_t size) {
          if (0 == strcmp(key, "username") || 0 == strcmp("email", key)) {
            return MHD_YES;
          }
          return MHD_YES;
        }

        static enum MHD_Result handler(struct MHD_Connection *conn) {
          const char *c = MHD_lookup_connection_value(conn, MHD_COOKIE_KIND, COOKIE_NAME);
          const char *h = MHD_lookup_connection_value(conn, MHD_HEADER_KIND, MHD_HTTP_HEADER_AUTHORIZATION);
          MHD_lookup_connection_value(conn, MHD_GET_ARGUMENT_KIND, "filter(x,y)");
          MHD_create_post_processor(conn, 512, iterate_post, NULL);
          return MHD_YES;
        }
        C

      unit = Noir::CHttpSupport.unit(src)
      body = Noir::CHttpSupport.body_of(unit, "handler").not_nil!
      params = Noir::CHttpSupport.params_in(body[0], unit)
      pairs = params.map { |p| {p.name, p.param_type} }

      pairs.should contain({"session_id", "cookie"})
      pairs.should contain({"Authorization", "header"})
      pairs.should contain({"filter(x,y)", "query"})
      pairs.should contain({"username", "form"})
      pairs.should contain({"email", "form"})
    end

    it "extracts 4-arg getParam, hyphenated mg_json_get, mg_http_get_header_var, and cJSON fields" do
      body = <<-C
        CivetServer::getParam(post_data, post_len, "token", val);
        mg_http_get_header_var(hdr, mg_str("realm"));
        mg_json_get_str(hm->body, "$.device-name");
        cJSON_GetObjectItemCaseSensitive(obj, "payload");
        C

      params = Noir::CHttpSupport.params_in(body)
      pairs = params.map { |p| {p.name, p.param_type} }

      pairs.should contain({"token", "query"})
      pairs.should contain({"realm", "header"})
      pairs.should contain({"device-name", "json"})
      pairs.should contain({"payload", "json"})
    end
  end

  describe ".compared_route" do
    it "skips ternary and assignment expressions that are not route branches" do
      src = <<-C
        static int f(struct mg_http_message *hm) {
          int flags = mg_strcmp(hm->uri, mg_str("/")) == 0 ? 1 : 0;
          return flags;
        }
        C

      unit = Noir::CHttpSupport.unit(src)
      match = unit.source.match!(/\bmg_strcmp\s*\(/)
      _, close = Noir::CHttpSupport.call_args(unit.source, match.byte_end(0) - 1).not_nil!
      endpoints = Noir::CHttpSupport.compared_route(unit, "http.c", "/", match.byte_begin(0), close, false)
      endpoints.should be_empty
    end
  end

  describe "linear scaling" do
    it "scales linearly with dispatcher size and callee count" do
      make_source = ->(n : Int32) do
        String.build do |io|
          n.times do |i|
            io << "static void helper_#{i}(struct mg_connection *c, struct mg_http_message *hm) {\n"
            io << "  char buf[32];\n"
            io << "  snprintf(buf, sizeof(buf), \"%d\", #{i});\n"
            io << "  mg_http_get_var(&hm->query, \"q#{i}\", buf, sizeof(buf));\n"
            io << "}\n"
          end
          io << "static void dispatch(struct mg_connection *c, struct mg_http_message *hm) {\n"
          n.times do |i|
            io << "  if (mg_match(hm->uri, mg_str(\"/r/#{i}\"), NULL)) { helper_#{i}(c, hm); }\n"
          end
          io << "}\n"
        end
      end

      small = make_source.call(80)
      large = make_source.call(320)

      run = ->(src : String) do
        unit = Noir::CHttpSupport.unit(src)
        Noir::CHttpSupport.each_code_match(unit.source, /\bmg_match\s*\(/) do |m|
          _, close = Noir::CHttpSupport.call_args(unit.source, m.byte_end(0) - 1).not_nil!
          Noir::CHttpSupport.compared_route(unit, "big.c", "/r", m.byte_begin(0), close, false)
        end
      end

      # Warm up once
      run.call(small)

      t_small = measure_without_gc { run.call(small) }
      t_large = measure_without_gc { run.call(large) }

      # 4x input should stay well below quadratic (16x); allow generous headroom for CI jitter.
      ratio = t_large.total_nanoseconds / Math.max(t_small.total_nanoseconds, 1.0)
      ratio.should be < 10.0
    end
  end
end

describe "C HTTP constant resolution" do
  it "masks only impossible branches even without an #if 0 trigger" do
    source = <<-C
      #if ((1U))
      live
      #elif FEATURE
      dead
      #else
      dead
      #endif
      #if FEATURE
      possible
      #elif !0x1
      dead
      #elif 0b10
      fallback
      #else
      dead
      #endif
      #if 1 && FEATURE
      maybe
      #else
      alternate
      #endif
      C
    source = source.gsub("\n", "\r\n")
    stripped = Noir::CHttpSupport.unit(source).source
    stripped.bytesize.should eq(source.bytesize)
    stripped.should_not contain("dead")
    %w[live possible fallback maybe alternate].each do |word|
      stripped.byte_index(word).should eq(source.byte_index(word))
    end
  end

  it "reads wrapped macros, casts and prefixed literals without accepting raw string definitions" do
    unit = Noir::CHttpSupport.unit(<<-CPP)
      #define ROOT (u8"/api")
      #define PATH (ROOT)
      auto docs = R"doc(
      #define ROOT "/fake"
      )doc";
      CPP
    Noir::CHttpSupport.string_value("PATH", unit).should eq("/api")
    Noir::CHttpSupport.string_value(%((char const *) "/cast"), unit).should eq("/cast")
    Noir::CHttpSupport.string_value(%(R"tag(/raw)tag"), unit).should eq("/raw")
    Noir::CHttpSupport.string_value(%(("/computed") + suffix), unit).should be_nil
  end
end
