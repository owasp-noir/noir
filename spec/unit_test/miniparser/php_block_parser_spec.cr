require "../../spec_helper"
require "../../../src/miniparsers/php_block_parser"

private def kinds(parser : Noir::PhpBlockParser) : Array(String)
  found = [] of String
  parser.each_node { |node| found << node.kind.to_s }
  found
end

describe Noir::PhpBlockParser do
  it "builds if/elseif/else, try/catch/finally, switch and loop nodes past strings and heredocs" do
    src = <<-PHP
      <?php
      if ($a === "}") { $x = '{'; } elseif (! $b) foo(); else { bar(); }
      try { $s = <<<EOT
      } {
      EOT;
      } catch (Exception $e) {} finally { baz(); }
      switch ($k) { case 'a': if ($c) { d(); } break; default: e(); }
      foreach ($xs as $x) while ($y) { do { z(); } while (false); }
      PHP
    parser = Noir::PhpBlockParser.new(src)
    kinds(parser).should eq(%w[If Elseif Else Try Catch Finally Switch Case If Case Foreach While Do])
    first = parser.root.children.first
    parser.lexer.source(first.head.not_nil!).should eq(%q($a === "}"))
    parser.root.children[1].prev.should eq(first)
    parser.root.children[2].prev.should eq(parser.root.children[1])
  end

  it "finds closures, arrow functions and match inside expressions and conditions" do
    src = %(<?php\nif (collect($x)->first(function ($v) use ($w) { return $v; })) { $f = fn ($a) => $a + 1; $m = match ($q) { 1 => fn () => 2, default => 3 }; }\n)
    parser = Noir::PhpBlockParser.new(src)
    kinds(parser).should eq(%w[If Closure ArrowFn Match ArrowFn])
    closure = parser.root.children.first.children.first
    parser.lexer.source(closure.uses.not_nil!).should eq("$w")
    # A node inside the closure has the if and the closure as ancestors.
    parser.path(src.index!("return")).map(&.kind.to_s).should eq(%w[If Closure])
  end

  it "reads class members, attributes and their targets" do
    src = <<-PHP
      <?php
      #[Route('/p'), IsGranted('X')]
      final class C extends B {
          use T;
          const A = 1;
          #[Route('/a', methods: ['GET'])]
          public function a(#[CurrentUser] $u) { $o = new class { public function inner() {} }; }
          public static ?int $n = null, $m;
          abstract protected function b(): void;
      }
      PHP
    parser = Noir::PhpBlockParser.new(src)
    klass = parser.declarations.first
    klass.name.should eq("C")
    klass.attributes.map(&.name).should eq(%w[Route IsGranted])
    members = klass.children
    members.map(&.kind.to_s).should eq(%w[Method Property Method])
    members[0].name.should eq("a")
    members[0].attributes.map(&.name).should eq(%w[Route])
    members[1].modifiers.should eq(%w[public static])
    members[2].braced?.should be_false
    parser.attributes.map(&.name).should eq(%w[Route IsGranted Route CurrentUser])
  end

  it "reads alternative-syntax bodies to their end word and braced namespaces as blocks" do
    src = <<-PHP
      <?php
      namespace AppX {
          if ($a):
              foo();
              if (! $u) { bar(); }
          elseif ($b):
              baz();
          else:
              foreach ($xs as $x): qux(); endforeach;
          endif;
          if (! class_exists(C::class)) { class C { public function m() {} } }
          class D {}
      }
      PHP
    parser = Noir::PhpBlockParser.new(src)
    block = parser.root.children.first
    block.kind.should eq(Noir::PhpBlockParser::Kind::Block)
    block.children.map(&.kind.to_s).should eq(%w[If Elseif Else If Class])
    block.children[0].children.map(&.kind.to_s).should eq(%w[If])
    block.children[2].children.map(&.kind.to_s).should eq(%w[Foreach])
    parser.declarations.map(&.name).should eq(%w[C D])
  end

  it "splits array literals into key/value entries" do
    src = %(<?php\n$a = ['prefix' => 'x', /* 'c' => 1, */ 'mw' => ['auth', 'v'], fn () => 1, 'k' => fn ($a) => [$a, 2]];\n)
    parser = Noir::PhpBlockParser.new(src)
    entries = parser.array_entries(src.index!('[')).not_nil!
    entries.map { |e| e.key.try { |k| parser.lexer.source(k) } }.should eq(["'prefix'", "'mw'", nil, "'k'"])
    entries.map { |e| parser.lexer.source(e.value) }.should eq(["'x'", "['auth', 'v']", "fn () => 1", "fn ($a) => [$a, 2]"])
  end

  it "stays linear on deep chains and long files" do
    small = "<?php\n" + (1..2_000).join { |i| "if ($a#{i}) { $f = function () { return fn () => match ($x) { 1 => 2 }; }; } else { foo(); }\n" }
    large = "<?php\n" + (1..16_000).join { |i| "if ($a#{i}) { $f = function () { return fn () => match ($x) { 1 => 2 }; }; } else { foo(); }\n" }
    small_time = Time.measure { Noir::PhpBlockParser.new(small) }
    large_time = Time.measure { Noir::PhpBlockParser.new(large).root.children.size.should eq(32_000) }
    large_time.should be < (small_time * 24 + 1.second)
  end

  it "starts an arrow body at its first literal and keeps its siblings separate" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      collect(
          static fn(): string => /* prefix */ '한글' . $suffix,
          fn() => "{$a["key"]}",
          fn() => 'abc'[0],
          fn() => fn() => ''
      );
      PHP
    bodies = parser.root.children.map { |n| parser.lexer.source(n.body) }
    bodies.should eq(["'한글' . $suffix", %q("{$a["key"]}"), "'abc'[0]", "fn() => ''"])
    inner = parser.root.children.last.children.first
    parser.lexer.source(inner.body).should eq("''")
  end

  it "preserves multiline nowdocs in arrow bodies" do
    src = "$f = fn() => <<<'TEXT'\nvalue, next();\nTEXT;"
    parser = Noir::PhpBlockParser.new(src, php_mode: true)
    parser.lexer.source(parser.root.children.first.body).should eq("<<<'TEXT'\nvalue, next();\nTEXT")
  end

  it "preserves leading literals in single and alternative statement bodies" do
    src = "if ($x) 'left'; if ($y): /* note */ 'right'; endif;"
    parser = Noir::PhpBlockParser.new(src, php_mode: true)
    parser.root.children.map { |n| parser.lexer.source(n.body) }.should eq(["'left';", "'right';"])
  end

  it "ignores keyword-shaped member names even with intervening comments" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      $a-> /* note */ match(1);
      $b?-> // note
          fn($v);
      C:: function();
      $f = fn() => match ($v) { default => 1 };
      PHP
    kinds(parser).should eq(%w[ArrowFn Match])
  end

  it "does not borrow a later arrow or block for an incomplete expression" do
    src = "wrap(fn($first), fn($second) => $second); function() use ($x); if ($x) {}"
    parser = Noir::PhpBlockParser.new(src, php_mode: true)
    kinds(parser).should eq(%w[ArrowFn If])
    node = parser.root.children.first
    parser.lexer.source(node.head.not_nil!).should eq("$second")
    parser.lexer.source(node.body).should eq("$second")
  end

  it "recovers at statement boundaries and rejects truncated heads" do
    ["fn($v)", "fn(): string", "fn() =>", "function()", "match($x)", "match($x"].each do |expr|
      parser = Noir::PhpBlockParser.new(expr, php_mode: true)
      parser.root.children.should be_empty
      following = Noir::PhpBlockParser.new("#{expr}; if ($ok) {}", php_mode: true)
      kinds(following).should eq(["If"])
    end
  end

  it "keeps use lists, references and grouped return types on their own closures" do
    src = <<-PHP
      <?php
      wrap(static function &($a) use (&$b): (A&B)|C { return $b; },
           fn &(int $x): ?\\Example\\Item => $x);
      PHP
    parser = Noir::PhpBlockParser.new(src)
    kinds(parser).should eq(%w[Closure ArrowFn])
    parser.lexer.source(parser.root.children.first.uses.not_nil!).should eq("&$b")
    parser.lexer.source(parser.root.children.last.body).should eq("$x")
  end

  it "isolates parameter attributes from inline callables and their siblings" do
    parser = Noir::PhpBlockParser.new(<<-PHP)
      <?php
      wrap(#[Outer] static fn(#[Param] $v) => wrap(#[Inner] function() {}),
           #[A] /* note */ #[B, C] fn() => 1,
           function(#[Other] $x) { return fn() => $x; });
      PHP
    parser.attributes.map(&.name).should eq(%w[Outer Param Inner A B C Other])
    outer, sibling, last = parser.root.children
    outer.attributes.map(&.name).should eq(["Outer"])
    outer.children.first.attributes.map(&.name).should eq(["Inner"])
    sibling.attributes.map(&.name).should eq(%w[A B C])
    last.attributes.should be_empty
    last.children.first.attributes.should be_empty
  end

  it "keeps attributed arrow functions in list entries without inventing keys" do
    src = "$items = [#[A] static fn() => 1, #[B] #[C(2)] fn() => 2, 'key' => #[D] fn() => 3];"
    parser = Noir::PhpBlockParser.new(src, php_mode: true)
    entries = parser.array_entries(src.index!('[')).not_nil!
    entries.map { |entry| entry.key.try { |k| parser.lexer.source(k) } }.should eq([nil, nil, "'key'"])
    parser.lexer.source(entries.first.value).should eq("#[A] static fn() => 1")
  end

  it "distinguishes ternary siblings from operators inside an arrow body" do
    src = <<-PHP
      <?php
      $f = $x ? fn() => $a?->get() ?? X::VALUE : fn() => make(value: 'a');
      $g = fn() => $v ? fn() => 1 : fn() => 2;
      $h = fn() => $v ?: 'fallback';
      PHP
    parser = Noir::PhpBlockParser.new(src)
    parser.root.children.map { |n| parser.lexer.source(n.body) }.should eq([
      "$a?->get() ?? X::VALUE", "make(value: 'a')",
      "$v ? fn() => 1 : fn() => 2", "$v ?: 'fallback'",
    ])
    nested = parser.root.children[2].children
    nested.map { |n| parser.lexer.source(n.body) }.should eq(%w[1 2])
  end
end
