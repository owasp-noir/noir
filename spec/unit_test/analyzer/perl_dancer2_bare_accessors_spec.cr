require "../../spec_helper"
require "../../../src/analyzer/analyzers/perl/dancer2"

describe Analyzer::Perl::Dancer2 do
  it "reads a bare param call in a route handler" do
    source = <<-PERL
      use Dancer2;
      get '/search' => sub {
          my $term = param 'term';
      };
      PERL

    found = Analyzer::Perl::Dancer2.new(create_test_options).analyze_content(source, "lib/MyApp.pm")
    found.find! { |endpoint| endpoint.url == "/search" }.params.should contain(Param.new("term", "", "query"))
  end

  it "reads a bare upload call in a route handler" do
    source = <<-PERL
      use Dancer2;
      post '/files' => sub {
          my $file = upload 'attachment';
      };
      PERL

    found = Analyzer::Perl::Dancer2.new(create_test_options).analyze_content(source, "lib/MyApp.pm")
    found.find! { |endpoint| endpoint.url == "/files" }.params.should contain(Param.new("attachment", "", "form"))
  end
end
