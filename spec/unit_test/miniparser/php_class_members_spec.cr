require "spec"
require "../../../src/miniparsers/php_class_members"

private def php_public_members(source : String)
  parser = Noir::PhpBlockParser.new(source, php_mode: true)
  members = [] of Noir::PhpClassMembers::Member
  parser.declarations.each do |klass|
    Noir::PhpClassMembers.each(parser, klass) { |member| members << member }
  end
  members
end

describe Noir::PhpClassMembers do
  it "honors default visibility and skips private and protected members" do
    members = php_public_members(<<-PHP)
      class Item {
        var $label;
        static $count;
        function &value() {}
        final static function make() {}
        protected static function reset() {}
        private $internal;
      }
      PHP
    members.map(&.name).should eq(%w[label count value make])
    members.select(&.static).map(&.name).should eq(%w[count make])
  end

  it "reads interface, trait and enum methods with implicit visibility" do
    members = php_public_members(<<-PHP)
      interface Named { function name(); }
      trait Shared { function label() {} }
      ENUM State IMPLEMENTS Named { case Ready; function name() {} }
      PHP
    members.map(&.name).should eq(%w[name label name])
  end

  it "ends trait adaptations at the closing brace" do
    src = <<-PHP
      class Item {
        use A, B { A::foo insteadof B; B::foo as other; }
        #[Info('item')] public function read() {}
        use C { foo as private; }
        public $value;
      }
      PHP
    parser = Noir::PhpBlockParser.new(src, php_mode: true)
    klass = parser.declarations.first
    klass.children.first.attributes.map(&.name).should eq(["Info"])
    names = [] of String
    Noir::PhpClassMembers.each(parser, src.index!('{')) { |member| names << member.name }
    names.should eq(%w[read value])
  end

  it "keeps read visibility separate from PHP 8.4 setter visibility" do
    members = php_public_members(<<-PHP)
      class Item {
        private(set) string $name;
        public protected(set) int $size;
        protected private(set) string $internal;
        private int $hidden;
        PROTECTED(SET) string $notes;
      }
      PHP
    members.map(&.name).should eq(%w[name size notes])
  end

  it "inherits readonly on properties alone" do
    members = php_public_members("readonly class Item { public int $id; function key() {} }")
    members.map(&.readonly).should eq([true, false])
  end

  it "reads entire variable names and skips property hook bodies" do
    members = php_public_members(<<-PHP)
      class Item {
        public $name끝, $東京 = [1, 2], $é;
        public string $title { get => $this->raw; set { $tmp = $value; } }
        function write(#[Size(5)] (A&B)|C $변수, &$âge, ...$項目) {}
      }
      PHP
    members.map(&.name).should eq(%w[name끝 東京 é title write])
    members.last.args.should eq(%w[변수 âge 項目])
  end

  it "does not count variables in incomplete attributes and defaults as parameters" do
    members = php_public_members(<<-PHP)
      class Item {
        public function f(#[Example($noise)] $a = [$other], $b = $placeholder, ...$rest) {}
      }
      PHP
    members.first.args.should eq(%w[a b rest])
  end

  it "preserves docblocks, attributes and line numbers across classes" do
    src = "class A {\r/** 설명 */\r\npublic $a; }\nclass B {\r// fake\r#[Info('x')] function b() {} }"
    members = php_public_members(src)
    members.map(&.line).should eq([3, 6])
    members.map(&.prelude.strip).should eq(["/** 설명 */", "#[Info('x')]"])
  end
end
