require "../../spec_helper"
require "../../../src/analyzer/analyzers/perl/dancer2"
require "../../../src/analyzer/analyzers/perl/mojolicious"
require "../../../src/analyzer/analyzers/perl/catalyst"

private def perl_inputs(endpoint : Endpoint)
  endpoint.params.map { |param| {param.name, param.param_type} }.sort!
end

describe Analyzer::Perl::Dancer2 do
  analyzer = Analyzer::Perl::Dancer2.new(create_test_options)

  it "does not claim Lite declarations in a mixed scan" do
    analyzer.analyze_content("use Mojolicious::Lite; get '/ghost' => sub {};", "app.pl").should be_empty
    source = "=pod\nuse Mojolicious::Lite;\n=cut\nget '/live' => sub {};"
    analyzer.analyze_content(source, "app.pl").map(&.url).should eq ["/live"]
  end

  it "keeps strings, quoted operators and heredoc examples out of request reads" do
    source = <<-PERL
      use Dancer2;
      get '/live' => sub {
        say "param('ghost')";
        say 'upload("ghost")';
        my $s = q{예시 query_parameters->get('ghost')};
        my $message = "a multiline
          # literal"; # real comment
        my $re = qr{request->header('Ghost')};
        my $example = <<'DOC';
      cookie('ghost');
      DOC
        param('real');
      };
      PERL
    found = analyzer.analyze_content(source, "app.pl")
    perl_inputs(found.first).should eq [{"real", "query"}]
  end

  it "uses indexed named subs and never borrows an unrelated callback" do
    source = <<-PERL
      use Dancer2;
      =pod
      sub read_it { param('ghost') }
      =cut
      get '/named' => \\&read_it;
      get '/unknown' => $handler;
      sub helper { param('other') }
      sub read_it {
        Service::fetch(param('real'));
      }
      PERL
    found = analyzer.analyze_content(source.gsub("\n", "\r\n"), "app.pl", true)
    found.map(&.url).should eq ["/named", "/unknown"]
    perl_inputs(found.first).should eq [{"real", "query"}]
    found.first.callees.find! { |callee| callee.name == "Service::fetch" }.line.should eq 9
    found.last.params.should be_empty
    found.last.callees.should be_empty
  end

  it "resolves parenthesized callbacks per verb and rejects unsupported method lists" do
    source = <<-PERL
      use Dancer2;
      any ['CUSTOM'] => '/ghost' => sub {};
      prefix '/api' => sub {
        any([qw(GET POST)] => '/both' => sub { param('msg'); });
      };
      get('/sibling' => sub { cookie 'sid' });
      PERL
    found = analyzer.analyze_content(source, "app.pl")
    found.map { |ep| {ep.method, ep.url} }.should eq [{"GET", "/api/both"}, {"POST", "/api/both"}, {"GET", "/sibling"}]
    found.map { |ep| perl_inputs(ep) }.should eq [[{"msg", "query"}], [{"msg", "form"}], [{"sid", "cookie"}]]
  end

  it "distinguishes request collections from setters, unrelated helpers and computed keys" do
    source = <<-PERL
      use Dancer2;
      get '/live' => sub {
        response->header('Ghost' => 1);
        cookie('ghost' => 'value');
        $other->upload('ghost');
        Other::cookie('ghost');
        query_parameters->{prefix . $id};
        request->headers->header('X-Trace');
        route_parameters()->get('slug');
        body_parameters()->get_all('item');
        cookies()->{sid};
        query_parameters()->get('page');
        params->{'user.name'};
      };
      PERL
    found = analyzer.analyze_content(source, "app.pl")
    perl_inputs(found.first).should eq [
      {"X-Trace", "header"}, {"item", "form"}, {"page", "query"},
      {"sid", "cookie"}, {"slug", "path"}, {"user.name", "query"},
    ]
  end

  it "keeps delimiters in regexes and quote operators out of the block stack" do
    source = <<-PERL
      use Dancer2;
      my $s = q#한글#; $s =~ s#x#y#g;
      sub q { return 1 }
      get '/live' => sub { return if /}/; param('real') };
      PERL
    found = analyzer.analyze_content(source, "app.pl")
    perl_inputs(found.first).should eq [{"real", "query"}]
  end
end

describe Analyzer::Perl::Mojolicious do
  analyzer = Analyzer::Perl::Mojolicious.new(create_test_options)

  it "only emits the terminal route and keeps the receiver prefix across scalar arguments" do
    source = <<-PERL
      use Mojo::Base 'Mojolicious';
      my $v = $r->under('/v1');
      my $group = '/api';
      $v->under($group)->get('/live');
      $r->any('/items')->get('/list');
      $r->route('/items')->post('/new');
      $cache->any('/fake')->get('key');
      $r->get($later);
      my $later = '/constant';
      $r->any([qw(POST)] => $later);
      $r->get($later);
      PERL
    found = analyzer.analyze_content(source, "App.pm")
    found.map { |ep| "#{ep.method} #{ep.url}" }.should eq [
      "GET /v1/api/live", "GET /items/list", "POST /items/new", "POST /constant", "GET /constant",
    ]
  end

  it "ignores a framework marker inside a literal" do
    analyzer.analyze_content("my $doc = 'Mojolicious::Lite'; $r->get('/fake');", "App.pm").should be_empty
  end

  it "reads multi-value accessors once for each shared callback and skips cookie setters" do
    source = <<-PERL
      use Mojolicious::Lite;
      any([qw(GET POST)] => '/both' => sub ($c) {
        $c->every_param('tag');
        $c->req->query_params->every_param('q');
        $c->req->body_params->every_param('items');
        $c->req->headers->every_header('Accept');
        $c->req->upload('file');
        $c->cookie('ghost' => 1);
        $c->every_cookie('sid');
        Service::run();
      });
      PERL
    found = analyzer.analyze_content(source, "app.pl", true)
    found.map(&.method).should eq ["GET", "POST"]
    found.each do |ep|
      perl_inputs(ep).should eq [
        {"Accept", "header"}, {"file", "form"}, {"items", "form"},
        {"q", "query"}, {"sid", "cookie"}, {"tag", ep.method == "GET" ? "query" : "form"},
      ]
      ep.callees.find! { |callee| callee.name == "Service::run" }.line.should eq 10
    end
  end
end

describe Analyzer::Perl::Catalyst do
  it "reads complete request keys, excluding quoted examples and computed hash entries" do
    source = <<-PERL
      package App::Controller::Root;
      sub show :Path('/live') :Args(0) {
        my $s = q{예시 $c->req->param('ghost') $c->req->query_params->{ghost}};
        my $t = qq[$c->request->cookie('ghost') $c->req->header('Ghost')];
        say q{$c->req->body_params->{ghost} $c->req->body_data->{ghost}};
        $c->req->data->{prefix . $id};
        $c->req->query_params->{'user.name'};
        $c->req->body_parameters->get('item');
        $c->req ->   data->{meta};
        $c->req->cookies->{'session.id'};
        $c->request->upload('file');
        $c->req->param('page');
      }
      PERL
    found = Analyzer::Perl::Catalyst.new(create_test_options).analyze_content(source, "Root.pm")
    perl_inputs(found.first).should eq [
      {"file", "form"}, {"item", "form"}, {"meta", "json"},
      {"page", "query"}, {"session.id", "cookie"}, {"user.name", "query"},
    ]
  end
end
