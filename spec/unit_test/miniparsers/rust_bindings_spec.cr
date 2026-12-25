require "spec"
require "../../../src/miniparsers/rust_bindings"

private def resolved_values(body : String, excluded : String? = nil) : Array(String)
  source = "fn main() { #{body} }"
  regions = [] of Tuple(Int32, Int32)
  if excluded && (start = source.byte_index(excluded))
    regions << {start, start + excluded.bytesize}
  end
  values = [] of String
  Noir::TreeSitter.parse_rust(source) do |root|
    bindings = Noir::RustBindings.new(source, regions)
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "arguments"
      arg = Noir::TreeSitter.first_named_arg(node) || next
      values << Noir::TreeSitter.node_text(bindings.resolve(arg), source)
    end
  end
  values
end

describe Noir::RustBindings do
  it "resolves a shadowing initializer and aliases at their original use sites" do
    resolved_values(<<-RUST).should eq(%w[a 1 2 1 3 1])
      see(a);
      let mut a = 1;
      let a = (a);
      let b = a;
      see(a);
      { let a = 2; see(a); see(b); }
      let a = 3;
      see(a); see(b);
      RUST
  end

  it "excludes test-only declarations and stops at uninitialized or destructured locals" do
    resolved_values("let a = 1; let a = 2; see(a); { let a: u8; see(a); } let (a, b) = pair; see(a);", "let a = 2;").should eq(%w[1 a a])
  end

  it "allows captures but stops at function and pattern boundaries" do
    resolved_values(<<-RUST).should eq(%w[1 a a a a a 1 a 1])
      let a = 1;
      let capture = || see(a);
      let shadow = |a| see(a);
      let typed = |a: i32| see(a);
      fn nested() { see(a); }
      for a in items { see(a); }
      if let Some(a) = item { see(a); } else { see(a); }
      match item { Some(a) => see(a), _ => see(a) }
      RUST
  end
end
