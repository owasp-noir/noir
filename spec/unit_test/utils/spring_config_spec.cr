require "../../spec_helper"
require "../../../src/utils/spring_config"

private def spring_values(files : Hash(String, String))
  Noir::SpringConfig.new { |path| files[path]? }.load("app")
end

describe Noir::SpringConfig do
  it "merges extensions by priority without dropping unrelated keys" do
    spring_values({
      "app/application.yaml"       => "first: yaml\nsecond: yaml\nthird: yaml",
      "app/application.yml"        => "first: yml\nsecond: yml",
      "app/application.properties" => "first = properties",
    }).should eq({"first" => "properties", "second" => "yml", "third" => "yaml"})
  end

  it "loads the default profile even without a base file" do
    spring_values({
      "app/src/main/resources/config/application-default.properties" => "name: default",
      "app/src/main/resources/application-prod.yml"                  => "name: prod",
    }).should eq({"name" => "default"})
  end

  it "applies profiles across each location group before external files" do
    values = spring_values({
      "app/src/main/resources/application.yml"            => "spring.profiles.active: [one, two]",
      "app/src/main/resources/config/application-one.yml" => "x: first\ny: first",
      "app/src/main/resources/application-two.yml"        => "x: second\ny: second",
      "app/application.properties"                        => "y=external",
      "app/config/application.properties"                 => "y=override",
    })
    values["x"].should eq("second")
    values["y"].should eq("override")
  end

  it "uses the last profile list as a whole and reads selected files only once" do
    files = {
      "app/application.properties" => "spring.profiles.active[0]=one\nspring.profiles.active[1]=two",
      "app/config/application.yml" => "spring.profiles.active: three",
      "app/application-three.yml"  => "name: live",
    }
    read = [] of String
    config = Noir::SpringConfig.new do |path|
      read << path if path.ends_with?(".yml")
      files[path]?
    end
    config.load("app")["name"].should eq("live")
    read.uniq.should eq(read)
    read.any?(&.ends_with?("application-one.yml")).should be_false
    read.any?(&.ends_with?("application-two.yml")).should be_false
  end

  it "resolves local active and default profiles and terminates cyclic groups" do
    values = spring_values({
      "app/application.properties" => "spring.profiles.default=dev\nspring.profiles.active=${mode:live}\nspring.profiles.group.live=api\nspring.profiles.group.api=live",
      "app/application-api.yml"    => "name: api",
      "app/application-dev.yml"    => "ignored: dev",
    })
    values["name"].should eq("api")
    values.has_key?("ignored").should be_false
    spring_values({
      "app/application.yml"       => "spring.profiles.default: local",
      "app/application-local.yml" => "name: local",
    })["name"].should eq("local")
  end

  it "accumulates includes across documents before active profiles" do
    values = spring_values({
      "app/application.properties"   => "spring.profiles.include=a\n#---\nspring.profiles.include=b\nspring.profiles.active=c",
      "app/application-a.properties" => "x=a",
      "app/application-b.properties" => "y=b",
      "app/application-c.properties" => "y=c",
    })
    values["x"].should eq("a")
    values["y"].should eq("c")
  end

  it "evaluates YAML expressions in document order and skips inactive documents" do
    yaml = <<-YAML
      spring:
        profiles:
          active: [dev, west]
      name: base
      ---
      spring.config.activate.on-profile: (dev | test) & west
      region: matching
      ---
      spring.config.activate.on-profile: [prod, west]
      name: last
      ---
      spring.config.activate.on-profile: "!(dev | west)"
      name: inactive
      ---
      spring.config.activate.on-cloud-platform: kubernetes
      name: cloud
      YAML
    values = spring_values({"app/application.yaml" => yaml})
    values["name"].should eq("last")
    values["region"].should eq("matching")
  end

  it "honors both properties separators and leaves commented dividers alone" do
    properties = <<-PROPS
      x=base
      #---
      spring.config.activate.on-profile=default
      x=active
      # comment
      #---
      y=kept
      !---
      spring.config.activate.on-profile=prod
      x=ignored
      PROPS
    values = spring_values({"app/application.properties" => properties})
    values["x"].should eq("active")
    values["y"].should eq("kept")
  end

  it "keeps malformed YAML isolated and never turns profile paths into file reads" do
    config = Noir::SpringConfig.new do |path|
      path.includes?("..").should be_false
      case path
      when "app/application.yml"        then "broken: ["
      when "app/application.properties" then "spring.profiles.active=../outside\nname=base"
      end
    end
    config.load("app")["name"].should eq("base")
  end
end
