require "../../spec_helper"
require "../../../src/analyzer/engines/perl_engine"

describe Noir::PerlSourceIndex do
  it "handles quoted heredoc labels with spaces, punctuation and UTF-8" do
    {"END TEXT", "file.txt", "끝", ""}.each do |label|
      source = "my $msg = << '#{label}';\r\nsub shadow { '눈' }\r\n#{label}\r\nsub live { 1 }"
      index = Analyzer::Perl::PerlEngine.source_index(source)
      index.named_subs.keys.should eq ["live"]
      statement = index.statements[index.named_subs["live"]]
      statement.row.should eq 4
      statement.start.should eq source.index("sub live")
    end
  end

  it "consumes queued bodies in declaration order without reading embedded directives" do
    source = <<-PERL
      my @notes = (<<\\A, <<~"B B", <<`C`);
      __END__
      A
        sub shadow { 0 }
        B B
      =pod
      C
      sub live { 1 }
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
    index.body(index.named_subs["live"]).should eq({" 1 ", 8})
  end

  it "keeps scanning strings and comments after a marker on the same line" do
    source = <<-PERL
      my @notes = (<<DOC, q{<<'FAKE'}); # <<'ALSO_FAKE'
      sub shadow { 0 }
      DOC
      sub live { 1 }
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
    index.statements.first.text.should contain("q{<<'FAKE'}")
  end

  it "requires the entire terminator line including trailing blanks to match" do
    source = "my $s = <<DOC;\nDOC  \nsub shadow { 0 }\nDOC\nsub live { 1 }"
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
    index.statements.last.row.should eq 5
  end

  it "ignores markers inside POD, regexes and quoted strings" do
    source = <<-PERL
      =pod
      <<'POD_TAG'
      =cut
      my $ok = $s =~ /<<'REGEX_TAG'/;
      my $quoted = q{<<'STRING_TAG'};
      sub live { 1 }
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
  end

  it "keeps shifts by a named constant when its name also appears on a later line" do
    source = "my $v = 1<<BITS; my $w = $n<<BITS;\nsub live { 1 }\nBITS\n;"
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
    index.statements.first.text.should eq "my $v = 1<<BITS;"
  end

  it "recognizes heredocs after output handles" do
    {"print $fh", "say {$fh}", "printf STDOUT"}.each do |output|
      source = "#{output} <<'TAG';\nsub shadow { 0 }\nTAG\nsub live { 1 }"
      index = Analyzer::Perl::PerlEngine.source_index(source)
      index.named_subs.keys.should eq ["live"]
    end
  end

  it "agrees with the callee extractor on multiline body positions" do
    source = <<-PERL
      sub live {
        my $s = << "END TEXT";
      } ' 한글
      END TEXT
        return 1;
      }
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source)
    body = Noir::PerlCalleeExtractor.named_sub_bodies(source, "example.pm")["live"]
    index.body(0).should eq({body[:body], body[:start_line]})
    body[:body].should contain("return 1;")
    body[:body].should_not contain("한글")
  end

  it "checks matches at character positions when the mask becomes ASCII" do
    {"q{한글 visible} visible", "my $변수 = 'visible'; visible"}.each do |source|
      matches = [] of Int32
      Noir::PerlSourceIndex::Expression.new(source).each_match(/visible/) { |m| matches << m.begin(0) }
      matches.should eq [source.rindex("visible")]
    end
  end

  it "reuses the original source for plain code and shifts" do
    source = "my $x = 1<<BITS;\n" * 1000
    text, code = Noir::PerlLiterals.views(source, file: true)
    text.same?(source).should be_true
    code.same?(source).should be_true
  end
end
