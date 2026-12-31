require "spec"
require "../../../src/miniparsers/rust_expression_context"

private def reachable_request_text(prefix : String = "", parameter : String = "request: &Request",
                                   subject : String = "request.method()") : String
  source = "fn serve(#{parameter}) { #{prefix} match #{subject} { Method::GET => get_only(), Method::POST => post_only(), _ => shared() } }"
  fragments = [] of String
  Noir::TreeSitter.parse_rust(source) do |root|
    fn = Noir::TreeSitter.first_named_arg(root).not_nil!
    body = Noir::TreeSitter.field(fn, "body").not_nil!
    Noir::RustExpressionContext.each_reachable_branch(body, source, "request", "request.method()", ["Method::POST"]) do |branch|
      fragments << Noir::TreeSitter.node_text(branch, source)
    end
  end
  fragments.join("\n")
end

private def precision_bound_type(expression : String) : String?
  source = "fn serve() { let value: Input = #{expression}; }"
  result = nil.as(String?)
  Noir::TreeSitter.parse_rust(source) do |root|
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "call_expression"
      function = Noir::TreeSitter.field(node, "function") || next
      next unless Noir::TreeSitter.node_text(function, source) == "decode"
      result = Noir::RustExpressionContext.bound_type(node, source)
    end
  end
  result
end

describe "Rust expression precision" do
  it "does not treat a longer local name as a request shadow" do
    reachable_request_text("let request_id = 1;").should_not contain("post_only")
  end

  it "does not treat a renamed pattern field as a request binding" do
    reachable_request_text("let Wrapper { request: other } = wrapper;").should_not contain("post_only")
  end

  it "keeps method narrowing with comments in the parameter" do
    reachable_request_text(parameter: "request /* incoming */: &Request").should_not contain("post_only")
  end

  it "keeps method narrowing with a raw parameter name" do
    reachable_request_text(parameter: "r#request: &Request").should_not contain("post_only")
  end

  it "keeps method narrowing with comments in the subject" do
    reachable_request_text(subject: "request /* incoming */ . method ()").should_not contain("post_only")
  end

  it "retains dynamic branches after an actual request shadow" do
    reachable_request_text("let request = other;").should contain("post_only")
  end

  it "follows a normal unwrap into the annotated binding" do
    precision_bound_type("decode().await.unwrap()").should eq("Input")
  end

  it "does not infer an input type through an unwrap with arguments" do
    precision_bound_type("decode().unwrap(other)").should be_nil
  end
end
