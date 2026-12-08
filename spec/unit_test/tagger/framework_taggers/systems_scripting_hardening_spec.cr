require "../../../spec_helper"
require "../../../../src/models/endpoint"
require "../../../../src/models/framework_tagger"
require "../../../../src/tagger/framework_taggers/prefix_scope"
require "../../../../src/tagger/framework_taggers/rust/rust_auth"
require "../../../../src/tagger/framework_taggers/rust/rust_security"
require "../../../../src/tagger/framework_taggers/go/go_security"
require "../../../../src/tagger/framework_taggers/python/django_auth"
require "../../../../src/tagger/framework_taggers/python/flask_auth"
require "../../../../src/tagger/framework_taggers/python/python_misc_auth"
require "../../../../src/tagger/framework_taggers/ruby/rails_security"
require "../../../../src/tagger/framework_taggers/php/php_auth"
require "../../../../src/tagger/framework_taggers/crystal/crystal_auth"
require "../../../../src/tagger/framework_taggers/elixir/elixir_auth"
require "../../../../src/tagger/framework_taggers/perl/perl_auth"
require "../../../../src/tagger/framework_taggers/scala/scala_auth"
require "../../../../src/tagger/framework_taggers/swift/swift_auth"

private def sys_fw_options(base : String) : Hash(String, YAML::Any)
  opts = create_test_options
  opts["base"] = YAML::Any.new([YAML::Any.new(base)])
  opts
end

private def with_temp_sys_project(files : Hash(String, String), &)
  dir = File.tempname("noir_sys_fw_hardening")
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

describe "Framework taggers systems & scripting hardening" do
  it "joins segments without leading slashes in PrefixScope.join_segments" do
    PrefixScope.join_segments(["api", "v1"]).should eq("/api/v1")
    PrefixScope.join_segments(["/api/", "/v1/"]).should eq("/api/v1")
  end

  it "ignores return types and commented guard attributes in RustAuthTagger" do
    files = {
      "src/routes.rs" => <<-RS,
        // #[guard = "auth"]
        #[get("/admins")]
        async fn list_admins() -> Json<Admin> { unimplemented!() }
        RS
    }
    with_temp_sys_project(files) do |dir, paths|
      ep = Endpoint.new("/admins", "GET", [] of Param, make_details(paths["src/routes.rs"], 2, "rust_rocket"))
      tagger = RustAuthTagger.new(sys_fw_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "auth" }.should be_false
    end
  end

  it "reads a Rust request guard after a signature line comment" do
    files = {
      "src/routes.rs" => <<-RS,
        use shared_auth::AuthGuard;

        #[get("/profile/<id>")]
        async fn profile(
            id: u64, // Account identifier
            _guard: AuthGuard,
        ) -> String {
            id.to_string()
        }
        RS
    }
    with_temp_sys_project(files) do |dir, paths|
      ep = Endpoint.new("/profile/{id}", "GET", [] of Param, make_details(paths["src/routes.rs"], 3, "rust_rocket"))
      RustAuthTagger.new(sys_fw_options(dir)).perform([ep])

      ep.tags.map(&.description).should contain("Protected by Rust AuthGuard request guard")
    end
  end

  it "skips _test.go and commented middleware in GoSecurityTagger" do
    files = {
      "main_test.go" => <<-GO,
        package main
        func TestRoutes() { r.Use(cors.Default()) }
        GO
      "main.go" => <<-GO,
        package main
        func main() {
          // r.Use(cors.Default())
          r.GET("/ping", ping)
        }
        GO
    }
    with_temp_sys_project(files) do |dir, paths|
      ep = Endpoint.new("/ping", "GET", [] of Param, make_details(paths["main.go"], 4, "go_gin"))
      tagger = GoSecurityTagger.new(sys_fw_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "cors" }.should be_false
    end
  end

  it "respects ->only() and ->except() in PhpAuthTagger#check_controller_middleware" do
    files = {
      "UserController.php" => <<-PHP,
        <?php
        final class UserController extends Controller {
            public function __construct() {
                $this->middleware('auth')->only(['secret']);
            }
            public function index() {}
            public function secret() {}
        }
        PHP
    }
    with_temp_sys_project(files) do |dir, paths|
      ep_pub = Endpoint.new("/users", "GET", [] of Param, make_details(paths["UserController.php"], 6, "php_laravel"))
      ep_sec = Endpoint.new("/users/secret", "GET", [] of Param, make_details(paths["UserController.php"], 7, "php_laravel"))
      tagger = PhpAuthTagger.new(sys_fw_options(dir))
      tagger.perform([ep_pub, ep_sec])

      ep_pub.tags.any? { |t| t.name == "auth" }.should be_false
      ep_sec.tags.any? { |t| t.name == "auth" }.should be_true
    end
  end

  it "ignores optional UserAwareAction and userOption in ScalaAuthTagger" do
    files = {
      "HomeController.scala" => <<-SCALA,
        class HomeController {
          def index = silhouette.UserAwareAction { implicit req => Ok("hi") }
          get("/opt") { val u = userOption; "hi" }
        }
        SCALA
    }
    with_temp_sys_project(files) do |dir, paths|
      ep1 = Endpoint.new("/", "GET", [] of Param, make_details(paths["HomeController.scala"], 2, "scala_play"))
      ep2 = Endpoint.new("/opt", "GET", [] of Param, make_details(paths["HomeController.scala"], 3, "scala_scalatra"))
      tagger = ScalaAuthTagger.new(sys_fw_options(dir))
      tagger.perform([ep1, ep2])

      ep1.tags.any? { |t| t.name == "auth" }.should be_false
      ep2.tags.any? { |t| t.name == "auth" }.should be_false
    end
  end

  it "follows nested .grouped() variable chains in SwiftAuthTagger" do
    files = {
      "routes.swift" => <<-SWIFT,
        struct RouteRegistrar {
            let app: Application
            func register() {
                let protected = self.app.grouped(User.guardMiddleware())
                let v1 = protected.grouped("v1")
                v1.get("profile") { req in "me" }
            }
        }
        SWIFT
    }
    with_temp_sys_project(files) do |dir, paths|
      ep = Endpoint.new("/v1/profile", "GET", [] of Param, make_details(paths["routes.swift"], 6, "swift_vapor"))
      tagger = SwiftAuthTagger.new(sys_fw_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "auth" }.should be_true
    end
  end

  it "bounds PerlAuthTagger#check_global_guard to the hook block braces" do
    files = {
      "app.pl" => <<-PERL,
        hook before => sub { var x => 1; };
        get '/pub' => sub { return 'ok'; };
        get '/other' => sub { return logged_in_user() ? 'yes' : 'no'; };
        PERL
    }
    with_temp_sys_project(files) do |dir, paths|
      ep = Endpoint.new("/pub", "GET", [] of Param, make_details(paths["app.pl"], 2, "perl_dancer2"))
      tagger = PerlAuthTagger.new(sys_fw_options(dir))
      tagger.perform([ep])

      ep.tags.any? { |t| t.name == "auth" }.should be_false
    end
  end
end
