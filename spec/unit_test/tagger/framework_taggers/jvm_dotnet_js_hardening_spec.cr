require "../../../spec_helper"
require "../../../../src/models/endpoint"
require "../../../../src/models/framework_tagger"
require "../../../../src/tagger/framework_taggers/java/spring_security"
require "../../../../src/tagger/framework_taggers/java/micronaut_auth"
require "../../../../src/tagger/framework_taggers/java/quarkus_auth"
require "../../../../src/tagger/framework_taggers/java/java_misc_auth"
require "../../../../src/tagger/framework_taggers/csharp/aspnet_auth"
require "../../../../src/tagger/framework_taggers/csharp/fastendpoints_auth"
require "../../../../src/tagger/framework_taggers/javascript/hono_auth"
require "../../../../src/tagger/framework_taggers/javascript/js_misc_auth"
require "../../../../src/tagger/framework_taggers/javascript/nestjs_auth"

private def fw_hardening_options(base : String) : Hash(String, YAML::Any)
  opts = create_test_options
  opts["base"] = YAML::Any.new([YAML::Any.new(base)])
  opts
end

private def with_temp_fw_project(files : Hash(String, String), &)
  dir = File.tempname("noir_fw_hardening")
  Dir.mkdir_p(dir)
  begin
    paths = {} of String => String
    files.each do |rel, content|
      full = File.join(dir, rel)
      Dir.mkdir_p(File.dirname(full))
      File.write(full, content)
      paths[rel] = full
    end
    yield dir, paths
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def make_details(path : String, line : Int32, tech : String) : Details
  d = Details.new(PathInfo.new(path, line))
  d.technology = tech
  d
end

describe "Framework taggers JVM / .NET / JS hardening" do
  it "handles multi-line class annotations and @CrossOrigin below @GetMapping in SpringSecurityTagger" do
    files = {
      "src/main/java/Ctrl.java" => <<-JAVA,
        @Validated
        @RequestMapping(
          value = "/api"
        )
        public class Ctrl {
          @GetMapping("/open")
          @CrossOrigin(origins = "*")
          public String open(@ValidEmail String email) { return email; }
        }
        JAVA
      "src/main/java/CorsCfg.java" => <<-JAVA,
        public class CorsCfg {
          void addCorsMappings(CorsRegistry registry) {
            // registry.addMapping("/**").allowedOrigins("*");
          }
        }
        JAVA
    }
    with_temp_fw_project(files) do |dir, paths|
      ep = Endpoint.new("/api/open", "GET", [Param.new("email", "", "query")],
        make_details(paths["src/main/java/Ctrl.java"], 6, "java_spring"))
      tagger = SpringSecurityTagger.new(fw_hardening_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "cors" && t.description.includes?("@CrossOrigin") }.should be_true
      ep.tags.any? { |t| t.name == "input-validation" && t.description.includes?("Controller annotated @Validated") }.should be_true
    end
  end

  it "detects same-line @Secured and multi-line class annotations in MicronautAuthTagger" do
    files = {
      "src/main/java/Ctrl.java" => <<-JAVA,
        @Secured("ROLE_ADMIN")
        @Controller(
          value = "/admin"
        )
        public class Ctrl {
          @Get("/a") public String a() { return "a"; }
          @Secured("IS_ANONYMOUS") @Get("/pub") public String pub() { return "p"; }
        }
        JAVA
    }
    with_temp_fw_project(files) do |dir, paths|
      ep_a = Endpoint.new("/admin/a", "GET", [] of Param, make_details(paths["src/main/java/Ctrl.java"], 6, "java_micronaut"))
      ep_pub = Endpoint.new("/admin/pub", "GET", [] of Param, make_details(paths["src/main/java/Ctrl.java"], 7, "java_micronaut"))
      tagger = MicronautAuthTagger.new(fw_hardening_options(dir))
      tagger.perform([ep_a, ep_pub])

      ep_a.tags.any? { |t| t.name == "auth" }.should be_true
      ep_pub.tags.any? { |t| t.name == "anonymous" }.should be_true
    end
  end

  it "skips disabled permission rules in QuarkusAuthTagger#permission_policy" do
    files = {
      "src/main/resources/application.properties" => <<-PROPS,
        quarkus.http.auth.permission.off.paths=/public/*
        quarkus.http.auth.permission.off.policy=authenticated
        quarkus.http.auth.permission.off.enabled=false
        PROPS
      "src/main/java/Res.java" => <<-JAVA,
        public class Res {
          @GET
          @Path("/public/ping")
          public String ping() { return "pong"; }
        }
        JAVA
    }
    with_temp_fw_project(files) do |dir, paths|
      ep = Endpoint.new("/public/ping", "GET", [] of Param, make_details(paths["src/main/java/Res.java"], 3, "java_quarkus"))
      tagger = QuarkusAuthTagger.new(fw_hardening_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "auth" }.should be_false
    end
  end

  it "lets Minimal API fluent .AllowAnonymous() override inline [Authorize] in AspnetAuthTagger" do
    files = {
      "Program.cs" => <<-CS,
        var app = builder.Build();
        app.MapGet("/health", [Authorize] () => "ok").AllowAnonymous();
        CS
    }
    with_temp_fw_project(files) do |dir, paths|
      ep = Endpoint.new("/health", "GET", [] of Param, make_details(paths["Program.cs"], 2, "cs_aspnet_core_mvc"))
      tagger = AspnetAuthTagger.new(fw_hardening_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "auth" }.should be_false
    end
  end

  it "scopes FastEndpointsAuthTagger per class and supports attribute-only endpoints" do
    files = {
      "Endpoints.cs" => <<-CS,
        public class PublicEp : EndpointWithoutRequest
        {
            public override void Configure() { Get("/pub"); AllowAnonymous(); }
        }

        public class SecretEp : EndpointWithoutRequest
        {
            public override void Configure() { Get("/secret"); Roles("Admin"); }
        }

        [HttpGet("/attr")]
        public class AttrEp : EndpointWithoutRequest {}
        CS
    }
    with_temp_fw_project(files) do |dir, paths|
      ep_pub = Endpoint.new("/pub", "GET", [] of Param, make_details(paths["Endpoints.cs"], 3, "cs_fastendpoints"))
      ep_secret = Endpoint.new("/secret", "GET", [] of Param, make_details(paths["Endpoints.cs"], 8, "cs_fastendpoints"))
      ep_attr = Endpoint.new("/attr", "GET", [] of Param, make_details(paths["Endpoints.cs"], 11, "cs_fastendpoints"))
      tagger = FastEndpointsAuthTagger.new(fw_hardening_options(dir))
      tagger.perform([ep_pub, ep_secret, ep_attr])

      ep_pub.tags.any? { |t| t.name == "auth" }.should be_false
      ep_secret.tags.any? { |t| t.name == "auth" }.should be_true
      ep_attr.tags.any? { |t| t.name == "auth" }.should be_true
    end
  end

  it "scopes literal Hono .use() paths, including those containing dollar signs" do
    files = {
      "src/app.ts" => <<-TS,
        import { Hono } from 'hono';
        const app = new Hono();
        app.use(`/admin/*`, bearerAuth({ token: 'x' }));
        app.use('/odata/$metadata', bearerAuth({ token: 'x' }));
        app.use(`/status/$details`, bearerAuth({ token: 'x' }));
        app.use(`/region/${region}`, bearerAuth({ token: 'x' }));
        // app.use(jwt({ secret: 'y' }));
        app.get('/public', (c) => c.text('ok'));
        app.get('/admin/items', (c) => c.text('ok'));
        app.get('/odata/$metadata', (c) => c.text('ok'));
        app.get(`/status/$details`, (c) => c.text('ok'));
        TS
    }
    with_temp_fw_project(files) do |dir, paths|
      locator = CodeLocator.instance
      locator.clear_all
      locator.register_file(paths["src/app.ts"], files["src/app.ts"])
      public_ep = Endpoint.new("/public", "GET", [] of Param, make_details(paths["src/app.ts"], 8, "js_hono"))
      private_eps = {"/admin/items", "/odata/$metadata", "/status/$details"}.map_with_index do |url, i|
        Endpoint.new(url, "GET", [] of Param, make_details(paths["src/app.ts"], 9 + i, "js_hono"))
      end.to_a
      tagger = HonoAuthTagger.new(fw_hardening_options(dir))
      tagger.perform([public_ep] + private_eps)

      public_ep.tags.any? { |t| t.name == "auth" }.should be_false
      private_eps.each do |endpoint|
        fail "Expected an auth tag for #{endpoint.url}" unless endpoint.tags.any? { |tag| tag.name == "auth" }
      end
    ensure
      CodeLocator.instance.clear_all
    end
  end

  it "ignores commented Koa router.use(auth) in JsMiscAuthTagger" do
    files = {
      "src/routes.js" => <<-JS,
        const router = new Router();
        // router.use(requireAuth);
        router.get('/open', (ctx) => { ctx.body = 'ok'; });
        JS
    }
    with_temp_fw_project(files) do |dir, paths|
      ep = Endpoint.new("/open", "GET", [] of Param, make_details(paths["src/routes.js"], 3, "js_koa"))
      tagger = JsMiscAuthTagger.new(fw_hardening_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "auth" }.should be_false
    end
  end
end
