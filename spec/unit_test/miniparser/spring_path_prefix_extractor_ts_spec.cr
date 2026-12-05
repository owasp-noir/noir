require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/spring_path_prefix_extractor_ts"

# Builds the rule list and type index from `{path => source}` and returns the
# prefix decision for the class `simple_name` declared in `path`.
private def spring_prefix_for(sources : Hash(String, String), path : String, simple_name : String) : Tuple(String, String?)
  index = Noir::SpringPathPrefix::TypeIndex.new
  rules = [] of Noir::SpringPathPrefix::Rule
  sources.each do |file, source|
    Noir::TreeSitter.parse_java(source) do |root|
      index.add(file, root, source)
      rules.concat(Noir::SpringPathPrefix.extract_rules(root, source, {"V3" => "/v3"}, file))
    end
  end
  Noir::SpringPathPrefix.prefix_for(rules, index.fqn_for(path, simple_name), index)
end

private def spring_prefix_controller(package : String, name : String, header = "", supertype = "") : String
  <<-JAVA
    package #{package};
    #{header}
    @RestController
    public class #{name}#{supertype} {
        @GetMapping("/x")
        public String x() { return ""; }
    }
    JAVA
end

private def spring_prefix_config(body : String, annotations = "@Configuration") : String
  <<-JAVA
    package app;
    import org.springframework.web.method.HandlerTypePredicate;
    import org.springframework.web.servlet.config.annotation.PathMatchConfigurer;
    import a.Marked;
    import a.Base;
    import a.anchor.Anchor;
    #{annotations}
    public class Config implements WebMvcConfigurer {
        @Override
        public void configurePathMatch(PathMatchConfigurer configurer) {
            #{body}
        }
    }
    JAVA
end

describe Noir::SpringPathPrefix do
  it "matches a base package and its sub-packages but not a look-alike package" do
    sources = {
      "Config.java" => spring_prefix_config(%(configurer.addPathPrefix("/api", HandlerTypePredicate.forBasePackage("a.web"));)),
      "Web.java"    => spring_prefix_controller("a.web", "Web"),
      "Deep.java"   => spring_prefix_controller("a.web.deep", "Deep"),
      "Look.java"   => spring_prefix_controller("a.webx", "Look"),
    }
    spring_prefix_for(sources, "Web.java", "Web").should eq({"/api", nil})
    spring_prefix_for(sources, "Deep.java", "Deep").should eq({"/api", nil})
    spring_prefix_for(sources, "Look.java", "Look").should eq({"", nil})
  end

  it "takes the first matching rule, reading annotations, meta-annotations, supertypes and builders" do
    body = <<-JAVA
      configurer.addPathPrefix("/api", HandlerTypePredicate.forBasePackage("a.web"))
          .addPathPrefix("/m", HandlerTypePredicate.forAnnotation(Marked.class));
      configurer.addPathPrefix("/b", HandlerTypePredicate.forAssignableType(Base.class));
      configurer.addPathPrefix(V3, HandlerTypePredicate.forBasePackageClass(Anchor.class));
      configurer.addPathPrefix("/any", HandlerTypePredicate.builder().basePackage("a.z").annotation(Marked.class).build());
      JAVA
    sources = {
      "Config.java" => spring_prefix_config(body),
      "Marked.java" => "package a;\npublic @interface Marked {}",
      "Meta.java"   => "package a;\n@Marked\npublic @interface Meta {}",
      "Base.java"   => "package a;\npublic abstract class Base {}",
      "Mid.java"    => "package a.mid;\nimport a.Base;\npublic abstract class Mid extends Base {}",
      "Anchor.java" => spring_prefix_controller("a.anchor", "Anchor"),
      "Both.java"   => spring_prefix_controller("a.web", "Both", "import a.Marked;\n@Marked"),
      "Meta2.java"  => spring_prefix_controller("a.other", "Meta2", "import a.Meta;\n@Meta"),
      "Sub.java"    => spring_prefix_controller("a.other", "Sub", "import a.mid.Mid;", " extends Mid"),
      "Near.java"   => spring_prefix_controller("a.anchor.near", "Near"),
      "Z.java"      => spring_prefix_controller("a.z", "Z"),
      "None.java"   => spring_prefix_controller("a.other", "None", "", " implements java.io.Serializable"),
    }
    spring_prefix_for(sources, "Both.java", "Both").should eq({"/api", nil})
    spring_prefix_for(sources, "Meta2.java", "Meta2").should eq({"/m", nil})
    spring_prefix_for(sources, "Sub.java", "Sub").should eq({"/b", nil})
    spring_prefix_for(sources, "Near.java", "Near").should eq({"/v3", nil})
    spring_prefix_for(sources, "Z.java", "Z").should eq({"/any", nil})
    spring_prefix_for(sources, "None.java", "None").should eq({"", nil})
  end

  it "leaves a class that reaches an unread predicate unresolved" do
    body = <<-JAVA
      configurer.addPathPrefix("/api", HandlerTypePredicate.forBasePackage("a.web"));
      configurer.addPathPrefix("/lam", cls -> cls.getSimpleName().startsWith("Lx"));
      configurer.addPathPrefix("/pkg", (c) -> c.getName().endsWith("$Inner"));
      configurer.addPathPrefix("/ref", registry::accepts);
      configurer.addPathPrefix("/late", HandlerTypePredicate.forBasePackage("a.late"));
      JAVA
    sources = {
      "Config.java" => spring_prefix_config(body),
      "Web.java"    => spring_prefix_controller("a.web", "Web"),
      "Lx.java"     => spring_prefix_controller("a.other", "Lx"),
      "Outer.java"  => "package a.other;\npublic class Outer {\n  @RestController\n  public static class Inner {}\n}",
      "Late.java"   => spring_prefix_controller("a.late", "Late"),
    }
    spring_prefix_for(sources, "Web.java", "Web").should eq({"/api", nil})
    spring_prefix_for(sources, "Lx.java", "Lx").should eq({"/lam", nil})
    spring_prefix_for(sources, "Outer.java", "Inner").should eq({"/pkg", nil})
    spring_prefix_for(sources, "Late.java", "Late").should eq({"", "unresolved"})
  end

  it "leaves a lambda it cannot read exactly unresolved" do
    ["cls -> cls.getSimpleName().startsWith(\"L\") && ok", "cls -> other.getName().startsWith(\"L\")", "(Class<?> cls) -> cls.getName().equals(\"a.web.Web\")"].each do |lambda|
      sources = {
        "Config.java" => spring_prefix_config(%(configurer.addPathPrefix("/lam", #{lambda});)),
        "Web.java"    => spring_prefix_controller("a.web", "Web"),
      }
      spring_prefix_for(sources, "Web.java", "Web").should eq({"", "unresolved"})
    end
  end

  it "leaves the configurer unresolved when it is handed on or a call is conditional" do
    ["helper(configurer);", %(if (on) { configurer.addPathPrefix("/x", HandlerTypePredicate.forBasePackage("a.web")); })].each do |body|
      sources = {
        "Config.java" => spring_prefix_config(%(configurer.addPathPrefix("/api", HandlerTypePredicate.forBasePackage("a.web"));\n#{body})),
        "Web.java"    => spring_prefix_controller("a.web", "Web"),
      }
      spring_prefix_for(sources, "Web.java", "Web").should eq({"", "unresolved"})
    end
  end

  it "does not order rules of two configurers that both match" do
    other = spring_prefix_config(%(configurer.addPathPrefix("/two", HandlerTypePredicate.forBasePackage("a.web"));)).gsub("class Config", "class Other")
    sources = {
      "Config.java" => spring_prefix_config(%(configurer.addPathPrefix("/one", HandlerTypePredicate.forBasePackage("a"));)),
      "Other.java"  => other,
      "Web.java"    => spring_prefix_controller("a.web", "Web"),
      "Solo.java"   => spring_prefix_controller("a.solo", "Solo"),
    }
    spring_prefix_for(sources, "Web.java", "Web").should eq({"", "unresolved"})
    spring_prefix_for(sources, "Solo.java", "Solo").should eq({"/one", nil})
  end

  it "marks a prefix from a profile-conditional configurer as heuristic" do
    sources = {
      "Config.java" => spring_prefix_config(%(configurer.addPathPrefix("/api", HandlerTypePredicate.forAnyHandlerType());), "@Configuration\n@Profile(\"web\")"),
      "Web.java"    => spring_prefix_controller("a.web", "Web"),
    }
    spring_prefix_for(sources, "Web.java", "Web").should eq({"/api", "heuristic"})
  end

  it "leaves a library assignable type undecided unless the class names it" do
    sources = {
      "Config.java" => spring_prefix_config(%(configurer.addPathPrefix("/s", HandlerTypePredicate.forAssignableType(java.io.Serializable.class));)),
      "Serial.java" => spring_prefix_controller("a.web", "Serial", "", " implements java.io.Serializable"),
      "Web.java"    => spring_prefix_controller("a.web", "Web"),
    }
    spring_prefix_for(sources, "Serial.java", "Serial").should eq({"/s", nil})
    spring_prefix_for(sources, "Web.java", "Web").should eq({"", "unresolved"})
  end

  it "applies a prefix only from a configurer Spring creates" do
    rule = %(configurer.addPathPrefix("/api", HandlerTypePredicate.forBasePackage("a.web"));)
    anonymous = ->(annotations : String, method_annotation : String) do
      "package app;\n#{annotations}\npublic class Holder {\n  #{method_annotation}\n  public WebMvcConfigurer make() {\n    return new WebMvcConfigurer() {\n      public void configurePathMatch(PathMatchConfigurer configurer) { #{rule} }\n    };\n  }\n}"
    end
    {
      spring_prefix_config(rule, "")                       => {"", "unresolved"},
      spring_prefix_config(rule, "@Component")             => {"/api", nil},
      spring_prefix_config(rule, "@SpringBootApplication") => {"/api", nil},
      anonymous.call("@Configuration", "@Bean")            => {"/api", nil},
      anonymous.call("", "@Bean")                          => {"", "unresolved"},
      anonymous.call("@Configuration", "")                 => {"", "unresolved"},
    }.each do |config, expected|
      sources = {"Config.java" => config, "Web.java" => spring_prefix_controller("a.web", "Web"), "Look.java" => spring_prefix_controller("a.webx", "Look")}
      spring_prefix_for(sources, "Web.java", "Web").should eq(expected)
      spring_prefix_for(sources, "Look.java", "Look").should eq({"", nil})
    end
  end

  it "resolves a Spring annotation through an on-demand import and decides library annotations it knows" do
    config = spring_prefix_config(%(configurer.addPathPrefix("/r", HandlerTypePredicate.forAnnotation(RestController.class));), "import org.springframework.web.bind.annotation.RestController;\n@Configuration")
    wild = "import org.springframework.web.bind.annotation.*;"
    plain = "package a.web;\nimport org.springframework.stereotype.Controller;\n@Controller\npublic class Plain {\n  @Controller\n  static class Nested {}\n}"
    sources = {
      "Config.java"  => config,
      "Wild.java"    => spring_prefix_controller("a.web", "Wild", wild),
      "Plain.java"   => plain,
      "Unknown.java" => "package a.web;\nimport com.lib.*;\n@Api\npublic class Unknown {}",
      "Shadow.java"  => "package a.web;\n#{wild}\nimport com.lib.RestController;\n@RestController\npublic class Shadow {}",
    }
    spring_prefix_for(sources, "Wild.java", "Wild").should eq({"/r", nil})
    spring_prefix_for(sources, "Plain.java", "Plain").should eq({"", nil})
    spring_prefix_for(sources, "Plain.java", "Nested").should eq({"", nil})
    spring_prefix_for(sources, "Unknown.java", "Unknown").should eq({"", "unresolved"})
    spring_prefix_for(sources, "Shadow.java", "Shadow").should eq({"", nil})
  end

  it "has no rules and no decision without addPathPrefix" do
    sources = {"Web.java" => spring_prefix_controller("a.web", "Web")}
    spring_prefix_for(sources, "Web.java", "Web").should eq({"", nil})
  end
end
