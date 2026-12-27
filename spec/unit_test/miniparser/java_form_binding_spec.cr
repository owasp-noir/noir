require "../../spec_helper"
require "../../../src/models/logger"
require "../../../src/miniparsers/java_parameter_extractor_ts"

private def spring_form_names(methods : String, argument = "Order form", other = "")
  source = <<-JAVA
    package demo.shop.web;
    class Order {
      public String id;
      public String displayName;
      private String note;
      public Line line;
    }
    class Line { public String id; public String title; private String note; }
    #{other}
    class Example {
      #{methods}
      void save(#{argument}) {}
    }
    JAVA
  java = Noir::TreeSitterJavaParameterExtractor
  Noir::TreeSitter.parse_java(source) do |root|
    constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, source)
    fields = java.extract_class_fields_from(root, source)
    advice = java.binder_rules_from(root, source, constants, advice: true)
    rules = java.binders_for_file(advice, "demo.shop.web", java.binder_rules_from(root, source, constants))
    params = java.extract_method_parameters_from(root, source, "Example", "save", "POST", nil, fields, constants: constants, binders: rules)
    params.map(&.name)
  end
end

describe "Spring Java form binding" do
  it "reuses local rules in a per-file index and supports explicit overrides" do
    source = <<-JAVA
      class Form { public String name; public String code; }
      class Example {
        @InitBinder void fields(WebDataBinder b) { b.setDisallowedFields("name"); }
        void save(Form form) {}
      }
      JAVA
    java = Noir::TreeSitterJavaParameterExtractor
    Noir::TreeSitter.parse_java(source) do |root|
      fields = java.extract_class_fields_from(root, source)
      index = java.build_file_index(root, source)
      params = java.extract_method_parameters_from(root, source, "Example", "save", "POST", nil, fields, index: index)
      params.map(&.name).should eq(["code"])
      override = java.extract_method_parameters_from(root, source, "Example", "save", "POST", nil, fields, index: index, disallowed_fields: ["CODE"])
      override.map(&.name).should eq(["name"])
      java.extract_method_parameters_from(root, source, "Example", "save", "POST", nil, fields, index: index).map(&.name).should eq(["code"])
    end
  end

  it "matches only direct setters on the binder in the handler's own class" do
    other = <<-JAVA
      class Other {
        @InitBinder void configure(WebDataBinder b) { b.setDisallowedFields("id"); }
      }
      JAVA
    methods = <<-JAVA
      void helper(WebDataBinder b) { b.setDisallowedFields("displayName"); }
      @InitBinder void init(org.springframework.web.bind.WebDataBinder target) {
        // target.setDisallowedFields("line.title");
        other.setDisallowedFields("line.title");
        if (dynamic) target.setDisallowedFields("id");
        (target).setDisallowedFields("line.id");
        target = new WebDataBinder(null);
        target.setDisallowedFields("id");
      }
      JAVA
    spring_form_names(methods, other: other).should eq(%w[id displayName line.title])
  end

  it "uses case-sensitive allowed paths and case-insensitive denied paths" do
    methods = <<-JAVA
      static final String KEY = "id";
      @InitBinder void init(WebDataBinder b) {
        b.setAllowedFields(KEY, "displayname", "line.*");
        b.setDisallowedFields(new String[] {"LINE." + KEY, /* "id" */ "lineXtitle"});
      }
      JAVA
    spring_form_names(methods).should eq(%w[id line.title])
  end

  it "matches multiple stars, empty runs and literal dots" do
    methods = <<-JAVA
      @InitBinder void init(WebDataBinder b) {
        b.setDisallowedFields("i*d", "d*s**y*E", "*e.*TLE", "line.id.*");
      }
      JAVA
    spring_form_names(methods).should eq(["line.id"])
  end

  it "selects model names by type or explicit alias and handles target arrays" do
    methods = <<-JAVA
      static final String EDIT = "edit";
      @InitBinder(value={"edit", "copy"}) void a(WebDataBinder b) { b.setAllowedFields("id"); }
      @InitBinder("order") void b(WebDataBinder b) { b.setAllowedFields("displayName"); }
      JAVA
    spring_form_names(methods).should eq(["displayName"])
    spring_form_names(methods, "@ModelAttribute(name=EDIT) Order form").should eq(["id"])
    spring_form_names(methods, %q(@ModelAttribute("preview") Order order)).size.should eq(4)
    spring_form_names(methods, "@ModelAttribute(name=UNKNOWN) Order input").size.should eq(4)
  end

  it "retains only known exclusions when arguments cannot be resolved" do
    methods = <<-JAVA
      @InitBinder void init(WebDataBinder b) {
        b.setAllowedFields("id", UNKNOWN);
        b.setDisallowedFields(UNKNOWN, "line.title");
      }
      @InitBinder(TARGET) void edit(WebDataBinder b) { b.setAllowedFields("id"); }
      JAVA
    spring_form_names(methods).should eq(%w[id displayName line.id])
  end

  it "applies advice to matching packages only and resets each option separately" do
    advice = <<-JAVA
      @RestControllerAdvice(basePackages={"demo.shop", "admin"})
      class Global {
        @InitBinder void configure(WebDataBinder b) {
          b.setDisallowedFields("id");
          b.setAllowedFields("id","line.*");
        }
      }
      @ControllerAdvice("demo.sho") class Unrelated {
        @InitBinder void init(WebDataBinder b) { b.setDisallowedFields("line.*"); }
      }
      JAVA
    spring_form_names("", other: advice).should eq(%w[line.id line.title])
    local = "@InitBinder void reset(WebDataBinder b) { b.setDisallowedFields(); }"
    spring_form_names(local, other: advice).should eq(%w[id line.id line.title])
  end

  it "keeps explicit inputs, JSON and constructor arguments outside property filters" do
    methods = %q(@InitBinder void init(WebDataBinder b) { b.setDisallowedFields("*"); })
    spring_form_names(methods, "Order form, @RequestParam String id").should eq(["id"])
    spring_form_names(methods, "@RequestBody Order body").should eq(%w[id displayName note line])
    spring_form_names(methods, "@ModelAttribute(binding=false) Entry entry", "record Entry(String id, String name) {}").should eq(%w[id name])
  end

  it "respects disabled and declarative binding" do
    disabled = "@InitBinder void init(WebDataBinder b) { b.setDeclarativeBinding(true); }"
    spring_form_names(disabled).should be_empty
    empty = disabled.sub("b.setDeclarativeBinding", "b.setAllowedFields(new String[0]); b.setDeclarativeBinding")
    spring_form_names(empty).should be_empty
    allowed = %q(@InitBinder void init(WebDataBinder b) { b.setDeclarativeBinding(true); b.setAllowedFields("line.title"); })
    spring_form_names(allowed).should eq(["line.title"])
    spring_form_names(allowed, "@ModelAttribute(binding = false) Order form").should be_empty
  end

  it "uses private fields and declared names only with direct field access" do
    methods = %q(@InitBinder void init(WebDataBinder b) { b.initDirectFieldAccess(); b.setAllowedFields("*note","isOpen"); })
    spring_form_names(methods).should eq(%w[note line.note])
    spring_form_names(methods, "Form f", "@Data class Form { private boolean isOpen; }").should eq(["isOpen"])
    spring_form_names(methods.sub("b.initDirectFieldAccess();", "b.initDirectFieldAccess(); b.initBeanPropertyAccess();")).should be_empty
  end
end
