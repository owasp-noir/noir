require "../../spec_helper"
require "../../../src/analyzer/engines/perl_engine"

describe Noir::PerlSourceIndex do
  it "keeps document markers inside multiline literals" do
    source = <<-PERL
      my $s = q{start
      __END__
      __DATA__
      =pod
      end};
      my $t = "start
      =head1 Demo
      end";
      sub live { 42 }
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
    index.body(index.named_subs["live"]).should eq({" 42 ", 9})
  end

  it "stops at data markers only when they form a complete token" do
    %w[__END__ __DATA__].each do |marker|
      source = "#{marker}SET();\n#{marker}2();\nsub live { 1 }\n#{marker}\nsub shadow { 0 }"
      index = Analyzer::Perl::PerlEngine.source_index(source)
      index.named_subs.keys.should eq ["live"]
      index.statements.last.text.should eq "}"
    end
  end

  it "keeps POD opaque through embedded data markers and longer cut directives" do
    source = "=pod\n=cutting\nsub shadow { 0 }\n__END__\n=cut\nsub live { 1 }"
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
    index.statements.first.row.should eq 6
  end

  it "preserves UTF-8 character positions and physical body rows through CRLF" do
    source = "# 한글\r\n=pod\r\n🦋\r\n=cut\r\nmy $s = q{é}; sub live\r\n{\r\n  return '눈';\r\n}"
    index = Analyzer::Perl::PerlEngine.source_index(source)
    i = index.named_subs["live"]
    index.statements[i].start.should eq source.index("sub live")
    index.statements[i].row.should eq 5
    index.body(i).should eq({"\r\n  return '눈';\r\n", 6})
    index.statements.last.start.should eq source.rindex('}')
    index.statements.last.row.should eq 8
  end

  it "ignores braces in command strings and punctuation-delimited quotes" do
    {"`", "q,", "q;", "qq="}.each do |op|
      body = " my $v = #{op}text } sub shadow { 0 } #{op[-1]}; return 1; "
      source = "sub live {#{body}}"
      index = Analyzer::Perl::PerlEngine.source_index(source)
      index.named_subs.keys.should eq ["live"]
      index.body(0).should eq({body, 1})
    end
  end

  it "recognizes special scalars and fat commas before a declaration" do
    source = <<-PERL
      my @vars = ($", $', $`);
      my %values = (q=>1, qq=>2);
      sub live { 1 }
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source)
    index.named_subs.keys.should eq ["live"]
  end

  it "distinguishes sub in variable names, method calls and hash keys from callbacks" do
    source = <<-PERL
      my $sub = {sub => {key => 1}};
      $obj->sub({key => 1});
      my $value = $sub->{sub}{key};
      run($h{sub}{key}, sub { return 1; });
      PERL
    index = Analyzer::Perl::PerlEngine.source_index(source, nested_callbacks: true)
    index.ends.size.should eq 1
    index.body(3).should eq({" return 1; ", 4})
  end

  it "keeps hash defaults inside a signature until the body starts" do
    source = "sub live ($v = {}, $w = $h{key}) { return $v; }"
    {false, true}.each do |nested|
      index = Analyzer::Perl::PerlEngine.source_index(source, nested_callbacks: nested)
      index.ends.size.should eq 1
      index.body(0).should eq({" return $v; ", 1})
    end
  end

  it "retains the enclosing control block after grouped and chained lookups" do
    condition = "$h" + "{key}" * 1000
    source = "if (#{condition} && $h{other}) { return 1; } sub next_one { 2 }"
    index = Analyzer::Perl::PerlEngine.source_index(source, nested_callbacks: true)
    index.ends.size.should eq 2
    index.body(0).should eq({" return 1; ", 1})
    index.statements[index.named_subs["next_one"]].depth.should eq 0
  end
end
