require "spec"
require "../../../src/miniparsers/ruby_constant_table"

private def table(files : Hash(String, String)) : Noir::RubyConstantTable
  Noir::RubyConstantTable.new.tap do |constants|
    files.each { |path, source| constants.add(path, source, Noir::RubySourceIndex.parse(source)) }
  end
end

private def value(source : String, expression : String, nesting = [] of String) : String?
  found = table({"a.rb" => source}).evaluate(expression, nesting, "route.rb")
  found.text if found.certain
end

describe Noir::RubyConstantTable do
  it "looks a name up in enclosing scopes, then ancestors, then top level" do
    source = <<-RUBY
      SEG = 'top'
      module Mixin; MIXED = 'mixed'; end
      module Shop
        SEG = 'shop'
        class Base; KEPT = 'kept'; end
        class API < Base; include Mixin; end
      end
      RUBY
    value(source, "SEG", ["Shop::API", "Shop"]).should eq("shop")
    value(source, "SEG", ["Shop::API"]).should eq("top")
    value(source, "::SEG", ["Shop::API", "Shop"]).should eq("top")
    value(source, "KEPT", ["Shop::API", "Shop"]).should eq("kept")
    value(source, "MIXED", ["Shop::API", "Shop"]).should eq("mixed")
    value(source, "Shop::API::KEPT").should eq("kept")
    # A suffix alone is no match, nor does `B` in `A::B` fall back to top level.
    value(source, "KEPT").should be_nil
    value(source, "Mixin::SEG").should be_nil
  end

  it "evaluates right-hand sides in the nesting they were written in" do
    source = <<-'RUBY'
      ROOT = 'other'
      module Paths
        ROOT = 'root'.freeze
        MAJOR = :'2'
        JOINED = "#{ROOT}/v#{MAJOR}" + ('/' + Deep::SYM.to_s)
        module Deep; SYM = :sym; end
      end
      RUBY
    value(source, "Paths::JOINED").should eq("root/v2/sym")
    list = table({"a.rb" => "A = 'x'\nLIST = ['p', A].freeze\nMIX = [A, ENV['B']]\nCUT = %w[p q]\nCUT.shift\nSET = %w[p q]\nSET[0] = 'z'\nIN = %w[p q]\nIN.first << 'z'"})
    list.evaluate("LIST", [] of String, "r.rb").items.should eq(%w[p x])
    %w[CUT SET IN].each { |name| list.evaluate(name, [] of String, "r.rb").items.should be_nil }
    list.evaluate("MIX", [] of String, "r.rb").items.should be_nil
  end

  it "gives no value to what is not certain" do
    {
      "X = 'a' if ENV['Y']", "if y\n  X = 'a'\nend", "X ||= 'a'", "X, Z = 'a', 'b'", "X = ENV.fetch('Y', 'a')",
      "X = 'a'\nX = 'b'", "X = 'a'\nX << 'b'", "X = /a/", "X = Y ? 'a' : 'b'", "X = \"a\#{ENV['Y']}\"",
      "X = Y\nY = X", "X = 'a'\nX[0] = 'b'", "X = 'a'\nt = X\nt << 'b'", "X = 'a'\nt = u = 1\nt ||= X\nu = t\nu.concat('b')",
      "X = 'a'\nX.tap { |s| s << 'b' }", "X = 'a'\n@s = X\n@s << 'b'", "X = 'a'\ndef add(s); s << 'b'; end\nadd(X)",
      "X = \"\#{X}\#{X}\"", "X = 'a' + 1.to_s(2)",
    }.each { |source| value(source, "X").should be_nil }
    doubled = "D0 = '#{"a" * 40}'\n" + (1..30).join('\n') { |i| "D#{i} = \"\#{D#{i - 1}}\#{D#{i - 1}}\"" }
    value(doubled, "D1").should eq("a" * 80)
    value(doubled, "D30").should be_nil
    value("X = [#{(["'a'"] * 51).join(",")}]", "X").should be_nil
  end

  it "prefers the referencing file and refuses a conflict between others" do
    constants = table({"one.rb" => "module P; A = 'one'; B = 'b'; end", "two.rb" => "module P; A = 'two'; B = 'b'; end"})
    constants.evaluate("P::A", [] of String, "one.rb").text.should eq("one")
    constants.evaluate("P::A", [] of String, "route.rb").text.should eq("{A}")
    constants.evaluate("P::B", [] of String, "route.rb").text.should eq("b")
  end

  it "does not mix same-named classes of two apps" do
    constants = table({
      "app1/api.rb"  => "class API; PREFIX = 'one'; end",
      "app2/api.rb"  => "class API < Base; end",
      "app2/base.rb" => "class Base; PREFIX = 'two'; end",
    })
    constants.evaluate("PREFIX", ["API"], "app1/api.rb").text.should eq("one")
    constants.evaluate("PREFIX", ["API"], "app2/api.rb").text.should eq("{PREFIX}")
  end

  it "does not let another app's enclosing module outrank a nearer constant" do
    constants = table({
      "app1/api.rb"    => "module Shop; SEG = 'one'; end",
      "app2/api.rb"    => "SEG = 'two'\nmodule Shop; class B; end; end",
      "app3/config.rb" => "SEG = 'two'",
      "lib/paths.rb"   => "KEY = 'top'\nmodule Shop; KEY = 'shop'; end",
    })
    read = ->(name : String, path : String) { constants.evaluate(name, ["Shop::B", "Shop"], path).text }
    read.call("SEG", "app1/api.rb").should eq("one")
    read.call("SEG", "app1/other.rb").should eq("{SEG}")
    read.call("SEG", "app2/api.rb").should eq("{SEG}")
    read.call("SEG", "app3/api.rb").should eq("{SEG}")
    read.call("KEY", "app2/api.rb").should eq("shop")
  end

  it "knows nil, and a change made through an alias" do
    value("X = nil", "X").should eq("")
    value("X = nil if ENV['Y']", "X").should be_nil
    value("X = 'one'\nT = X", "X").should eq("one")
    value("X = 'one'\nt = X.dup\nt << '-more'", "X").should eq("one")
    value("X = 'one'\nT = X\nT << '-more'", "X").should be_nil
    value("X = 'one'\nT = X\nmodule M; U = T.to_s; U.concat('-more'); end", "X").should be_nil
    value("X = Y\nY = X\nY << 'a'", "X").should be_nil
  end

  it "keeps placeholders for the unknown parts of a path" do
    constants = table({"a.rb" => "A = 'known'"})
    read = ->(text : String) { constants.evaluate(text, [] of String, "a.rb").text }
    read.call("\"\#{A}/\#{Gone::B}/\#{id}\"").should eq("known/{B}/\#{id}")
    read.call("A + '/' + Gone::B").should eq("known/{B}")
    read.call("ENV['X']").should eq("{ENV}")
  end

  it "names the files worth parsing" do
    pattern = Noir::RubyConstantTable.search_pattern(Noir::RubyConstantTable.search_names("Paths::ADMIN"))
    {"ADMIN = 'x'", "ADMIN ||= 1", "ADMIN << 'x'", "ADMIN, B = 1, 2", "t = Paths::ADMIN", "ADMIN[0] = 'x'", "ADMIN.tap { |a| a << 1 }", "class Paths < Base"}.each(&.matches?(pattern).should(be_true))
    {"get ADMIN do", "ADMIN == 1", "{ ADMIN => 1 }", "MY_ADMIN = 1", "module App::Paths", "module Paths::Other"}.each(&.matches?(pattern).should(be_false))
    constants = table({"a.rb" => "ADMIN = Root::BASE\nclass Child < Parent; end"})
    constants.dependencies(Set{"ADMIN", "Child"}).should eq(Set{"Root::", "BASE", "Parent"})
    Noir::RubyConstantTable.search_names("\"Text/\#{A::B}/More\" + 'Quoted'").should eq(%w[A:: B])
  end
end
