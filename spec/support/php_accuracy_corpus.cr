require "../../src/miniparsers/php_input"
require "../../src/miniparsers/php_json_body"
require "../../src/miniparsers/php_names"
require "../../src/miniparsers/php_callee_extractor"

# Deliberately small, labeled regressions. These cases measure these syntax
# boundaries, rather than estimating precision or recall on real projects.
module Noir::PhpAccuracyCorpus
  extend self

  record Case, label : String, kind : Symbol, source : String, expected : Array(String)

  class InputReader
    include Noir::PhpInput

    def read(source : String) : Array(String)
      lexer = Noir::PhpLexer.new(source, php_mode: true)
      keys = [] of String
      each_superglobal_read(lexer.without_comments(keep_docblocks: false), lexer) do |kind, name|
        keys << "#{kind}:#{name}"
      end
      keys
    end
  end

  CASES = [
    Case.new("ordinary read and write", :input, %q(echo $_GET['existing']; $_POST['created'] = 1;), ["GET:existing"]),
    Case.new("hexadecimal input name", :input, %q(echo $_GET["\x70age"];), ["GET:page"]),
    Case.new("Unicode escaped input name", :input, %q(echo $_POST["\u{61}uthor"];), ["POST:author"]),
    Case.new("grouped input name", :input, %q(echo $_GET[('sort')];), ["GET:sort"]),
    Case.new("concatenated presence key", :input, %q(key_exists('user' . '_id', $_POST);), ["POST:user_id"]),
    Case.new("reordered filter options", :input, %q(filter_input(var_name: 'page', filter: FILTER_DEFAULT, type: INPUT_GET);), ["GET:page"]),
    Case.new("constructor lookalike", :input, %q(new filter_input(INPUT_GET, 'fake');), [] of String),
    Case.new("quoted input example", :input, %q(echo '$_GET["example"]';), [] of String),
    Case.new("empty input name", :input, %q(echo $_GET[''];), ["GET:"]),
    Case.new("grouped inline JSON", :json, %q(echo ((json_decode(file_get_contents('php://input'))))->id;), ["id"]),
    Case.new("grouped JSON alias", :json, %q($data = json_decode(file_get_contents('php://input')); echo ($data)->name;), ["name"]),
    Case.new("incremental input stream", :json, %q($s = fopen('php://input', 'r'); echo json_decode(fread($s, 4096))->id;), ["id"]),
    Case.new("closed input stream", :json, %q($s = fopen('php://input', 'r'); fclose($s); echo json_decode(stream_get_contents($s))->stale;), [] of String),
    Case.new("Unicode JSON variable", :json, %q($본문 = json_decode(file_get_contents('php://input')); echo $본문->id;), ["id"]),
    Case.new("compound JSON key", :json, %q($data = json_decode(file_get_contents('php://input')); echo $data->{'user' . 'Id'};), ["userId"]),
    Case.new("commented import override", :imports, "<?php\nuse App\\Route;\n/*\nuse Fake\\Route;\n*/", ["Route=App\\Route"]),
    Case.new("comma-separated imports", :imports, %q(<?php use App\One, App\Two;), ["One=App\\One", "Two=App\\Two"]),
    Case.new("uppercase function declaration", :callees, "FUNCTION Ghost() {}", [] of String),
    Case.new("nullsafe callee", :callees, %q($request?->query('q');), ["$request?->query"]),
    Case.new("Unicode callee", :callees, %q(검색Handler();), ["검색Handler"]),
    Case.new("callable reference", :callees, %q(helper(...);), [] of String),
  ]

  def actual(sample : Case) : Array(String)
    source = sample.source
    values = case sample.kind
             when :input
               InputReader.new.read(source)
             when :json
               parser = Noir::PhpBlockParser.new(source, php_mode: true)
               Noir::PhpJsonBody.new(parser).keys(parser.lexer.without_comments(keep_docblocks: false))
             when :imports
               Noir::PhpNames.imports(source).map { |name, target| "#{name}=#{target}" }
             when :callees
               Noir::PhpCalleeExtractor.callees_for_body(source, "index.php", 1).map(&.[0])
             else
               raise "Unknown corpus kind: #{sample.kind}"
             end
    values.uniq.sort!
  end
end
