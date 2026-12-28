require "spec"
require "../../../src/ext/tree_sitter/tree_sitter"

describe "Noir::TreeSitter.parse_rust" do
  it "borrows a live Rust tree without parsing the file a second time" do
    source = "fn handler() {}\n" * 4_000
    Noir::TreeSitter.parse_rust(source) do |root|
      previous = Noir::TreeSitter.parse_timeout_micros
      begin
        # A fresh parse could not finish under this deadline.
        Noir::TreeSitter.parse_timeout_micros = 1_u64
        Noir::TreeSitter.parse_rust(source) do |nested|
          nested.tree.should eq(root.tree)
        end
      ensure
        Noir::TreeSitter.parse_timeout_micros = previous
      end
    end
    Fiber.current.noir_rust_tree.should be_nil
  end

  it "restores the outer tree on an exception and releases it on early exit" do
    source = "fn outer() {}"
    Noir::TreeSitter.parse_rust(source) do |outer|
      expect_raises(Exception, "inner failure") do
        Noir::TreeSitter.parse_rust("fn inner() {}") do |inner|
          inner.tree.should_not eq(outer.tree)
          Noir::TreeSitter.parse_rust(source, &.tree.should(eq(outer.tree)))
          raise "inner failure"
        end
      end
      Noir::TreeSitter.parse_rust(source, &.tree.should(eq(outer.tree)))
      break
    end
    Fiber.current.noir_rust_tree.should be_nil
  end

  it "does not share native trees with a different fiber" do
    source = "fn shared() {}"
    Noir::TreeSitter.parse_rust(source) do |outer|
      seen = Channel(UInt64).new
      spawn do
        Noir::TreeSitter.parse_rust(source) { |inner| seen.send(inner.tree.address) }
      end
      seen.receive.should_not eq(outer.tree.address)
    end
  end

  it "parses an axum-style route registration into the expected node shape" do
    source = <<-RS
      use axum::{Router, routing::get};

      async fn hello() -> &'static str { "hi" }

      #[tokio::main]
      async fn main() {
          let app = Router::new().route("/hello", get(hello));
      }
      RS

    types = [] of String
    visit = uninitialized Proc(LibTreeSitter::TSNode, Nil)
    visit = ->(n : LibTreeSitter::TSNode) do
      ty = Noir::TreeSitter.node_type(n)
      types << ty unless ty.empty?
      Noir::TreeSitter.each_named_child(n) { |c| visit.call(c) }
    end
    Noir::TreeSitter.parse_rust(source) { |root| visit.call(root) }

    # tree-sitter-rust models receiver.method(args) as a `call_expression`
    # whose function is a `field_expression`; there is no dedicated
    # `method_call_expression` node type.
    types.should contain("function_item")
    types.should contain("call_expression")
    types.should contain("field_expression")
    types.should contain("scoped_identifier")
    types.should contain("string_literal")
  end

  it "extracts the path string from .route(\"/users\", ...)" do
    source = %(let app = Router::new().route("/users", get(list_users));)

    extracted = [] of String
    visit = uninitialized Proc(LibTreeSitter::TSNode, Nil)
    visit = ->(n : LibTreeSitter::TSNode) do
      if Noir::TreeSitter.node_type(n) == "string_content"
        extracted << Noir::TreeSitter.node_text(n, source)
      end
      Noir::TreeSitter.each_named_child(n) { |c| visit.call(c) }
    end
    Noir::TreeSitter.parse_rust(source) { |root| visit.call(root) }

    extracted.should contain("/users")
  end

  it "keeps Unicode digit separators inside character and string literals" do
    source = <<-RS
      #[get("/\\u{0_61}\\u{62_}")]
      fn example() {
          let crab = '\\u{1_f980}';
          app.at("/\\u{63__}").get(handler);
          app.at("/next").get(handler);
      }
      RS
    Noir::TreeSitter.parse_rust(source) do |root|
      Noir::TreeSitter.node_has_error?(root).should be_false
    end
  end

  it "exposes macro_invocation for rocket-style #[get(...)] attributes" do
    source = <<-RS
      #[get("/api/v1/health")]
      fn health() -> &'static str { "ok" }
      RS

    found_attribute = false
    visit = uninitialized Proc(LibTreeSitter::TSNode, Nil)
    visit = ->(n : LibTreeSitter::TSNode) do
      found_attribute = true if Noir::TreeSitter.node_type(n) == "attribute_item"
      Noir::TreeSitter.each_named_child(n) { |c| visit.call(c) }
    end
    Noir::TreeSitter.parse_rust(source) { |root| visit.call(root) }

    found_attribute.should be_true
  end
end
