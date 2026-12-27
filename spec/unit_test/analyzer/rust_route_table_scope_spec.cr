require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/rust/actix_web"

private def actix_table_project(files : Hash(String, String), &)
  root = File.expand_path("virtual-actix-projects")
  CodeLocator.instance.clear_all
  files.each do |path, content|
    CodeLocator.instance.register_file(File.join(root, path), content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  yield Analyzer::Rust::ActixWeb.new(options)
ensure
  CodeLocator.instance.clear_all
end

describe "Actix route table scope", tags: "functional" do
  it "uses the inner workspace's dependency aliases in nested projects" do
    actix_table_project({
      "Cargo.toml"              => "[workspace]\nexclude = [\"nested\"]\n[workspace.dependencies]\nouter = {package = \"actix-web\", version = \"4\"}",
      "nested/Cargo.toml"       => "[workspace]\nmembers = [\"app\", \"other\"]\n[workspace.dependencies]\ninner = {package = \"actix-web\", version = \"4\"}\nouter = \"1\"",
      "nested/app/Cargo.toml"   => "[package]\nname = \"app\"\n[dependencies]\ninner.workspace = true",
      "nested/app/src/lib.rs"   => %(#[get("/inner")] fn inner() {}),
      "nested/other/Cargo.toml" => "[package]\nname = \"other\"\n[dependencies]\nouter.workspace = true",
      "nested/other/src/lib.rs" => %(#[get("/wrong")] fn wrong() {}),
    }) do |analyzer|
      analyzer.analyze.map(&.url).should eq(["/inner"])
    end
  end

  it "stops inheritance at a workspace with no renames" do
    actix_table_project({
      "Cargo.toml"            => "[workspace]\nexclude = [\"nested\"]\n[workspace.dependencies]\nweb = {package = \"actix-web\", version = \"4\"}",
      "nested/Cargo.toml"     => "[workspace]\nmembers = [\"app\"]\n[workspace.dependencies]\nweb = \"1\"",
      "nested/app/Cargo.toml" => "[package]\nname = \"app\"\n[dependencies]\nweb.workspace = true",
      "nested/app/src/lib.rs" => %(#[get("/wrong")] fn wrong() {}),
    }) do |analyzer|
      analyzer.analyze.should be_empty
    end
  end

  it "keeps shared request fields visible across a nested workspace boundary" do
    actix_table_project({
      "Cargo.toml"            => "[workspace]\nmembers = [\"wire\"]\nexclude = [\"nested\"]",
      "wire/Cargo.toml"       => "[package]\nname = \"wire\"",
      "wire/src/lib.rs"       => %(pub struct CreateItem { pub title: String }),
      "nested/Cargo.toml"     => "[workspace]\nmembers = [\"app\"]",
      "nested/app/Cargo.toml" => "[package]\nname = \"app\"\n[dependencies]\nactix-web = \"4\"\nwire = {path = \"../../wire\"}",
      "nested/app/src/lib.rs" => %(use wire::*; #[post("/item")] async fn create(payload: web::Json<CreateItem>) {}),
    }) do |analyzer|
      analyzer.analyze.first.params.map(&.name).should eq(["title"])
    end
  end

  it "does not mount a same-named table in an independent crate" do
    manifest = "[package]\nname = \"service\"\nversion = \"1.0.0\"\n[dependencies]\nactix-web = \"4\""
    actix_table_project({
      "one/Cargo.toml"   => manifest,
      "two/Cargo.toml"   => manifest,
      "one/src/lib.rs"   => %(#[routes::routes(routes("/api" => sub(items::Items)))] struct Root;),
      "one/src/items.rs" => %(#[routes::routes(routes("/local" => get(show)))] struct Items;),
      "two/src/items.rs" => %(#[routes::routes(routes("/other" => get(other)))] struct Items;),
    }) do |analyzer|
      analyzer.analyze.map(&.url).sort!.should eq(["/api/local", "/other"])
    end
  end

  it "keeps a workspace mount across member crates" do
    manifest = "[package]\nname = \"service\"\nversion = \"1.0.0\"\n[dependencies]\nactix-web = \"4\""
    actix_table_project({
      "Cargo.toml"     => "[workspace]\nmembers = [\"one\", \"two\"]",
      "one/Cargo.toml" => manifest,
      "two/Cargo.toml" => manifest.sub("service", "two"),
      "one/src/lib.rs" => %(#[routes::routes(routes("/api" => sub(two::Items)))] struct Root;),
      "two/src/lib.rs" => %(#[routes::routes(routes("/local" => get(show)))] struct Items;),
    }) do |analyzer|
      analyzer.analyze.map(&.url).should eq(["/api/local"])
    end
  end

  it "cuts cycles on the current mount path and preserves distinct sibling mounts" do
    actix_table_project({
      "src/lib.rs" => <<-RUST
        #[routes::routes(routes("/one" => sub(A), "/two" => sub(A)))] struct Root;
        #[routes::routes(routes("/read" => get(read), "/b" => sub(B)))] struct A;
        #[routes::routes(routes("/back" => sub(A), "/write" => post(write)))] struct B;
        RUST
    }) do |analyzer|
      analyzer.analyze.map(&.url).sort!.should eq(["/one/b/write", "/one/read", "/two/b/write", "/two/read"])
    end
  end

  it "returns independent result arrays on repeated scans" do
    actix_table_project({"src/lib.rs" => %(#[routes::routes(routes("/ok" => get(show)))] struct Root;)}) do |analyzer|
      first = analyzer.analyze
      second = analyzer.analyze
      first.map(&.url).should eq(["/ok"])
      second.map(&.url).should eq(["/ok"])
      second.same?(first).should be_false
    end
  end
end
