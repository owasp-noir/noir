require "../../spec_helper"
require "../../../src/miniparsers/php_handler_reference"

private def handler_reference(expression : String) : String?
  parser = Noir::PhpBlockParser.new("f(#{expression})", php_mode: true)
  imports = {"Home" => "App\\HomeController"}
  Noir::PhpHandlerReference.read(parser, parser.calls.first.argument(0, "handler"), imports, "Routes")
    .try { |ref| "#{ref.class_name}@#{ref.method_name}" }
end

describe Noir::PhpHandlerReference do
  it "resolves class constants through imports and the namespace" do
    handler_reference("Home::class").should eq("App\\HomeController@__invoke")
    handler_reference("Local::class").should eq("Routes\\Local@__invoke")
    handler_reference("\\Top::class").should eq("Top@__invoke")
    handler_reference("[Home::class, 'index']").should eq("App\\HomeController@index")
    handler_reference("array(Home::class, 'index')").should eq("App\\HomeController@index")
    handler_reference("Home::class . ':index'").should eq("App\\HomeController@index")
  end

  it "takes a string as a fully qualified name" do
    handler_reference("'App\\Home:index'").should eq("App\\Home@index")
    handler_reference("'App\\Home->index'").should eq("App\\Home@index")
    handler_reference("'Home::index'").should eq("Home@index")
    handler_reference("'App\\Home'").should eq("App\\Home@__invoke")
  end

  it "reads nothing from a function name, a variable or an unrelated array" do
    ["'handler'", "$handler", "[$this, 'index']", "[Home::class, $method]", "['a' => Home::class, 'b' => 'c']",
     "make(Home::class)", "Home::class . $suffix", "function () {}"].each do |expression|
      handler_reference(expression).should be_nil
    end
  end
end
