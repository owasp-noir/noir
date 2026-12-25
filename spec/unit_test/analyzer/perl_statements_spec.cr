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

  it "skips heredoc examples without consuming the following sibling route" do
    source = "use Dancer2;\r\nmy $doc = <<'DOC';\r\nget '/ghost' => sub { '예시' };\r\nDOC\r\nget '/real' => sub { };"
    found = Analyzer::Perl::Dancer2.new(create_test_options).analyze_content(source, "app.pl")
    found.map(&.url).should eq ["/real"]
    route = Analyzer::Perl::PerlEngine.source_index(source).statements[2]
    route.row.should eq 5
    route.start.should eq source.index("get '/real'")
  end

  it "binds nested callback params to every Mojolicious verb and stops at the closing brace" do
    source = <<-PERL
      use Mojolicious::Lite;
      any [qw(GET POST)] => '/both' => sub { my $c = shift;
        if ($c) { $c->param('shared'); }
        $c->cookie('session');
      }; sub other { my $c = shift; $c->param('unrelated'); }
      PERL
    found = Analyzer::Perl::Mojolicious.new(create_test_options).analyze_content(source, "app.pl")
    found.to_h { |ep| {ep.method, ep.params.map { |param| {param.name, param.param_type} }} }.should eq({
      "GET"  => [{"shared", "query"}, {"session", "cookie"}],
      "POST" => [{"shared", "form"}, {"session", "cookie"}],
    })
  end

  it "keeps quoted router and parameter examples out of Mojolicious calls" do
    source = <<-PERL
      use Mojolicious::Lite;
      my $doc = q{nested {예시} $r->get('/ghost')};
      my $info = q{$r->under('/fake')};
      $info->get('/not-a-route');
      get '/live' => sub {
        my $c = shift;
        my @values = (q{예시 $c->param('ghost')}, $c->param('real'));
      };
      PERL
    found = Analyzer::Perl::Mojolicious.new(create_test_options).analyze_content(source, "app.pl")
    found.map(&.url).should eq ["/live"]
    found.first.params.map(&.name).should eq ["real"]
  end
end
