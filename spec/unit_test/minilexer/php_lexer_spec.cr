require "../../spec_helper"
require "../../../src/minilexers/php_lexer"

describe Noir::PhpLexer do
  it "keeps the masked buffer aligned with the source length" do
    src = "Route::get('a'); /* x */ $y = <<<EOT\nhi\nEOT;\n"
    lex = Noir::PhpLexer.new(src, php_mode: true)
    lex.masked.size.should eq(src.size)
  end

  describe "#matching_delimiter" do
    it "matches a closing brace, ignoring braces inside strings and comments" do
      src = %(function () { $a = "}"; /* } */ $b = 1; })
      lex = Noir::PhpLexer.new(src, php_mode: true)
      open = src.index!('{')
      lex.matching_delimiter(open).should eq(src.rindex!('}'))
    end

    it "ignores braces, semicolons and quotes inside a heredoc body" do
      src = <<-PHP
        function () {
          $sql = <<<SQL
            { "quote'd"; } not real code
          SQL;
          return 1;
        }
        PHP
      lex = Noir::PhpLexer.new(src, php_mode: true)
      open = src.index!('{')
      lex.matching_delimiter(open).should eq(src.rindex!('}'))
    end

    it "matches parentheses across nested calls" do
      src = %(group(function () { get("/x", fn($r) => 1); }))
      lex = Noir::PhpLexer.new(src, php_mode: true)
      open = src.index!('(')
      lex.matching_delimiter(open).should eq(src.size - 1)
    end
  end

  describe "#statement_end" do
    it "ends at the top-level semicolon past nested parens and strings" do
      src = %(Route::get("/x;y", [A::class, "m;n"]); next();)
      lex = Noir::PhpLexer.new(src, php_mode: true)
      stop = lex.statement_end(0)
      src[stop - 1].should eq(';')
      src[0...stop].should eq(%(Route::get("/x;y", [A::class, "m;n"]);))
    end

    it "treats the semicolon after a heredoc terminator as the statement end" do
      src = "$x = <<<EOT\n a; b; {}\nEOT;\nnext();"
      lex = Noir::PhpLexer.new(src, php_mode: true)
      stop = lex.statement_end(0)
      src[0...stop].should end_with("EOT;")
    end
  end

  describe "#in_code? / #skip_ranges" do
    it "masks single/double strings, line and block comments" do
      src = <<-PHP
        $a = 'Route::get("/s")';
        // Route::get("/c")
        /* Route::get("/b") */
        Route::get("/real");
        PHP
      lex = Noir::PhpLexer.new(src, php_mode: true)
      lex.in_code?(src.index!("/s")).should be_false
      lex.in_code?(src.index!("/c")).should be_false
      lex.in_code?(src.index!("/b")).should be_false
      # The trailing `;` of the real, unmasked call is code.
      lex.in_code?(src.rindex!(';')).should be_true
    end

    it "masks heredoc and nowdoc bodies" do
      src = "$h = <<<EOT\nRoute::get('/hd')\nEOT;\n$n = <<<'EON'\nRoute::get('/nd')\nEON;\n"
      lex = Noir::PhpLexer.new(src, php_mode: true)
      lex.in_code?(src.index!("/hd")).should be_false
      lex.in_code?(src.index!("/nd")).should be_false
    end

    it "treats a PHP 8 attribute as code, not a # comment" do
      src = "#[Route('/p', methods: ['GET'])]\nfunction h() {}\n# real comment\n"
      lex = Noir::PhpLexer.new(src, php_mode: true)
      # `methods` is a bareword inside the attribute -> code.
      lex.in_code?(src.index!("methods")).should be_true
      # a genuine `#` line comment is masked.
      lex.in_code?(src.index!("real comment")).should be_false
    end

    it "agrees with a linear span scan at every position" do
      src = "<p>it's</p><?php $a = 'x'; // c\n/* b */ $b = \"y\"; ?>tail<?= 'z' ?>"
      lex = Noir::PhpLexer.new(src)
      (-1..src.size).each do |pos|
        linear = 0 <= pos < src.size && lex.spans.none? { |(_, s, e)| s <= pos < e }
        lex.in_code?(pos).should eq(linear)
      end
    end
  end

  describe "masking edge cases" do
    it "does not let `/*/` self-close the block comment" do
      # `/*/` is an OPEN comment, not a complete one — the route inside must
      # stay masked rather than leaking as code after a phantom close.
      src = "/*/ Route::get('/leak') */ ok();"
      lex = Noir::PhpLexer.new(src, php_mode: true)
      lex.in_code?(src.index!("Route")).should be_false
      lex.in_code?(src.index!("ok")).should be_true
    end

    it "masks heredoc bodies under LF, CRLF and bare-CR line endings" do
      {"\n", "\r\n", "\r"}.each do |nl|
        src = "$h = <<<EOT#{nl}Route::get('/x')#{nl}EOT;#{nl}done();"
        lex = Noir::PhpLexer.new(src, php_mode: true)
        lex.masked.size.should eq(src.size)
        lex.in_code?(src.index!("Route::get")).should be_false
        lex.in_code?(src.index!("done")).should be_true
      end
    end

    it "does not treat a digit-leading `<<<` label as a heredoc" do
      src = "$x = 1 <<<3;"
      lex = Noir::PhpLexer.new(src, php_mode: true)
      lex.skip_ranges.should eq([] of Range(Int32, Int32))
    end
  end

  # A `.php` file is HTML with islands of code in it. Everything outside
  # `<?php … ?>` is literal output: lexing it as code let one apostrophe in
  # prose open a string that masked the rest of the file, so every route
  # declared below it disappeared.
  describe "inline HTML mode" do
    it "does not let an apostrophe in leading HTML mask the code below it" do
      src = <<-PHP
        <h1>Today's report</h1>
        <?php
        Route::get('/one', 'C@a');
        Route::post('/two', 'C@b');
        PHP
      lex = Noir::PhpLexer.new(src)
      lex.masked.size.should eq(src.size)
      lex.in_code?(src.index!("Route::get")).should be_true
      lex.in_code?(src.index!("Route::post")).should be_true
      # The prose itself is inert.
      lex.in_code?(src.index!("Today")).should be_false
    end

    it "returns to HTML mode at `?>` and back to code at the next open tag" do
      src = <<-PHP
        <?php Route::get('/before', 'C@a'); ?>
        <p>Today's report</p>
        <?php Route::get('/after', 'C@b');
        PHP
      lex = Noir::PhpLexer.new(src)
      lex.in_code?(src.index!("/before")).should be_false # a string, still masked
      lex.in_code?(src.index!("'/after'")).should be_false
      lex.in_code?(src.index!("Route::get('/after'")).should be_true
      lex.in_code?(src.index!("report")).should be_false
      lex.in_code?(src.index!("Route::get('/before'")).should be_true
    end

    it "opens code on the `<?=` short echo tag" do
      src = "<h1>it's here</h1>\n<?= route('/x') ?>\n<p>and's here</p>\n"
      lex = Noir::PhpLexer.new(src)
      lex.in_code?(src.index!("route")).should be_true
      lex.in_code?(src.index!("h1")).should be_false
    end

    it "keeps PHP mode when `?>` is written inside a string or a block comment" do
      src = <<-PHP
        <?php
        $close = '?>';
        /* ?> */
        Route::get('/still-code', 'C@a');
        PHP
      lex = Noir::PhpLexer.new(src)
      lex.in_code?(src.index!("Route::get")).should be_true
    end

    it "closes PHP mode when `?>` ends a one-line `//` or `#` comment" do
      {"//", "#"}.each do |marker|
        src = "<?php #{marker} note ?>\n<p>Today's report</p>\n<?php Route::get('/x', 'C@a');"
        lex = Noir::PhpLexer.new(src)
        lex.masked.size.should eq(src.size)
        lex.in_code?(src.index!("report")).should be_false
        lex.in_code?(src.index!("Route::get")).should be_true
      end
    end

    it "masks the whole of a file that never opens PHP" do
      src = "<h1>Today's report</h1>\n<p>No code here; just { markup }.</p>\n"
      lex = Noir::PhpLexer.new(src)
      lex.masked.size.should eq(src.size)
      lex.masked.all?(&.ascii_whitespace?).should be_true
      lex.in_code?(0).should be_false
      lex.masked.should_not contain('{')
    end

    it "does not open PHP on an XML processing instruction" do
      src = "<?xml version=\"1.0\"?>\n<note>it's inert</note>\n"
      Noir::PhpLexer.new(src).masked.all?(&.ascii_whitespace?).should be_true
    end

    it "lexes to EOF when the final PHP block is never closed" do
      src = "<p>hi</p>\n<?php Route::get('/tail', 'C@a');"
      lex = Noir::PhpLexer.new(src)
      lex.masked.size.should eq(src.size)
      lex.in_code?(src.rindex!(';')).should be_true
    end

    it "preserves line numbers across a large HTML header" do
      header = Array.new(20) { |i| "<p>Line #{i + 1}: it's fine</p>" }.join("\n")
      src = "#{header}\n<?php\nRoute::get('/x', 'C@a');\n"
      lex = Noir::PhpLexer.new(src)
      lex.masked.size.should eq(src.size)
      # 20 header lines, `<?php` on 21, the route on 22.
      lex.masked.join.lines[21].should start_with("Route::get")
    end

    it "does not start a heredoc or a comment from markup outside PHP" do
      src = "<p>a << b <<<EOT and // and /* never closed</p>\n<?php Route::get('/y', 'C@a');\n"
      lex = Noir::PhpLexer.new(src)
      lex.masked.size.should eq(src.size)
      lex.in_code?(src.index!("Route::get")).should be_true
    end
  end

  it "keeps original text and character ranges independent of the in-place mask" do
    ["text", "입력"].each do |word|
      src = "<?php /* #{word} */\r\necho '#{word}'; // note\r\n"
      lexer = Noir::PhpLexer.new(src)
      lexer.source(0...src.size).should eq(src)
      start = src.index!("'#{word}'")
      stop = start + word.size + 2
      lexer.masked[start...stop].all?(&.whitespace?).should be_true
      lexer.source(start...stop).should eq("'#{word}'")
      lexer.without_comments.should eq("<?php " + " " * (word.size + 6) + "\r\necho '#{word}';        \r\n")
    end
  end

  describe "#without_comments" do
    it "blanks comments but keeps strings, attributes, docblocks and offsets" do
      src = <<-PHP
        <?php
        // $app->get('/dead');
        # $app->get('/hash');
        /* $app->get('/block'); */
        /** @Route("/doc") */
        #[Route('/attr')]
        $app->get('http://x//y', 'C@a'); /*/ still a comment */
        PHP
      out = Noir::PhpLexer.new(src).without_comments
      out.size.should eq(src.size)
      out.lines.size.should eq(src.lines.size)
      out.should_not contain("/dead")
      out.should_not contain("/hash")
      out.should_not contain("/block")
      out.should_not contain("still a comment")
      out.should contain(%(/** @Route("/doc") */))
      out.should contain("#[Route('/attr')]")
      out.index!("$app->get('http://x//y'").should eq(src.index!("$app->get('http://x//y'"))
    end
  end

  it "ends both line comments at CR without consuming either part of CRLF" do
    {"//", "#"}.each do |marker|
      {"\r", "\r\n"}.each do |newline|
        comment = "#{marker} 설명"
        src = "#{comment}#{newline}#[Example] visible();"
        lexer = Noir::PhpLexer.new(src, php_mode: true)
        lexer.spans.should eq([{:comment, 0, comment.size}])
        lexer.masked.join.should eq(" " * comment.size + newline + "#[Example] visible();")
      end
    end
  end

  it "requires a boundary on long tags and still accepts legacy short tags" do
    src = "<?phpinfo(); ?><?PhP_suffix(); ?><? old(); ?><?PHP ok();"
    lexer = Noir::PhpLexer.new(src)
    lexer.in_code?(src.index!("phpinfo")).should be_false
    lexer.in_code?(src.index!("suffix")).should be_false
    lexer.in_code?(src.index!("old")).should be_true
    lexer.in_code?(src.index!("ok")).should be_true
  end

  it "keeps command text opaque through escapes and embedded PHP markers" do
    token = %q(`a\` ?> /* foo */ it's // hidden()`)
    lexer = Noir::PhpLexer.new(token + "; ok();", php_mode: true)
    lexer.spans.should eq([{:command, 0, token.size}])
    lexer.literal?(token.size - 1).should be_true
    lexer.in_code?(token.size).should be_true
    lexer.without_comments.should eq(token + "; ok();")
  end

  it "preserves CR and LF in all masked token kinds" do
    src = "/*\r*/ 'a\rb' \"a\r\nb\" `가\r\n나`"
    lexer = Noir::PhpLexer.new(src, php_mode: true)
    lexer.masked.join.should eq(src.gsub(/[^\r\n]/, ' '))
  end

  it "keeps a single span across braced interpolation and nested strings" do
    {
      %q("{$a["hidden()"]}"),
      %q("${a["?>"]}"),
      %q("{$a->{"bad()"}}"),
      %q("{$a["{$b["inner()"]}"]}"),
      %q("{$a[/* " */ "bad()"]}"),
      %q(`{$a["`bad()`"]}`),
      "\"{$a[// \"\r\"bad()\"]}\"",
    }.each do |token|
      src = token + "; ok();"
      lexer = Noir::PhpLexer.new(src, php_mode: true)
      lexer.skip_ranges.should eq([0..(token.size - 1)])
      lexer.without_comments.should eq(src)
      lexer.masked.join.should end_with("; ok();")
    end
  end

  it "does not recurse or expose text inside truncated nested expressions" do
    src = %q("{$a[) * 5000 + "`hidden()"
    lexer = Noir::PhpLexer.new(src, php_mode: true)
    lexer.skip_ranges.should eq([0..(src.size - 1)])
  end

  describe "nested literal boundaries" do
    it "keeps label-shaped lines inside interpolated expressions" do
      {
        %q({$a["a) + "\nOUT\n" + %q(b"]}),
        %q({$a[/*) + "\nOUT\n" + %q(*/ 1]}),
        %q({$a['a) + "\nOUT\n" + %q(b']}),
        %q({$a[<<<IN) + "\nOUT\nIN\n]}",
        %q({$a[<<<'OUT') + "\nvalue\nOUT\n]}",
      }.each do |expr|
        {"\n", "\r\n", "\r"}.each do |nl|
          token = "<<<OUT\n#{expr}\nOUT".gsub("\n", nl)
          lex = Noir::PhpLexer.new(token + "; next();", php_mode: true)
          lex.spans.should eq([{:heredoc, 0, token.size}])
          lex.masked.join.should eq(token.gsub(/[^\r\n]/, ' ') + "; next();")
        end
      end
    end

    it "resumes the enclosing string after a nested nowdoc" do
      token = "\"{$a[<<<'끝'\n}\" /*\n끝\n]} after\""
      lex = Noir::PhpLexer.new(token + "; done();", php_mode: true)
      lex.spans.should eq([{:string, 0, token.size}])
      lex.in_code?(token.size).should be_true
    end

    it "does not open an expression for nowdoc text or an escaped interpolation" do
      {"<<<'LABEL'\n{$a[", "<<<LABEL\n\\{$a[", "<<<LABEL\nvalue\\"}.each do |body|
        token = body + "\r\nLABEL"
        lex = Noir::PhpLexer.new(token + "; rest();", php_mode: true)
        lex.spans.should eq([{:heredoc, 0, token.size}])
      end
    end

    it "handles deeply nested heredocs iteratively and keeps truncated input bounded" do
      prefix = "<<<OUT\n{$a[" * 3000
      token = prefix + "0" + "]}\nOUT\n" * 3000
      lex = Noir::PhpLexer.new(token, php_mode: true)
      lex.spans.should eq([{:heredoc, 0, token.size - 1}])
      truncated = Noir::PhpLexer.new(prefix, php_mode: true)
      truncated.spans.should eq([{:heredoc, 0, prefix.size}])
    end

    it "rejects trailing blanks after an opening label without masking the next line" do
      {"NAME", "'NAME'", "\"NAME\""}.each do |label|
        {" ", "\t"}.each do |blank|
          src = "<<< #{label}#{blank}\nvisible();"
          lex = Noir::PhpLexer.new(src, php_mode: true)
          lex.in_code?(src.index!("visible")).should be_true
          lex.spans.any? { |kind, _, _| kind == :heredoc }.should be_false
        end
      end
    end
  end

  it "only preserves docblocks introduced by PHP whitespace" do
    {" ", "\t", "\r", "\n"}.each do |ch|
      src = "/**#{ch}keep */"
      Noir::PhpLexer.new(src, php_mode: true).without_comments.should eq(src)
    end
    {"\v", "\f", "\u00a0", "\u3000"}.each do |ch|
      src = "/**#{ch}blank */"
      lex = Noir::PhpLexer.new(src, php_mode: true)
      lex.without_comments.should eq(" " * src.size)
      lex.prelude(1, src.size - 1).should eq(" " * (src.size - 2))
    end
  end

  it "distinguishes multi-byte heredoc labels from longer identifiers" do
    src = "<<<'끝'\n끝말();\n  끝; done();"
    lexer = Noir::PhpLexer.new(src, php_mode: true)
    lexer.in_code?(src.index!("끝말")).should be_false
    lexer.in_code?(src.index!("done")).should be_true
  end

  it "reuses unmodified source and removes docblocks on request" do
    src = "<?php /** 설명 */ echo '한글';"
    lexer = Noir::PhpLexer.new(src)
    lexer.without_comments.should be(src)
    lexer.without_comments(keep_docblocks: false).should eq("<?php " + " " * 9 + " echo '한글';")
  end
end

describe "PHP source slices" do
  it "matches the comment-free source even for ranges ending inside comments" do
    src = "x/* 설명 */ '# tag' /** doc */ // note\r\ny"
    lexer = Noir::PhpLexer.new(src, php_mode: true)
    text = lexer.without_comments
    (0..src.size).each do |start|
      (start..src.size).each do |stop|
        lexer.prelude(start, stop).should eq(text[start...stop])
      end
    end
  end

  it "answers line queries out of order, including a trailing bare CR" do
    src = "a\r// c\r\nb\nc\r"
    lexer = Noir::PhpLexer.new(src, php_mode: true)
    lexer.line_at(src.size).should eq(5)
    lexer.line_at(0).should eq(1)
    lexer.line_at(src.index!('b')).should eq(3)
  end
end
