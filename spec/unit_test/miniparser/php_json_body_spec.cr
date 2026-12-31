require "spec"
require "../../../src/miniparsers/php_json_body"

private def php_body_keys(source : String)
  parser = Noir::PhpBlockParser.new(source, php_mode: true)
  Noir::PhpJsonBody.new(parser).keys(parser.lexer.without_comments(keep_docblocks: false))
end

describe Noir::PhpJsonBody do
  it "limits reads to the lifetime of each decoded value" do
    php_body_keys(<<-PHP).should eq(%w[id name after])
      echo $data['before'];
      $data = json_decode(file_get_contents('php://input'), true);
      echo $data['id'];
      $data = [];
      echo $data['local'];
      $data = json_decode(file_get_contents('php://input'));
      echo $data->name;
      $data = json_decode($config);
      echo $data->config;
      $data = json_decode(file_get_contents('php://input'));
      echo $data->after;
      unset($data);
      echo $data->gone;
      PHP
  end

  it "tracks copied arrays and objects independently of their original variables" do
    php_body_keys(<<-PHP).should eq(%w[first second nested])
      $data = json_decode(file_get_contents('php://input'), true);
      $a = $data;
      $b = $a;
      $data = loadConfig();
      echo $b['first'], $data['wrong'];
      $obj = json_decode(file_get_contents('php://input'));
      $copy = $obj;
      echo $copy?->second;
      $obj = $obj->nested;
      echo $obj->child;
      PHP
  end

  it "propagates raw bytes through aliases and trim calls until overwritten" do
    php_body_keys(<<-PHP).should eq(%w[kept trimmed left right])
      $raw = file_get_contents('php://input');
      $backup = $raw;
      $raw = $config;
      $x = json_decode($raw);
      echo $x->ignored;
      $data = json_decode($backup);
      echo $data->kept;
      echo json_decode(trim($backup))->trimmed;
      $clean = ltrim($backup);
      echo json_decode($clean)->left;
      echo json_decode(json: rtrim(string: $backup))->right;
      PHP
  end

  it "keeps parameters and locals separate across functions, methods and closures" do
    php_body_keys(<<-PHP).should eq(%w[inside actual])
      $data = json_decode(file_get_contents('php://input'));
      function render($data) { echo $data->param; }
      function other() { echo $data->local; }
      $show = function () { echo $data->uncaptured; };
      class Controller {
          function parse() {
              $obj = json_decode(file_get_contents('php://input'));
              echo $obj->inside;
          }
          function show() { echo $obj->sibling; }
      }
      echo $obj->outside, $data->actual;
      PHP
  end

  it "follows explicit and implicit captures without leaking local writes" do
    php_body_keys(<<-PHP).should eq(%w[outer captured implicit final])
      $data = json_decode(file_get_contents('php://input'));
      echo $data->outer;
      $read = function () use ($data) {
          echo $data->captured;
          $data = local();
          echo $data->ignored;
      };
      $implicit = fn () => $data->implicit;
      $shadow = fn ($data) => $data->ignored;
      echo $data->final;
      PHP
  end

  it "isolates raw stream aliases across code units" do
    php_body_keys(<<-PHP).should eq(["inside"])
      $raw = file_get_contents('php://input');
      function render($raw) { echo json_decode($raw)->local; }
      $read = function () use ($raw) { echo json_decode($raw)->inside; };
      PHP
  end

  it "recognizes inline access without treating the selected child as another root" do
    php_body_keys(<<-PHP).should eq(%w[profile account field])
      $part = json_decode(file_get_contents('php://input'), true)['profile'];
      echo $part['email'];
      $item = json_decode(file_get_contents('php://input'))->account;
      echo $item->name;
      echo json_decode(file_get_contents('php://input'))?->field;
      PHP
  end

  it "accepts parentheses, casts, comments and a null coalescing default" do
    php_body_keys(<<-PHP).should eq(%w[first second third])
      $data = (array) json_decode((file_get_contents('php://input')));
      echo $data['first'];
      $obj = ( /* 요청 */ json_decode(file_get_contents('php://input')) );
      echo $obj->second;
      $fallback = json_decode(file_get_contents('php://input'), true) ?? [];
      echo $fallback['third'];
      PHP
  end

  it "reads literal braced properties and skips method calls and interpolated names" do
    php_body_keys(<<-PHP).should eq(["first-name", "x.y"])
      $obj = json_decode(file_get_contents('PHP://INPUT'));
      echo $obj->{'first-name'}, $obj?->{"x.y"}, $obj->{"$name"}, $obj->{'call'}();
      PHP
  end

  it "distinguishes handles from bytes and unrelated streams" do
    php_body_keys(<<-PHP).should eq(%w[one two])
      $handle = fopen('php://input', 'rb');
      echo json_decode($handle)->handle;
      $obj = json_decode(stream_get_contents($handle));
      echo $obj->one;
      echo json_decode(stream_get_contents(fopen('php://input', 'r')))->two;
      echo json_decode(stream_get_contents(fopen('config.json', 'r')))->config;
      PHP
  end

  it "does not propagate arbitrary transformations, comparisons or property assignments" do
    php_body_keys(<<-PHP).should be_empty
      $x = json_decode(strlen(file_get_contents('php://input')));
      $y = json_decode(file_get_contents('php://input')) === null;
      Config::$z = json_decode(file_get_contents('php://input'));
      echo $x->length, $y->comparison, $z->static;
      PHP
  end

  it "recognizes presence checks on a decoded root and its aliases" do
    php_body_keys(<<-PHP).should eq(%w[id name email 상태])
      $raw = file_get_contents('php://input');
      $data = json_decode($raw, true);
      $copy = $data;
      array_key_exists('id', $data);
      \\KEY_EXISTS(array: $copy, key: 'name');
      property_exists(property: 'email', object_or_class: json_decode($raw));
      array_key_exists(/* 키 */ '상태', (array) json_decode($raw));
      PHP
  end

  it "skips dynamic keys, nested checks and unrelated functions" do
    php_body_keys(<<-PHP).should eq(["parent"])
      $data = json_decode(file_get_contents('php://input'), true);
      key_exists('child', $data['parent']);
      array_key_exists("field_$id", $data);
      array_key_exists('prefix' . $id, $data);
      $service->array_key_exists('method', $data);
      Demo::key_exists('static', $data);
      Demo\\key_exists('namespaced', $data);
      $key_exists('variable', $data);
      function other($data) { return key_exists('local', $data); }
      $data = [];
      key_exists('stale', $data);
      PHP
  end

  it "ignores deletion targets while keeping nested reads and subsequent bindings" do
    php_body_keys(<<-PHP).should eq(%w[index saved fresh])
      $data = json_decode(file_get_contents('php://input'), true);
      unset($data['tmp'], $data['cache'][$data['index']]);
      $copy = $data;
      unset($local, $data);
      echo $data['stale'], $copy['saved'];
      $data = json_decode(file_get_contents('php://input'));
      unset($data->old);
      echo $data->fresh;
      PHP
  end

  it "distinguishes nested writes from comparisons and read-modify-write operations" do
    php_body_keys(<<-PHP).should eq(%w[index value count tag flag code meta])
      $data = json_decode(file_get_contents('php://input'), true);
      $data['local'][$data['index']] = $data['value'];
      $data['cache'][] = 1;
      $data['count']['n'] += 2;
      $data['tag']['name'] ??= 'default';
      echo $data['flag']['ok'] === true;
      $map = [$data['code']['id'] => true];
      $obj = json_decode(file_get_contents('php://input'));
      $obj->logs[] = 'entry';
      $obj->meta->{'generated'} = true;
      PHP
  end

  it "rejects comments, markup and embedded examples before building a call index" do
    lexer = Noir::PhpLexer.new(<<-PHP)
      <p>php://input</p>
      <?php
      // file_get_contents('php://input')
      echo 'file_get_contents("php://input")';
      PHP
    Noir::PhpJsonBody.stream_literal?(lexer).should be_false
  end
end

describe "PHP input expression regressions" do
  it "recognizes literal Unicode properties on decoded JSON" do
    php_body_keys(%q($data = json_decode(file_get_contents('php://input')); echo $data->검색; echo $data?->상태;)).should eq(["검색", "상태"])
  end
end

describe "PHP input expression regressions" do
  it "tracks decoded body aliases with Unicode variable names" do
    php_body_keys(%q($본문 = json_decode(file_get_contents('php://input')); $복사 = $본문; echo $복사->id;)).should eq(["id"])
  end
end

describe "PHP JSON flow regressions" do
  it "reads keys from grouped inline decode expressions" do
    php_body_keys(%q(echo ((json_decode(file_get_contents('php://input'))))->id; echo other(json_decode(file_get_contents('php://input')))->wrong;)).should eq(["id"])
  end
end

describe "PHP JSON flow regressions" do
  it "reads grouped decoded roots without confusing unrelated function results" do
    php_body_keys(%q($data = json_decode(file_get_contents('php://input')); echo ( $data )->name; echo (($data))['id']; echo other($data)->wrong;)).should eq(%w[name id])
  end
end

describe "PHP JSON flow regressions" do
  it "recognizes a complete static stream name and rejects dynamic suffixes" do
    php_body_keys(%q($raw = file_get_contents('php:' . '//input'); echo json_decode($raw)->id; echo json_decode(file_get_contents('php://input' . $suffix))->wrong;)).should eq(["id"])
  end
end

describe "PHP JSON flow regressions" do
  it "does not propagate request streams opened for writing" do
    php_body_keys(%q($bad = fopen('php://input', 'wb'); echo json_decode(stream_get_contents($bad))->wrong; $good = fopen('php://input', 'rb'); echo json_decode(stream_get_contents($good))->id;)).should eq(["id"])
  end
end

describe "PHP JSON flow regressions" do
  it "does not keep reading a closed request handle" do
    php_body_keys(%q($stream = fopen('php://input', 'r'); echo json_decode(stream_get_contents($stream))->before; fclose($stream); echo json_decode(stream_get_contents($stream))->after;)).should eq(["before"])
  end
end

describe "PHP JSON flow regressions" do
  it "recognizes escaped input stream names at the analysis relevance gate" do
    source = %q(<?php $data = json_decode(file_get_contents("php:\x2f\x2finput")); echo $data->id;)
    source.matches?(Noir::PhpJsonBody::CANDIDATE).should be_true
    Noir::PhpJsonBody.stream_literal?(Noir::PhpLexer.new(source)).should be_true
    php_body_keys(source.lchop("<?php ")).should eq(["id"])
  end
end

describe "PHP JSON flow regressions" do
  it "does not read a key used only to create a nested inline field" do
    php_body_keys(%q(json_decode(file_get_contents('php://input'))->local[] = 1; echo json_decode(file_get_contents('php://input'))->actual['id'];)).should eq(["actual"])
  end
end

describe "PHP JSON flow regressions" do
  it "follows JSON read with fread and fgets from request handles" do
    php_body_keys(%q($s = fopen('php://input', 'rb'); echo json_decode(fread($s, 4096))->chunk; echo json_decode(fgets(stream: $s))->line; echo json_decode(fread($other, 10))->wrong;)).should eq(%w[chunk line])
  end
end

describe "PHP JSON flow regressions" do
  it "captures Unicode body variables and respects Unicode parameters" do
    php_body_keys(%q($본문 = json_decode(file_get_contents('php://input')); $fn = function () use ($본문) { echo $본문->captured; }; $arrow = fn ($본문) => $본문->shadowed; $good = fn () => $본문->implicit;)).should eq(%w[captured implicit])
  end
end

describe "PHP JSON flow regressions" do
  it "folds complete constant JSON keys and refuses dynamic suffixes" do
    php_body_keys(%q($data = json_decode(file_get_contents('php://input'), true); echo $data['first' . 'Name']; echo $data->{'user' . 'Id'}; echo $data['prefix' . $id];)).should eq(%w[firstName userId])
  end
end
