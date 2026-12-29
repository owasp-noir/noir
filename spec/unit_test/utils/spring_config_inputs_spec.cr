require "../../spec_helper"
require "../../../src/utils/spring_config"
require "../../../src/utils/redact"
require "../../../src/analyzer/analyzers/java/spring"

private def deployment_config(settings : String, files : Hash(String, String))
  inputs = Noir::SpringConfigInputs.new(YAML.parse(settings))
  Noir::SpringConfig.new(inputs) { |path| files[path]? }.load("app")
end

describe Noir::SpringConfigInputs do
  it "takes route variables only from explicit scalars and masks the option in debug logs" do
    option = YAML.parse("environment: {API_PUBLIC_PATH: offers, EMPTY: '', NESTED: [bad], PAGE: 2}")
    env = Noir::SpringConfigInputs.new(option).environment
    env.should eq({"API_PUBLIC_PATH" => "offers", "EMPTY" => "", "PAGE" => "2"})
    SpringPropertyPath.resolve_with_status("/${api.public-path:old}/${EMPTY:default}", {"api.public-path" => "file"}, env).should eq({"/offers/", false})
    SpringPropertyPath.resolve_with_status("/${PATH}", {} of String => String, env).should eq({"/", true})
    Noir::Redact.option("spring_config", option).should eq("***")
  end

  it "prefers canonical names and preserves unrelated defaults" do
    env = {"API_PUBLIC_PATH" => "alias", "API_PUBLICPATH" => "canonical"}
    SpringPropertyPath.resolve("/${api.public-path}/${version:v1}", {} of String => String, env).should eq("/canonical/v1")
  end

  it "resolves context paths before adding a slash and respects deployment profiles" do
    values = deployment_config("environment: {SPRING_PROFILES_ACTIVE: blue, ROOT: /public}", {
      "app/application.properties" => "server.servlet.context-path=${ROOT:/default}\nspring.profiles.active=green",
      "app/application-blue.yml"   => "name: blue",
      "app/application-green.yml"  => "name: green",
    })
    values["name"].should eq("blue")
    values["server.servlet.context-path"].should eq("/public")
  end

  it "reads multi-document env imports with extension hints in declaration order" do
    config = <<-YAML
      environment:
        FIRST: "item=first"
        SECOND: |
          item: second
          ---
          spring.config.activate.on-profile: prod
          item: inactive
      YAML
    values = deployment_config(config, {"app/application.properties" => "spring.config.import=env:FIRST,optional:env:SECOND[.yaml]"})
    values["item"].should eq("second")
  end

  it "applies a snapshot by resolved location and respects Config Server source priority" do
    config = <<-YAML
      environment:
        HOST: sample.invalid
      imports:
        "configserver:https://sample.invalid":
          propertySources:
            - source: {api.name: explicit}
            - source: {api.name: shared, api.version: v2}
      YAML
    values = deployment_config(config, {"app/application.properties" => "spring.config.import=optional:configserver:https://${HOST}"})
    values["api.name"].should eq("explicit")
    values["api.version"].should eq("v2")
  end

  it "uses an env import for profile selection and loads only active snapshots" do
    config = <<-YAML
      environment:
        ARGS: "spring.profiles.active=blue"
      imports:
        "configserver:blue": {item: blue}
        "configserver:red": {extra: red}
      YAML
    values = deployment_config(config, {
      "app/application.properties" => "spring.config.import=env:ARGS",
      "app/application-blue.yml"   => "spring.config.import: configserver:blue",
      "app/application-red.yml"    => "spring.config.import: configserver:red",
    })
    values["item"].should eq("blue")
    values.has_key?("extra").should be_false
  end

  it "keeps deployment imports above local profiles and terminates cycles" do
    config = <<-YAML
      environment:
        SPRING_CONFIG_IMPORT: configserver:main
      imports:
        "configserver:main": {spring.config.import: "configserver:common", item: main}
        "configserver:common": {spring.config.import: "configserver:main", item: common}
      YAML
    values = deployment_config(config, {"app/application-default.properties" => "item=local"})
    values["item"].should eq("common")
  end

  it "does not use a partial location, a missing variable or a host file" do
    inputs = Noir::SpringConfigInputs.new(YAML.parse(%(imports: {"configserver:": {item: unused}})))
    cfg = Noir::SpringConfig.new(inputs) do |path|
      path.includes?("private").should be_false
      "spring.config.import=configserver:${UNKNOWN},file:private.yml,optional:env:PATH\nitem=base" if path == "app/application.properties"
    end
    cfg.load("app")["item"].should eq("base")
  end

  it "passes the deployment through the Java analyzer without leaking it to the next scan" do
    dir = File.tempname("spring_deployment")
    src = File.join(dir, "src", "main", "java", "demo", "Items.java")
    Dir.mkdir_p(File.dirname(src))
    File.write(src, <<-JAVA)
      package demo;
      import org.springframework.web.bind.annotation.*;
      @RestController
      class Items {
          @GetMapping("/items/${item.name:local}")
          public String item() { return ""; }
      }
      JAVA
    CodeLocator.instance.clear_all
    CodeLocator.instance.register_path(src)
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(dir)])
    options["spring_config"] = YAML.parse("environment: {ITEM_NAME: public, SERVER_SERVLET_CONTEXT_PATH: /api}")
    Analyzer::Java::Spring.new(options).analyze.map(&.url).should eq(["/api/items/public"])
    options.delete("spring_config")
    Analyzer::Java::Spring.new(options).analyze.map(&.url).should eq(["/items/local"])
  ensure
    CodeLocator.instance.clear_all
    FileUtils.rm_rf(dir) if dir && Dir.exists?(dir)
  end
end
