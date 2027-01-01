require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/rocket"

private def file_server_urls(source : String, files = ["static/a.txt"]) : Array(String)
  root = File.expand_path("virtual-rocket-app")
  locator = CodeLocator.instance
  locator.clear_all
  manifest = File.join(root, "Cargo.toml")
  locator.register_file(manifest, %([package]\nname = "app"\n[dependencies]\nrocket = "0.5"\n))
  locator.register_file(File.join(root, "src/main.rs"), source)
  files.each { |file| locator.register_file(File.join(root, file), "x") }
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  Analyzer::Rust::Rocket.new(options).analyze.map(&.url).sort!
ensure
  CodeLocator.instance.clear_all
end

describe "Rocket FileServer mounts" do
  it "resolves the type through the scope that names it" do
    file_server_urls(<<-RUST).should eq(["/glob/a.txt", "/local/a.txt", "/nested/a.txt"])
      use rocket::fs::*;
      fn glob(r: Rocket<Build>) { r.mount("/glob", FileServer::from(relative!("static"))); }
      fn local(r: Rocket<Build>) {
          use rocket::{fs, fs::FileServer as Files};
          r.mount("/local", Files::from(fs::relative!("static")));
      }
      fn shadowed(r: Rocket<Build>) {
          use crate::mine::FileServer;
          r.mount("/shadowed", FileServer::from("static"));
      }
      mod nested {
          use super::*;
          fn mount(r: Rocket<Build>) { r.mount("/nested", FileServer::from("static")); }
      }
      mod isolated {
          fn mount(r: Rocket<Build>) { r.mount("/isolated", FileServer::from("static")); }
      }
      mod own {
          use super::*;
          struct FileServer;
          fn mount(r: Rocket<Build>) { r.mount("/own", FileServer::from("static")); }
      }
      RUST
  end

  it "evaluates only directories the source pins down" do
    file_server_urls(<<-RUST).should eq(["/alias/a.txt", "/buf/a.txt"])
      use rocket::fs::FileServer;
      use std::path::PathBuf;
      const DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/", "static");
      const ALIAS: &str = DIR;
      macro_rules! relative { ($p:expr) => { "elsewhere" } }
      fn mount(r: Rocket<Build>, dir: &str) {
          let base = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
          r.mount("/alias", FileServer::from(ALIAS))
              .mount("/buf", FileServer::from(&base.join("static")))
              .mount("/param", FileServer::from(dir))
              .mount("/macro", FileServer::from(relative!("static")))
              .mount("/format", FileServer::from(format!("static")))
              .mount("/sibling", FileServer::from(concat!(env!("CARGO_MANIFEST_DIR"), "static")));
      }
      RUST
  end

  it "follows only the server a helper returns" do
    file_server_urls(<<-RUST, ["static/a.txt", "other/o.txt"]).should eq(["/stat/a.txt", "/twice/a.txt"])
      use rocket::fs::FileServer;
      fn dev() -> FileServer { FileServer::from("static") }
      fn prod() -> FileServer { FileServer::from("other") }
      fn twice() -> FileServer { once() }
      fn once() -> FileServer { dev().clone() }
      fn stat() -> Vec<rocket::Route> { let _unused = prod(); FileServer::from("static").into() }
      fn profile() -> FileServer { if cfg!(debug_assertions) { dev() } else { prod() } }
      fn wrapped(on: bool) -> FileServer { pick(on, dev(), prod()) }
      fn pick(on: bool, a: FileServer, b: FileServer) -> FileServer { if on { a } else { b } }
      fn looped() -> FileServer { looped() }
      fn mount(r: Rocket<Build>) {
          r.mount("/twice", twice()).mount("/stat", stat()).mount("/profile", profile())
              .mount("/wrapped", wrapped(true)).mount("/looped", looped());
      }
      RUST
  end

  it "does not take a local name for a module's helper" do
    file_server_urls(<<-RUST, ["static/a.txt", "other/o.txt"]).should eq(["/plain/a.txt"])
      use rocket::fs::FileServer;
      fn assets() -> FileServer { FileServer::from("static") }
      mod inner { pub fn assets() -> rocket::fs::FileServer { rocket::fs::FileServer::from("other") } }
      fn plain(r: Rocket<Build>) { r.mount("/plain", assets()); }
      fn imported(r: Rocket<Build>) { use crate::inner::assets; r.mount("/imported", assets()); }
      fn closure(r: Rocket<Build>) { let assets = || FileServer::from("other"); r.mount("/closure", assets()); }
      fn param(r: Rocket<Build>, assets: fn() -> FileServer) { r.mount("/param", assets()); }
      fn nested(r: Rocket<Build>) {
          fn assets() -> FileServer { FileServer::from("other") }
          r.mount("/nested", assets());
      }
      RUST
  end

  it "reports nothing under a base that is not certain" do
    file_server_urls(<<-RUST).should eq(["/sure/a.txt"])
      use rocket::fs::FileServer;
      fn mount(r: Rocket<Build>) {
          #[cfg(debug_assertions)]
          let base = "/debug";
          #[cfg(not(debug_assertions))]
          let base = "/release";
          let sure = "/sure";
          r.mount(base, FileServer::from("static")).mount([base, "/part"].concat(), FileServer::from("static"))
              .mount(sure, FileServer::from("static")).mount("/<id>", FileServer::from("static"));
      }
      RUST
  end

  it "encodes file names and skips those Rocket rejects" do
    files = ["static/a b#1.txt", "static/[id].js", "static/*x", "static/y:", "static/.git/z"]
    file_server_urls(<<-RUST, files).should eq(["/%5Bid%5D.js", "/a%20b%231.txt"])
      fn mount(r: Rocket<Build>) { r.mount("/", rocket::fs::FileServer::from("static")); }
      RUST
  end
end
