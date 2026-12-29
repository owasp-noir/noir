require "../../../../spec_helper"
require "../../../../../src/analyzer/analyzers/c/civetweb"
require "../../../../../src/analyzer/analyzers/c/libmicrohttpd"
require "../../../../../src/analyzer/analyzers/c/mongoose"

private def run_c_analyzer(klass, files : Hash(String, String)) : Array(Endpoint)
  locator = CodeLocator.instance
  locator.clear_all
  base = "/virtual/c_app"
  locator.scan_base_paths = [base]
  files.each do |rel, content|
    locator.register_file("#{base}/#{rel}", content)
  end
  locator.build_extension_index

  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(base)])
  klass.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe "C analyzers FP/FN accuracy" do
  describe Analyzer::C::Civetweb do
    it "detects addHandler in files that do not mention CivetServer and resolves smart-pointer handlers" do
      src = <<-CPP
        #include "my_server.h"

        class MetricsHandler : public MyBaseHandler {
        public:
          bool handleGet(void *s, struct mg_connection *conn) {
            std::string val;
            getParam(data, len, "format", val);
            return true;
          }
          bool handlePost(void *s, struct mg_connection *conn) {
            cJSON_GetObjectItemCaseSensitive(root, "metric");
            return true;
          }
        };

        void register_routes(MyServer *srv) {
          std::unique_ptr<MetricsHandler> handler;
          srv->addHandler("/metrics", handler.get());
          const char *doc = "srv->addHandler(\\"/in_string\\", handler.get())";
        #if 0
          srv->addHandler("/disabled", handler.get());
        #endif
        }
        CPP

      endpoints = run_c_analyzer(Analyzer::C::Civetweb, {"routes.cpp" => src})
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/metrics"}, {"POST", "/metrics"}])
      params = endpoints.first.params.map { |p| {p.name, p.param_type} }
      params.should contain({"format", "query"})
      params.should contain({"metric", "json"})
    end
  end

  describe Analyzer::C::Mongoose do
    it "extracts mg_strncmp and strncmp(hm->uri.buf, ...) routes and skips ternary/string/#if 0 FPs" do
      src = <<-C
        #include "mongoose.h"

        static void fn(struct mg_connection *c, int ev, void *ev_data) {
          struct mg_http_message *hm = (struct mg_http_message *) ev_data;
          int flags = mg_strcmp(hm->uri, mg_str("/")) == 0 ? 1 : 0;
          const char *msg = "mg_match(hm->uri, mg_str(\\"/in_string\\"), NULL)";
        #if 0
          if (mg_match(hm->uri, mg_str("/disabled"), NULL)) {}
        #endif
          if (mg_strncmp(hm->uri, mg_str_s("/v1/"), 4) == 0) {
            mg_json_get_str(hm->body, "$.device-id");
          } else if (strncmp(hm->uri.buf, "/v2/", 4) == 0) {
            mg_http_get_header_var(hdr, mg_str("realm"));
          } else if (strcmp(hm->uri.buf, "/..") == 0) {
            return;
          }
        }
        C

      endpoints = run_c_analyzer(Analyzer::C::Mongoose, {"main.c" => src})
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/v1/*"}, {"GET", "/v2/*"}])
      endpoints[0].params.map { |p| {p.name, p.param_type} }.should eq([{"device-id", "json"}])
      endpoints[1].params.map { |p| {p.name, p.param_type} }.should eq([{"realm", "header"}])
    end
  end

  describe Analyzer::C::Libmicrohttpd do
    it "extracts memcmp prefix routes, post processor form keys, and skips #if 0 and traversal FPs" do
      src = <<-C
        #include <microhttpd.h>
        #define AREA_URL "/admin/"
        #define SID_COOKIE "sid"

        static enum MHD_Result iterate_post(void *cls, enum MHD_ValueKind kind,
                                            const char *key, const char *fn,
                                            const char *ct, const char *te,
                                            const char *data, uint64_t off, size_t size) {
          if (0 == strcmp(key, "title")) return MHD_YES;
          return MHD_YES;
        }

        static enum MHD_Result ahc(void *cls, struct MHD_Connection *conn,
                                   const char *url, const char *method,
                                   const char *ver, const char *up,
                                   size_t *ups, void **req_cls) {
        #if 0
          if (0 == strcmp(url, "/disabled")) return MHD_YES;
        #endif
          if (0 == strcmp(url, "/..")) return MHD_NO;
          if (0 == memcmp(url, AREA_URL, 7) && 0 == strcmp(method, MHD_HTTP_METHOD_POST)) {
            MHD_lookup_connection_value(conn, MHD_COOKIE_KIND, SID_COOKIE);
            MHD_lookup_connection_value(conn, MHD_HEADER_KIND, MHD_HTTP_HEADER_X_API_KEY);
            MHD_create_post_processor(conn, 512, iterate_post, NULL);
            return MHD_YES;
          }
          return MHD_NO;
        }
        C

      endpoints = run_c_analyzer(Analyzer::C::Libmicrohttpd, {"server.c" => src})
      endpoints.map { |e| {e.method, e.url} }.should eq([{"POST", "/admin/*"}])
      params = endpoints.first.params.map { |p| {p.name, p.param_type} }
      params.should contain({"sid", "cookie"})
      params.should contain({"X-Api-Key", "header"})
      params.should contain({"title", "form"})
    end
  end
end

describe "C embedded HTTP route extraction" do
  it "ignores removals and resolves C++ handlers outside string literals" do
    source = <<-CPP
      auto doc = R"(class Save { bool handleDelete(); }; Save item;)";
      class Save { bool handlePost() { log("handlePut()"); return true; } };
      class Load { bool handleGet(); };
      void mount() {
        auto item = std::make_unique<Save>();
        server.addHandler("/save", item.get());
        server.addHandler("/new", Save{});
        auto *ptr = new Save();
        server.addHandler("/ptr", ptr);
        mg_set_request_handler(ctx, "/gone", NULL, 0);
        mg_set_websocket_handler(ctx, "/gone-ws", NULL, NULL, NULL, NULL, NULL);
        mg_set_websocket_handler(ctx, "/live", NULL, NULL, data, NULL, NULL);
      }
      void other() {
        Load item;
        server.addHandler("/load", item);
      }
      CPP

    routes = run_c_analyzer(Analyzer::C::Civetweb, {"app.cpp" => source})
    routes.map { |e| {e.method, e.url} }.should eq([
      {"POST", "/save"}, {"POST", "/new"}, {"POST", "/ptr"}, {"GET", "/live"}, {"GET", "/load"},
    ])
    routes[3].protocol.should eq("ws")
  end

  it "uses compared bytes and ignores capture slots, zero lengths and partial UTF-8" do
    source = <<-C
      void dispatch(struct mg_http_message *hm) {
        if (!strncmp(hm->uri.buf, "/api/item", 5U)) {}
        if (!memcmp("/exact", hm->uri.ptr, 7)) {}
        if (!memcmp(hm->uri.ptr, "/empty", 0)) {}
        if (!strncmp(hm->uri.buf, "/한", 2)) {}
        if (mg_match(topic, mg_str("/fake"), uri)) {}
        if (!mg_strncasecmp(hm->uri, mg_str("/docs"), 5)) {}
        if (mg_http_match_uri(hm, "/submit") && !strcmp(hm->method.buf, "POST")) {}
        if (mg_http_match_uri(hm, "/status") && !strcmp(paymentmethod, "POST")) {}
      }
      C

    routes = run_c_analyzer(Analyzer::C::Mongoose, {"main.c" => source})
    routes.map { |e| {e.method, e.url} }.should eq([
      {"GET", "/api/*"}, {"GET", "/exact"}, {"GET", "/docs*"}, {"POST", "/submit"}, {"GET", "/status"},
    ])
  end

  it "supports reversed libmicrohttpd comparisons and retains unknown prefix lengths" do
    source = <<-C
      int serve(struct MHD_Connection *conn, char *url) {
        if (!strncasecmp("/docs/ref", url, 6)) {}
        if (!strncmp(url, "/exact", 7)) {}
        if (!memcmp(url, "/assets/", n)) {}
      }
      C
    routes = run_c_analyzer(Analyzer::C::Libmicrohttpd, {"app.c" => source})
    routes.map(&.url).should eq(["/docs/*", "/exact", "/assets/*"])
  end
end
