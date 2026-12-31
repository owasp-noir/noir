require "spec"
require "../../../src/miniparsers/php_input"

private class PhpInputReader
  include Noir::PhpInput

  def keys(content : String)
    lexer = Noir::PhpLexer.new(content, php_mode: true)
    code = lexer.without_comments(keep_docblocks: false)
    keys = [] of Tuple(String, String)
    each_superglobal_read(code, lexer) { |source, name| keys << {source, name} }
    keys
  end
end

describe Noir::PhpInput do
  it "matches literal presence checks on whole superglobals" do
    source = <<-PHP
      \\ARRAY_KEY_EXISTS('page', $_GET);
      key_exists(array: $_POST, key: 'submit');
      array_key_exists('avatar', $GLOBALS['_FILES']);
      array_key_exists('name', $_GET['profile']);
      PHP
    PhpInputReader.new.keys(source).should eq([
      {"GET", "page"}, {"POST", "submit"}, {"FILES", "avatar"}, {"GET", "profile"},
    ])
  end

  it "extracts only the top-level named filter definitions" do
    source = <<-PHP
      filter_input_array(options: [
        'limit' => ['filter' => FILTER_VALIDATE_INT, 'options' => ['default' => 10]],
        'sort' => FILTER_DEFAULT,
        'part' . $id => FILTER_DEFAULT,
        "$field" => FILTER_DEFAULT,
        $key => FILTER_DEFAULT,
      ], type: INPUT_GET);
      FILTER_INPUT_ARRAY(INPUT_COOKIE, array('mode' => FILTER_DEFAULT));
      filter_input_array(INPUT_POST, $options);
      filter_input_array(INPUT_ENV, ['ignore' => 1]);
      PHP
    PhpInputReader.new.keys(source).should eq([
      {"GET", "limit"}, {"GET", "sort"}, {"COOKIE", "mode"},
    ])
  end

  it "ignores lookalike calls, comments and interpolated keys" do
    source = <<-'PHP'
      // array_key_exists('old', $_POST);
      echo 'key_exists("demo", $_FILES)';
      $obj->key_exists('field', $_GET);
      Other::array_key_exists('other', $_GET);
      Demo\filter_input_array(INPUT_GET, ['custom' => 1]);
      $key_exists('dynamic', $_POST);
      key_exists("x.$id", $_GET);
      key_exists('prefix' . $key, $_COOKIE);
      PHP
    PhpInputReader.new.keys(source).should be_empty
  end

  it "skips writes through subscripts but retains independent index reads and updates" do
    source = <<-PHP
      $_POST['created'][] = 1;
      $_POST['profile']['address'][$_GET['idx']] = 2;
      $GLOBALS['_COOKIE']['generated'] = 'test';
      $_GET['stats']['count'] += 1;
      $_POST['flags']['new'] ??= 1;
      $same = $_POST['items'][0] === 1;
      $map = [$_GET['labels']['key'] => 1];
      PHP
    PhpInputReader.new.keys(source).should eq([
      {"GET", "idx"}, {"GET", "stats"}, {"POST", "flags"}, {"POST", "items"}, {"GET", "labels"},
    ])
  end

  it "distinguishes deleted keys from the inputs used to select them" do
    source = <<-PHP
      UNSET($_POST['gone'], $_COOKIE['old'], $_GET['temp'][$_GET['which']]);
      unset($GLOBALS['_POST']['unused']);
      unset($local[$_GET['keep']]);
      $unset($_GET['value']);
      PHP
    PhpInputReader.new.keys(source).should eq([{"GET", "which"}, {"GET", "keep"}, {"GET", "value"}])
  end

  it "preserves character offsets across UTF-8 comments, strings and CRLF" do
    source = <<-PHP
      /* 한글 설명 */ echo $GLOBALS['_GET']['검색'];
      echo '$_POST["fake"]'; // 例
      key_exists('세션', $_COOKIE);
      echo filter_input(INPUT_GET, '전체');
      PHP
    PhpInputReader.new.keys(source.gsub("\n", "\r\n")).should eq([
      {"COOKIE", "세션"}, {"GET", "검색"}, {"GET", "전체"},
    ])
  end
end

describe "PHP static value regressions" do
  it "decodes PHP control, hex and Unicode escapes in input keys" do
    PhpInputReader.new.keys(%q($_GET["\x70age"]; $_POST["\u{61}uthor"]; filter_input(INPUT_GET, "sort\x2Dby");)).should eq([
      {"GET", "page"}, {"POST", "author"}, {"GET", "sort-by"},
    ])
  end
end

describe "PHP static value regressions" do
  it "retains empty keys read directly and through presence checks" do
    PhpInputReader.new.keys(%q($_GET['']; key_exists('', $_POST); filter_input(INPUT_COOKIE, '');)).should eq([
      {"POST", ""}, {"GET", ""}, {"COOKIE", ""},
    ])
  end
end

describe "PHP input expression regressions" do
  it "reads presence checks on grouped superglobal roots" do
    PhpInputReader.new.keys(%q(key_exists('page', ($_GET)); array_key_exists(array: (($_POST)), key: 'name');)).should eq([
      {"GET", "page"}, {"POST", "name"},
    ])
  end
end

describe "PHP input expression regressions" do
  it "resolves filter names across reordered optional arguments" do
    PhpInputReader.new.keys(%q(filter_input(var_name: 'page', filter: FILTER_VALIDATE_INT, type: INPUT_GET); filter_has_var(var_name: 'sid', input_type: INPUT_COOKIE);)).should eq([
      {"GET", "page"}, {"COOKIE", "sid"},
    ])
  end
end

describe "PHP input expression regressions" do
  it "resolves grouped filter constants and quoted input arguments" do
    PhpInputReader.new.keys(%q(filter_input((INPUT_GET), ('page')); key_exists(('name'), $_POST); filter_input_array((INPUT_COOKIE), ['sid' => FILTER_DEFAULT]);)).should eq([
      {"POST", "name"}, {"COOKIE", "sid"}, {"GET", "page"},
    ])
  end
end

describe "PHP input expression regressions" do
  it "folds complete static key expressions while refusing dynamic pieces" do
    PhpInputReader.new.keys(%q(key_exists('user' . '_id', $_GET); filter_input(INPUT_POST, 'first' . 'Name'); key_exists('prefix' . $id, $_GET); key_exists("$key", $_POST);)).should eq([
      {"GET", "user_id"}, {"POST", "firstName"},
    ])
  end
end

describe "PHP input expression regressions" do
  it "reads binary-prefixed names in superglobals and filters" do
    PhpInputReader.new.keys(%q($_GET[b'page']; $_POST[B"name"]; filter_input(INPUT_COOKIE, b'sid');)).should eq([
      {"GET", "page"}, {"POST", "name"}, {"COOKIE", "sid"},
    ])
  end
end

describe "PHP input expression regressions" do
  it "reads concatenated superglobal keys without counting writes or deletions" do
    PhpInputReader.new.keys(%q(echo $_GET['user' . '_id']; $_POST['made' . '_up'] = 1; unset($_GET['tmp' . '_id']);)).should eq([{"GET", "user_id"}])
  end
end

describe "PHP input expression regressions" do
  it "reads grouped keys while retaining independent dynamic index reads" do
    PhpInputReader.new.keys(%q(echo $_GET[('page')]; $_POST[('write')] = 1; echo $_GET[($dynamic)];)).should eq([{"GET", "page"}])
  end
end

describe "PHP filter fast-path identity" do
  it "keeps global builtin reads separate from constructors and lookalikes" do
    source = %q(new filter_input(INPUT_GET, 'constructor'); Demo\filter_input(INPUT_GET, 'custom'); $filter_input(INPUT_GET, 'variable'); \filter_input(INPUT_GET, 'actual');)
    PhpInputReader.new.keys(source).should eq([{"GET", "actual"}])
  end
end

describe "PHP binary request key safety" do
  it "skips undecodable keys while retaining UTF-8 encoded names" do
    PhpInputReader.new.keys(%q($_GET["\xFF"]; $_POST["\xC3\xA9"];)).should eq([{"POST", "é"}])
  end
end

describe "PHP escaped multiline input keys" do
  it "keeps escaped newlines inside a complete quoted key" do
    source = <<-'PHP'
      echo $_GET["a\
      b"];
      PHP
    PhpInputReader.new.keys(source).should eq([{"GET", "a\\\nb"}])
  end
end
