require "spec"
require "../../../src/miniparsers/dubbo"

describe Noir::Dubbo do
  it "resolves imported contracts and reads only public instance methods" do
    services = Noir::Dubbo.new(<<-JAVA).services
      package example;
      import org.apache.dubbo.config.annotation.DubboService;
      import example.api.Greeter;
      @DubboService(interfaceClass = Greeter.class)
      public class Provider implements Greeter {
        @Override public String greet(String name) { return name; }
        public static void utility() {}
        private void helper() {}
      }
      JAVA
    services.map(&.name).should eq ["example.api.Greeter"]
    services.first.methods.map(&.name).should eq ["greet"]
  end

  it "skips non-exported services, consumer references and unrelated annotations" do
    Noir::Dubbo.new(<<-JAVA).services.should be_empty
      import org.apache.dubbo.config.annotation.DubboService;
      @DubboService(export = false) class Hidden implements Api {}
      @other.DubboService class Unrelated implements Api {}
      class Client { @DubboReference Api api; }
      JAVA
  end

  it "resolves Dubbo REST mappings and parameter annotations on interfaces" do
    service = Noir::Dubbo.new(<<-JAVA).services.first
      package shop;
      import org.apache.dubbo.remoting.http12.rest.*;
      @Mapping("/shop")
      interface Store {
        @Mapping(path = {"/items/{id}", "/products/{id}"}, method = HttpMethods.GET)
        String item(@Param(type = ParamType.PathVariable) String id,
                    @Param(value = "X-Token", type = ParamType.Header) String token);
      }
      JAVA
    service.name.should eq "shop.Store"
    service.mapping.not_nil!.paths.should eq ["/shop"]
    method = service.methods.first
    method.mapping.not_nil!.paths.should eq ["/items/{id}", "/products/{id}"]
    method.mapping.not_nil!.verbs.should eq ["GET"]
    method.inputs.map { |field| {field.wire_name, field.kind} }.should eq [{"id", "path"}, {"X-Token", "header"}]
  end
end
