require "../../spec_helper"
require "../../../src/miniparsers/dart_comments"

describe Noir::DartComments do
  it "strips nested block comments while preserving offsets and strings" do
    source = "final route = 'https://example.test/*literal*/'; /* outer /* nested */ end */ run();"
    stripped = Noir::DartComments.strip(source)

    stripped.size.should eq(source.size)
    stripped.should contain("'https://example.test/*literal*/'")
    stripped.should contain("run()")
    stripped.should_not contain("nested")
  end

  it "keeps comment markers inside triple quoted and raw strings" do
    source = <<-DART
      final docs = '''
        // not a comment
        /* not a block comment */
      ''';
      final raw = r'''/* still a string */''';
      run();
      DART

    stripped = Noir::DartComments.strip(source)
    stripped.should contain("// not a comment")
    stripped.should contain("/* still a string */")
    stripped.should contain("run()")
  end

  it "masks string contents without shifting character offsets" do
    source = "run('fake()', '''\nother fake()\n'''); // comment\nreal();"
    masked = Noir::DartComments.strip(source, mask_literals: true)

    masked.size.should eq(source.size)
    masked.count('\n').should eq(source.count('\n'))
    masked.should_not contain("fake")
    masked.should contain("run")
    masked.should contain("real")
  end

  it "distinguishes code tokens from matching text in strings" do
    source = "final sample = 'run()'; run();"
    code = Noir::DartComments.strip(source, mask_literals: true)
    source_chars = source.chars
    code_chars = code.chars
    matches = [] of Int32
    source.scan(/run\(\)/) { |match| matches << match.begin(0).not_nil! }

    matches.map { |index| Noir::DartComments.code_at?(source_chars, code_chars, index) }.should eq([false, true])
  end

  it "tracks nested quoted strings inside interpolation expressions" do
    source = <<-DART
      final sample = "${format("/*literal comment*/")}"; // trailing comment
      real();
      DART
    stripped = Noir::DartComments.strip(source)

    stripped.should contain(%q(${format("/*literal comment*/")}))
    stripped.should contain("real()")
    stripped.should_not contain("trailing comment")
  end
end
