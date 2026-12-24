require "../../spec_helper"
require "../../../src/analyzer/analyzers/perl/dancer2"
require "../../../src/analyzer/analyzers/perl/mojolicious"
require "../../../src/analyzer/analyzers/perl/catalyst"

describe Noir::PerlSourceIndex do
  it "preserves physical rows and character offsets across POD, CRLF and literals" do
    source = "=pod\r\n한글\r\n=cut\r\nmy $x = q{a;b}; get\n '/two' => sub { say ';'; };"
    index = Analyzer::Perl::PerlEngine.source_index(source)
    route = index.statements[1]
    route.row.should eq 4
    route.start.should eq source.index("get")
    index.statements[index.ends[1]].text.should eq "}"
  end

  it "bounds inline prefixes, sibling declarations and wrapped arguments in Dancer2" do
    source = <<-PERL
      use Dancer2;
      prefix '/v1' => sub { get '/one' => sub { return ';'; }; }; get
        '/two' => sub { return 2; };
      PERL
    found = Analyzer::Perl::Dancer2.new(create_test_options).analyze_content(source, "app.pl")
    found.map(&.url).should eq ["/v1/one", "/two"]
  end

  it "keeps both Mojolicious declarations when a line wraps after the second verb" do
    source = "use Mojolicious::Lite;\nget '/one' => sub { }; get\n '/two' => sub { };"
    found = Analyzer::Perl::Mojolicious.new(create_test_options).analyze_content(source, "app.pl")
    found.map(&.url).should eq ["/one", "/two"]
  end

  it "separates sibling Catalyst actions on the same row" do
    source = "package App::Controller::Root; sub a :Path('/a') :Args(0) { } sub b :Path('/b') :Args(0) { }"
    found = Analyzer::Perl::Catalyst.new(create_test_options).analyze_content(source, "Root.pm")
    found.map(&.url).uniq!.should eq ["/a", "/b"]
  end
end
