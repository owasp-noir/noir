require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/java_type_model_extractor_ts"
require "../../../src/miniparsers/java_parameter_extractor_ts"
require "../../../src/miniparsers/jaxrs_extractor_ts"
require "../../../src/miniparsers/micronaut_extractor_ts"
require "../../../src/miniparsers/jvm_lambda_dsl_extractor_ts"

describe Noir::JavaStringLiteral do
  it "decodes octal widths, spaces and control characters in Spring mappings and defaults" do
    source = <<-'JAVA'
      class Example {
        @GetMapping("\057it\145ms")
        void save(@RequestParam(value = "full\sname", defaultValue = "\477\377\b\f") String user) {}
      }
      JAVA
    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq ["/items"]
    Noir::TreeSitter.parse_java(source) do |root|
      fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      params = Noir::TreeSitterJavaParameterExtractor.extract_method_parameters_from(root, source, "Example", "save", "GET", nil, fields)
      params.map { |param| {param.name, param.value} }.should eq [{"full name", "'7ÿ\b\f"}]
    end
  end

  it "translates eligible Unicode escapes before ordinary escapes and pairs surrogates" do
    source = <<-'JAVA'
      @Names({"\\u0041", "\\\u0042", "cl\u00e9\u005cn", "\uD83D\uDE80", "\uD800", ""})
      class View {}
      JAVA
    names = Noir::TreeSitterJavaTypeModel.extract(source).first.annotation("Names").not_nil!
    names.strings.should eq ["\\u0041", "\\B", "clé\n", "🚀", "\\uD800", ""]
  end

  it "normalizes text blocks before processing continuations and explicit spaces" do
    source = <<-'JAVA'
      class Keys {
        static final String PATH = """
            /v1/\
            items\s
              more
          """;
      }
      JAVA
    constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants(source.gsub("\n", "\r\n"))
    constants["Keys.PATH"].should eq "  /v1/  items \n    more\n"
  end

  it "strips trailing whitespace but retains nonbreaking spaces and empty lines" do
    source = "class Keys { static final String NAME = \"\"\"\n\t\u00a0name \t\n \n\tend\u202f\"\"\"; }"
    Noir::TreeSitterJavaRouteExtractor.extract_string_constants(source)["NAME"].should eq "\u00a0name\n\nend\u202f"
  end

  it "skips local and anonymous fields while indexing member types" do
    source = <<-JAVA
      class Outer {
        Object value = new Object() { static final String HIDDEN = "one"; };
        void run() { class Local { static final String OTHER = "two"; } }
        interface Keys { String A = "a", B = A + "b"; }
        enum Routes { FIRST; static final String PATH = "/list"; }
      }
      JAVA
    constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants(source)
    constants.has_key?("HIDDEN").should be_false
    constants.has_key?("OTHER").should be_false
    constants["Outer.Keys.B"].should eq "ab"
    constants["Outer.Routes.PATH"].should eq "/list"
  end

  it "uses the nearest declaring type for method and parameter annotations" do
    source = <<-JAVA
      class Other { static final String KEY = "other"; }
      class View {
        static final String KEY = "outer";
        static class Inner {
          static final String NAME = "inner";
          @Names({KEY, /* skip */ (NAME), NAME, "x" + (Missing.KEY)})
          void find(@Param(NAME + ("-" + KEY)) String query) {}
        }
      }
      JAVA
    method = Noir::TreeSitterJavaTypeModel.extract(source).last.methods.first
    method.annotations.first.strings.should eq ["outer", "inner", "inner"]
    method.params.first.annotations.first.string.should eq "inner-outer"
  end

  it "folds long string chains and skips arithmetic and comparison expressions" do
    parts = Array.new(32, %("a")).join(" + ")
    source = <<-JAVA
      @Names({#{parts}, "v" + 1_000L + '/' + true, "v" + (1 + 2), "a+" == "b"})
      class View {}
      JAVA
    Noir::TreeSitterJavaTypeModel.extract(source).first.annotations.first.strings.should eq ["a" * 32, "v1000/true"]
  end

  it "decodes the same Java paths for lambda calls, Micronaut and JAX-RS" do
    config = Noir::TreeSitterJvmLambdaDslExtractor::Config.new({"get" => "GET"}, Set{"path"})
    dsl = %q(class Test { void run() { app.get("/it\145ms", ctx -> {}); } })
    micronaut = "@Controller(\"/\") class Test { @Get(\"\"\"\n  /items\"\"\") void list() {} }"
    jaxrs = %q(@Path("/") class Test { @GET @Path("/it\145ms") void list() {} })
    Noir::TreeSitterJvmLambdaDslExtractor.extract_routes(dsl, config).map(&.path).should eq ["/items"]
    Noir::TreeSitterMicronautExtractor.extract_routes(micronaut).map(&.path).should eq ["/items"]
    Noir::TreeSitterJaxRsExtractor.extract_routes(jaxrs).map(&.path).should eq ["/items"]
  end
end
