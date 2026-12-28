require "../../spec_helper"
require "file_utils"
require "../../../src/models/logger"
require "../../../src/miniparsers/java_parameter_extractor_ts"

private def method_params(source : String, *args)
  Noir::TreeSitter.parse_java(source) do |root|
    Noir::TreeSitterJavaParameterExtractor.extract_method_parameters_from(root, source, *args)
  end
end

private def java_body_params(source : String, type_name = "Input")
  fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
  handler = "class Example { void save(@RequestBody #{type_name} body) {} }"
  method_params(handler, "Example", "save", "POST", "json", fields)
end

private def java_binding_params(args : String, body = "")
  source = "class Example { void find(#{args}) { #{body} } }"
  fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
  method_params(source, "Example", "find", "GET", nil, fields)
end

describe Noir::TreeSitterJavaParameterExtractor do
  describe "Spring MVC argument binding" do
    it "uses the Java name for empty aliases and respects named-value defaults" do
      params = java_binding_params(<<-JAVA)
        @RequestParam("") String term, @RequestHeader(name = "") String lang,
        @CookieValue("prefs") String cookie, @RequestPart("meta") String part,
        @RequestParam(defaultValue = "", required = true) String blank,
        @RequestParam(required = true, defaultValue = "blue") String theme, String implicit
        JAVA
      params.map(&.name).should eq(%w[term lang prefs meta blank theme implicit])
      params.map(&.required).should eq([true, true, true, true, false, false, nil])
      params[5].value.should eq("blue")
    end

    it "distinguishes required flags, unknown expressions and the no-default sentinel" do
      params = java_binding_params(<<-JAVA)
        @RequestHeader(required = (/* flag */ false)) String a,
        @CookieValue(required = !false) String b, @RequestParam(required = FLAG) String c,
        @RequestParam(defaultValue = ValueConstants.DEFAULT_NONE) String d,
        @RequestParam(defaultValue = Config.VALUE) String e,
        @RequestParam(required = false, defaultValue = Config.VALUE) String f
        JAVA
      params.map(&.required).should eq([false, true, nil, true, nil, false])
      params.all?(&.value.empty?).should be_true
    end

    it "recognizes nullable parameters in either order and only unwraps outer optionals" do
      params = java_binding_params(<<-JAVA)
        @Nullable @RequestHeader String a, @RequestParam(required = true) @org.springframework.lang.Nullable String b,
        @RequestPart @Nullable String c, @RequestParam(required = true) java.util.Optional<Integer> d,
        @RequestParam List<Optional<String>> e, @RequestParam Optional<String>[] f
        JAVA
      params.map(&.required).should eq([false, false, false, false, true, true])
      params[3].schema.try(&.data_type).should eq("integer")
    end

    it "respects a locally declared Optional type" do
      source = <<-JAVA
        class Optional<T> { T data; }
        class Example {
          void find(@RequestParam Optional<String> selection, @RequestParam java.util.Optional<String> text) {}
        }
        JAVA
      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      method_params(source, "Example", "find", "GET", nil, fields).map(&.required).should eq([true, false])
    end

    it "converts named query maps, cookies and parts as single values" do
      params = java_binding_params(<<-JAVA, %q(values.get("internal"); part.get("nested");))
        @RequestParam(name = "filter") Map<String,String> values,
        @CookieValue("prefs") Map<String,String> cookie, @RequestPart("meta") Map<String,Object> part,
        @RequestParam("settings") Optional<Map<String,String>> settings
        JAVA
      params.map(&.name).should eq(%w[filter prefs meta settings])
      params.map(&.param_type).should eq(%w[query cookie form query])
      params.map(&.required).should eq([true, true, true, false])
      params.all? { |param| param.schema.try(&.data_type) == "object" }.should be_true
    end

    it "only includes accessed keys for catch-all maps" do
      params = java_binding_params(<<-JAVA, %q(rows.get("page"); headers.getFirst("X-Trace");))
        @RequestParam SortedMap<String,String> rows, @RequestHeader("ignored") HttpHeaders headers,
        @RequestParam Optional<Map<String,String>> other
        JAVA
      params.map(&.name).should eq(%w[page X-Trace])
      params.map(&.param_type).should eq(%w[query header])
      params.map(&.required).should eq([nil, nil])
    end

    it "normalizes fully qualified Spring header constants" do
      params = java_binding_params(<<-JAVA)
        @RequestHeader(org.springframework.http.HttpHeaders.ETAG) String tag,
        @RequestHeader(name = org.springframework.http.HttpHeaders.IF_NONE_MATCH) String condition
        JAVA
      params.map(&.name).should eq(%w[ETag If-None-Match])
    end

    it "reads declarator dimensions and varargs without losing aliases or array rank" do
      params = java_binding_params(<<-JAVA)
        @RequestHeader Long counts[][], @RequestParam Map<String,String> entries[],
        @RequestParam("tag") String /* repeated */ ... values
        JAVA
      params.map(&.name).should eq(%w[counts entries tag])
      params.map(&.schema.try(&.data_type)).should eq(%w[array array array])
      params.map(&.schema.try(&.items.try(&.data_type))).should eq(%w[array object string])
    end

    it "binds optional multipart lists and servlet parts as form inputs" do
      params = java_binding_params(<<-JAVA)
        @RequestParam Optional<List<MultipartFile>> files, jakarta.servlet.http.Part file,
        javax.servlet.http.Part... attachments
        JAVA
      params.map(&.name).should eq(%w[files file attachments])
      params.map(&.param_type).should eq(%w[form form form])
      params.first.required.should be_false
    end

    it "distinguishes local DTOs from servlet types" do
      source = <<-JAVA
        class Part { public String title; }
        class Example {
          void find(Part model, jakarta.servlet.http.Part upload, other.Part ignored,
                    javax.servlet.http.HttpServletRequest request) {
            request.getHeader("X-Id");
          }
        }
        JAVA
      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      params = method_params(source, "Example", "find", "GET", nil, fields)
      params.map(&.name).should eq(%w[title upload X-Id])
      params.map(&.param_type).should eq(%w[query form header])
    end

    it "keeps qualified pagination groups distinct and serializes sort order" do
      params = java_binding_params(<<-JAVA)
        @Qualifier("pets") @PageableDefault(size = 25, direction = Sort.Direction.DESC, sort = {"title", /* tie */ "id"}) Pageable a,
        @PageableDefault(/* rows */ 12) @Qualifier(value = "owners") Pageable b
        JAVA
      params.map(&.name).should eq(%w[pets_page pets_size pets_sort owners_page owners_size owners_sort])
      params.map(&.value).should eq(["", "25", "title,id,desc", "", "12", ""])
    end

    it "normalizes Java integer literals without emitting expressions or partial defaults" do
      params = java_binding_params(<<-JAVA)
        @Qualifier("a") @PageableDefault(page = (0xA), value = 1_024) Pageable a,
        @Qualifier("b") @PageableDefault(page = 0, size = 010, sort = {UNKNOWN, "id"}) Pageable b,
        @Qualifier("c") @PageableDefault(Settings.SIZE) Pageable c
        JAVA
      params.map(&.value).should eq(["10", "1024", "", "0", "8", "", "", "", ""])
    end
  end

  describe "Java JSON schemas" do
    it "distinguishes Jackson character and byte buffers from ordinary arrays" do
      params = java_body_params(<<-JAVA)
        class Input {
          char[] text;
          byte [ ] [] files;
          Character[] letters;
          Byte[] numbers;
          java.lang.@Valid String @Size(2) [] names;
          int[
          ] counts;
        }
        JAVA
      params.map(&.schema.try(&.data_type)).should eq(%w[string array array array array array])
      params.skip(1).map(&.schema.try(&.items.try(&.data_type))).should eq(%w[string string integer string integer])
    end

    it "types JDK scalars without conflating a local declaration with its namesake" do
      params = java_body_params(<<-JAVA)
        class Integer { String label; }
        class Input {
          Integer local;
          java.lang.Integer standard;
          java.math.BigDecimal amount;
          java.lang.Number subtotal;
          java.util.UUID id;
          URI relative;
          java.net.URL link;
          StringBuilder message;
          AtomicLong count;
          java.util.concurrent.atomic.AtomicBoolean enabled;
          OptionalInt size;
          java.util.OptionalLong total;
          OptionalDouble weight;
          other.Integer foreign;
        }
        JAVA
      params.map(&.schema.try(&.data_type)).should eq([
        "object", "integer", "number", "number", "string", "string", "string", "string",
        "integer", "boolean", "integer", "integer", "number", nil,
      ])
      params.first.schema.not_nil!.properties.not_nil!.map(&.name).should eq(["label"])
    end

    it "keeps collection dimensions, upper bounds and optional values through annotated type arguments" do
      params = java_body_params(<<-JAVA)
        record Part(@JsonProperty("label") String title, @JsonIgnore int hidden) {}
        class Input {
          java.util.List <
            @Valid @Check(values = {"a)", "b<"}) Part
          > items;
          Deque<List<Boolean>> groups;
          java.util.Optional<Part> child;
          List<? extends Part> details;
          AtomicReference<List<Part>> ref;
          java.lang.Iterable</* String > */ Long> ids;
          LinkedList<Double> amounts;
          SortedSet<Long> keys;
        }
        JAVA
      params.map(&.schema.try(&.data_type)).should eq(%w[array array object array array array array array])
      params[1].schema.not_nil!.items.not_nil!.items.not_nil!.data_type.should eq("boolean")
      params[2].schema.not_nil!.properties.not_nil!.map(&.name).should eq(["label"])
      [0, 3, 4].each do |i|
        params[i].schema.not_nil!.items.not_nil!.properties.not_nil!.map(&.name).should eq(["label"])
      end
      params.last(3).map(&.schema.try(&.items.try(&.data_type))).should eq(%w[integer number integer])
    end

    it "leaves uncertain element types and dynamic map keys unspecified" do
      params = java_body_params(<<-JAVA)
        class List<T> { T data; }
        class Input {
          List<String> local;
          java.util.List<? super Long> lower;
          Set<?> any;
          Set raw;
          Map<String, Long> totals;
          java.util.List<LinkedHashMap<String, String>> rows;
        }
        JAVA
      params.first.schema.should be_nil
      params[1..3].each do |param|
        param.schema.not_nil!.data_type.should eq("array")
        param.schema.not_nil!.items.should be_nil
      end
      params[4].schema.not_nil!.data_type.should eq("object")
      params[4].schema.not_nil!.properties.should be_nil
      params[5].schema.not_nil!.items.not_nil!.data_type.should eq("object")
    end

    it "uses the nearest enclosing declaration for nested DTOs and cuts cycles through aliases" do
      params = java_body_params(<<-JAVA, "Outer.Input")
        class Outer {
          class Part { String label; }
          class Input { Part child; Input next; }
        }
        class Other { class Part { String wrong; } }
        JAVA
      params.first.schema.not_nil!.properties.not_nil!.map(&.name).should eq(["label"])
      params.last.schema.should be_nil
    end

    it "unwraps nested DTO bodies without assuming a lower bound or an arbitrary wrapper" do
      source = "record Input(String title) {}"
      ["List<@Valid Input>", "Optional<List<Input[]>>", "List<? extends Input>"].each do |body|
        java_body_params(source, body).map(&.name).should eq(["title"])
      end
      ["List<? super Input>", "List<? super demo.Input>", "other.List<Input>", "Container<Input>"].each do |body|
        java_body_params(source, body).should be_empty
      end
      java_body_params("class UUID { String id; }", "UUID").map(&.name).should eq(["id"])
      java_body_params("class String { int length; }", "String").map(&.name).should eq(["length"])
    end

    it "keeps object properties independent across sibling expansions" do
      params = java_body_params(<<-JAVA)
        class Child { int n = 3; @JsonIgnore String hidden; }
        class Input { Child left; Child right; }
        JAVA
      left = params.first.schema.not_nil!.properties.not_nil!
      right = params.last.schema.not_nil!.properties.not_nil!
      left.clear
      right.map(&.name).should eq(["n"])
      right.first.value.should eq("3")
    end

    it "preserves array rank for annotated record components and varargs" do
      params = java_body_params("record Input(Set<@Valid Integer> values, List<@Valid String>... groups) {}")
      params.first.schema.not_nil!.items.not_nil!.data_type.should eq("integer")
      params.last.schema.not_nil!.items.not_nil!.items.not_nil!.data_type.should eq("string")
    end

    it "bounds wide graphs without dropping later top-level keys" do
      fields = (1..65).join { |i| "int n#{i};" }
      members = (1..65).join { |i| "Child child#{i};" }
      params = java_body_params("class Child { #{fields} } class Input { #{members} boolean last; }")
      params.size.should eq(66)
      params.first.schema.not_nil!.properties.not_nil!.size.should eq(65)
      params[64].schema.not_nil!.data_type.should eq("object")
      params[64].schema.not_nil!.properties.should be_nil
      params.last.schema.not_nil!.data_type.should eq("boolean")
    end
  end

  describe ".extract_package_name" do
    it "returns the dotted package name from a declaration" do
      source = <<-JAVA
        package com.example.api;
        class A {}
        JAVA
      Noir::TreeSitterJavaParameterExtractor.extract_package_name(source).should eq("com.example.api")
    end

    it "returns the empty string when the file has no package declaration" do
      Noir::TreeSitterJavaParameterExtractor.extract_package_name("class A {}").should eq("")
    end
  end

  describe ".extract_imports" do
    it "returns each non-static import as an ImportDecl" do
      source = <<-JAVA
        package com.example;

        import com.example.dto.UserDto;
        import com.example.dto.OrderDto;
        JAVA

      imports = Noir::TreeSitterJavaParameterExtractor.extract_imports(source)
      paths = imports.map(&.path)
      paths.should contain("com.example.dto.UserDto")
      paths.should contain("com.example.dto.OrderDto")
      imports.none?(&.wildcard?).should be_true
    end

    it "flags star imports via wildcard?" do
      source = <<-JAVA
        package com.example;
        import com.example.dto.*;
        JAVA

      imports = Noir::TreeSitterJavaParameterExtractor.extract_imports(source)
      imports.size.should eq(1)
      imports.first.wildcard?.should be_true
      imports.first.path.should eq("com.example.dto")
    end

    it "skips `import static …` since static imports don't contribute DTOs" do
      source = <<-JAVA
        package com.example;
        import static org.springframework.web.bind.MyMath.PI;
        import com.example.dto.UserDto;
        JAVA

      imports = Noir::TreeSitterJavaParameterExtractor.extract_imports(source)
      imports.map(&.path).should eq(["com.example.dto.UserDto"])
    end
  end

  describe ".extract_class_fields" do
    it "keeps each declarator's initializer and dimensions, ignoring brackets in annotations" do
      source = <<-JAVA
        class Coordinates {
          public int x = 1, y, z = 9;
          @JsonIgnore private int xs @Label("[") [], size, grid[][];
          static int a, b;
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Coordinates"]
      fields.map(&.name).should eq(%w[x y z xs size grid])
      fields.map(&.init_value).should eq(["1", "", "9", "", "", ""])
      fields.map(&.type_name).should eq(["int", "int", "int", "int[]", "int", "int[][]"])
      fields.select(&.json_ignored?).map(&.name).should eq(%w[xs size grid])
    end

    it "links public Spring setters by bean name and parameter count" do
      source = <<-JAVA
        class Options {
          private String URL, label, text, größe, hidden, code;
          public void setURL(String v) {}
          public void setLabel(/* label */ String v) {}
          @JsonProperty("wrong") public void setText(String a, String b) {}
          public void setText() {}
          public void setGröße(String v) {}
          private void setHidden(String v) {}
          public static void setCode(String v) {}
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Options"]
      fields.select(&.has_setter?).map(&.name).should eq(%w[URL label größe code])
      fields.map(&.json_name).should eq(%w[URL label text größe hidden code])
    end

    it "applies ignore markers only on valid getter signatures" do
      source = <<-JAVA
        class Flags {
          int a, b, c, d;
          @JsonIgnore public static int getA() { return 0; }
          @JsonIgnore public void getB() {}
          @JsonIgnore public String isC() { return ""; }
          @JsonIgnore public int getD(/* no parameters */) { return d; }
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Flags"]
      fields.select(&.json_ignored?).map(&.name).should eq(["d"])
    end

    it "reads Jackson options from their argument nodes and keeps explicit transient inputs" do
      source = <<-JAVA
        @JsonIgnoreProperties(value = "internal" /* allowSetters = true */)
        class Item {
          @JsonProperty(defaultValue = "access = READ_ONLY") String text;
          @JsonProperty(access = Access. /* mode */ READ_ONLY) int stamp;
          @JsonSetter("label") transient String displayName;
          @JsonSetter transient int sequence;
          transient int cached;
          int internal;
        }
        record Flag(@JsonIgnore(value = /* keep */ false) boolean active) {}
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      fields["Item"].reject(&.json_ignored?).map(&.json_name).should eq(%w[text label sequence])
      fields["Flag"].first.json_ignored?.should be_false
    end

    it "respects Lombok setter levels, field overrides and final initializers" do
      source = <<-JAVA
        @Data class Item {
          @Setter(AccessLevel.NONE) private int id;
          @Setter(value = AccessLevel.PRIVATE) private String memo;
          private String title;
          private final int version = 1;
        }
        @Setter(AccessLevel.PROTECTED) class Choice {
          private int limit;
          @lombok.Setter private boolean isActive;
        }
        @Value class Label {
          String text;
          String kind = "constant";
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      fields["Item"].select(&.has_setter?).map(&.name).should eq(["title"])
      fields["Choice"].select(&.has_setter?).map(&.name).should eq(["active"])
      fields["Label"].select(&.has_setter?).map(&.name).should eq(["text"])
    end

    it "indexes visible member types without leaking local fields or supertypes" do
      source = <<-JAVA
        class Item extends Parent { int real; }
        class Container {
          void work() {
            class Item extends Other { int wrong; }
            record Local(int x) {}
          }
          Object callback = new Object() { class Internal { int x; } };
        }
        @interface Mark { class Nested { int n; } }
        enum Choice { A; record Entry(int id) {} }
        JAVA

      Noir::TreeSitter.parse_java(source) do |root|
        fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields_from(root, source)
        fields["Item"].map(&.name).should eq(["real"])
        fields.has_key?("Local").should be_false
        fields.has_key?("Internal").should be_false
        fields["Mark.Nested"].first.name.should eq("n")
        fields["Choice.Entry"].first.name.should eq("id")
        Noir::TreeSitterJavaParameterExtractor.extract_class_supertypes_from(root, source).should eq({"Item" => "Parent"})
      end
    end

    it "keeps Jackson metadata on record components including varargs" do
      source = <<-JAVA
        @JsonRootName(namespace = ")", value = "group(s)")
        @JsonNaming(/* style */ PropertyNamingStrategies.SnakeCaseStrategy.class)
        record Group(String groupName, @JsonProperty("tags") String... tagNames) {}
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Group"]
      fields.map(&.json_name).should eq(%w[group_name tags])
      fields.last.type_name.should eq("String[]")
      fields.last.json_root.should eq("group(s)")
    end

    it "keeps explicit setter names separate from ignored members and partial string expressions" do
      source = <<-JAVA
        @JsonIgnoreProperties({"prefix" + SUFFIX, "hidden"})
        class Item {
          String prefix;
          String hidden;
          @JsonIgnore @JsonProperty("out") int count;
          int code;
          @JsonSetter("input") @JsonProperty("output") public void setCode(int value) {}
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Item"]
      fields.reject(&.json_ignored?).map(&.json_name).should eq(%w[prefix input])
    end

    it "separates JSON and bean binding when expanding a multi-field declaration" do
      dto = <<-JAVA
        class Input {
          @Setter private String first, second;
          @JsonSetter("wire") private int number;
          private transient int state;
          @JsonProperty("other") public static void setState(int value) {}
        }
        JAVA
      source = <<-JAVA
        class Example {
          void save(@RequestBody Input body) {}
          void find(Input form) {}
        }
        JAVA
      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(dto)
      method_params(source, "Example", "save", "POST", "json", fields).map(&.name).should eq(%w[first second wire])
      method_params(source, "Example", "find", "GET", nil, fields).map(&.name).should eq(%w[first second state])
    end

    it "captures public fields with their access modifier and setter status" do
      source = <<-JAVA
        class UserDto {
            public String name;
            private int age;
            public void setAge(int age) { this.age = age; }
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["UserDto"]
      name = fields.find!(&.name.== "name")
      age = fields.find!(&.name.== "age")

      name.access_modifier.should eq("public")
      name.has_setter?.should be_false

      # `age` is private but has a setter → DTO expansion still picks
      # it up via setter detection.
      age.access_modifier.should eq("private")
      age.has_setter?.should be_true
    end

    it "captures initializer text for fields with default values" do
      source = <<-JAVA
        class UserDto {
            public String name = "default";
            public int age = 18;
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["UserDto"]
      name_field = fields.find!(&.name.== "name")
      age_field = fields.find!(&.name.== "age")
      name_field.init_value.should contain("default")
      age_field.init_value.should eq("18")
    end

    it "omits classes that declare no fields" do
      source = <<-JAVA
        class Empty {
            public void method() {}
        }
        JAVA
      Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source).has_key?("Empty").should be_false
    end

    it "indexes multiple classes in the same file separately" do
      source = <<-JAVA
        class A { public String a; }
        class B { public int b; }
        JAVA

      results = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      results.keys.sort!.should eq(["A", "B"])
      results["A"].first.name.should eq("a")
      results["B"].first.name.should eq("b")
    end

    it "treats every field on a Lombok @Data class as setter-backed" do
      # Lombok synthesises the setters at compile time, so the source
      # has none — without special-casing the annotation a `@Data` DTO
      # would expand to zero body params.
      source = <<-JAVA
        import lombok.Data;
        @Data
        class PhotoRequest {
            private String title;
            private String url;
            private Long albumId;
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["PhotoRequest"]
      fields.map(&.name).should eq(["title", "url", "albumId"])
      fields.all?(&.has_setter?).should be_true
    end

    it "recognises @Setter and @Value as field-binding annotations" do
      ["@Setter", "@Value"].each do |lombok_ann|
        source = lombok_ann + "\nclass Dto {\n    private String name;\n}\n"
        fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Dto"]
        fields.find!(&.name.== "name").has_setter?.should be_true
      end
    end

    it "excludes static fields (constants are never request params)" do
      # `serialVersionUID` and `public static` config keys must not be
      # surfaced as body parameters, even on a Lombok @Data class where
      # every instance field becomes settable.
      source = <<-JAVA
        import lombok.Data;
        @Data
        class Category {
            private static final long serialVersionUID = 1L;
            public static final String TYPE = "category";
            private Long id;
            private String name;
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["Category"]
      fields.map(&.name).should eq(["id", "name"])
    end

    it "marks the keys a class-level @JsonIgnoreProperties names as JSON-ignored, unless allowSetters keeps them" do
      source = <<-JAVA
        @JsonIgnoreProperties({"secret", "internalNote"})
        class ItemDto {
            public String name;
            public String secret;
            public String internalNote;
        }

        @JsonIgnoreProperties(value = {"cached_label"}, ignoreUnknown = true)
        @JsonNaming(PropertyNamingStrategies.SnakeCaseStrategy.class)
        class OrderDto {
            public String title;
            public String cachedLabel;
        }

        @JsonIgnoreProperties("token")
        record LoginDto(String user, String token) {}

        @JsonIgnoreProperties(value = {"password"}, allowSetters = true)
        class SignupDto {
            public String user;
            public String password;
        }
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      fields["ItemDto"].select(&.json_ignored?).map(&.name).should eq(["secret", "internalNote"])
      fields["OrderDto"].select(&.json_ignored?).map(&.name).should eq(["cachedLabel"])
      fields["LoginDto"].select(&.json_ignored?).map(&.name).should eq(["token"])
      fields["SignupDto"].select(&.json_ignored?).map(&.name).should eq([] of String)
    end

    it "marks a @JsonProperty(access = READ_ONLY) property as JSON-ignored, but not a WRITE_ONLY one" do
      source = <<-JAVA
        class ItemDto {
            public String title;
            @JsonProperty(access = JsonProperty.Access.READ_ONLY)
            public String stamp;
            @JsonProperty(value = "pin", access = Access.WRITE_ONLY)
            public String pin;
            private String revision;
            @JsonProperty(access = JsonProperty.Access.READ_ONLY)
            public String getRevision() { return revision; }
            private String label;
            @JsonProperty(access = JsonProperty.Access.READ_ONLY)
            public void setLabel(String label) { this.label = label; }
        }

        record OrderDto(String name, @JsonProperty(access = JsonProperty.Access.READ_ONLY) String stamp) {}
        JAVA

      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
      fields["ItemDto"].select(&.json_ignored?).map(&.name).should eq(["stamp", "revision", "label"])
      # The READ_ONLY setter is still a setter for form binding.
      fields["ItemDto"].find { |field| field.name == "label" }.try(&.has_setter?).should be_true
      fields["OrderDto"].select(&.json_ignored?).map(&.name).should eq(["stamp"])
    end
  end

  describe ".extract_consumes_from" do
    it "returns \"json\" for APPLICATION_JSON_VALUE" do
      source = <<-JAVA
        class C {
            @PostMapping(value = "/x", consumes = MediaType.APPLICATION_JSON_VALUE)
            public void m() {}
        }
        JAVA
      Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_consumes_from(root, source, "C", "m") }.should eq("json")
    end

    it "returns \"form\" for APPLICATION_FORM_URLENCODED_VALUE" do
      source = <<-JAVA
        class C {
            @PostMapping(value = "/x", consumes = MediaType.APPLICATION_FORM_URLENCODED_VALUE)
            public void m() {}
        }
        JAVA
      Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_consumes_from(root, source, "C", "m") }.should eq("form")
    end

    it "returns nil when no consumes attribute is set" do
      source = <<-JAVA
        class C {
            @PostMapping("/x")
            public void m() {}
        }
        JAVA
      Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_consumes_from(root, source, "C", "m") }.should be_nil
    end

    it "returns nil when the method isn't found" do
      source = "class C { public void m() {} }"
      Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_consumes_from(root, source, "C", "missing") }.should be_nil
    end
  end

  describe ".extract_feign_client_classes_from" do
    it "captures every @FeignClient-annotated class/interface" do
      source = <<-JAVA
        @FeignClient(name = "users")
        interface UsersClient { @GetMapping("/u") String show(); }

        @FeignClient
        interface OrdersClient {}

        class Plain {}
        JAVA

      result = Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_feign_client_classes_from(root, source) }
      result.includes?("UsersClient").should be_true
      result.includes?("OrdersClient").should be_true
      result.includes?("Plain").should be_false
    end

    it "returns an empty set when no @FeignClient is present" do
      source = "class A {}"
      Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_feign_client_classes_from(root, source) }.should be_empty
    end
  end

  describe ".extract_method_parameters_from" do
    it "picks up @RequestParam-annotated args as query params" do
      source = <<-JAVA
        class Controller {
            @GetMapping("/search")
            public String search(@RequestParam String q, @RequestParam int page) {
                return q;
            }
        }
        JAVA

      params = method_params(
        source, "Controller", "search", "GET", nil,
        Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      )
      names = params.map(&.name).sort!
      names.should eq(["page", "q"])
      params.all? { |p| p.param_type == "query" }.should be_true
    end

    it "skips @PathVariable args (they're part of the URL pattern, not a query param)" do
      # Path variables are surfaced via the route URL (`/users/{id}`),
      # not the params list — legacy behaviour preserved so v0 output
      # stays stable across the tree-sitter rewrite.
      source = <<-JAVA
        class Controller {
            @GetMapping("/users/{id}")
            public String show(@PathVariable Long id) {
                return id.toString();
            }
        }
        JAVA

      params = method_params(
        source, "Controller", "show", "GET", nil,
        Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      )
      params.should be_empty
    end

    it "picks up @RequestHeader-annotated args as header params" do
      source = <<-JAVA
        class Controller {
            @GetMapping("/x")
            public String show(@RequestHeader("X-Trace") String trace) {
                return trace;
            }
        }
        JAVA

      params = method_params(
        source, "Controller", "show", "GET", nil,
        Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      )
      trace = params.find { |p| p.name == "X-Trace" || p.name == "trace" }
      trace.should_not be_nil
      trace.not_nil!.param_type.should eq("header")
    end

    it "returns an empty list when method not found" do
      source = "class C { public void m() {} }"
      params = method_params(
        source, "C", "missing", "GET", nil,
        Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      )
      params.should be_empty
    end

    it "expands a Lombok @RequestBody DTO into one param per field" do
      # End-to-end: a `@Data` request DTO has no source-level setters,
      # yet every field must surface as a body param. Regression guard
      # for the common Spring shape where this previously yielded `[]`.
      dto_source = <<-JAVA
        import lombok.Data;
        @Data
        class PostRequest {
            private String title;
            private String body;
            private Long categoryId;
        }
        JAVA
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(dto_source)

      controller = <<-JAVA
        class PostController {
            @PostMapping("/posts")
            public String add(@RequestBody PostRequest req) { return ""; }
        }
        JAVA

      params = method_params(
        controller, "PostController", "add", "POST", "json", class_fields
      )
      params.map(&.name).should eq(["title", "body", "categoryId"])
      params.all? { |p| p.param_type == "json" }.should be_true
    end

    it "names JSON body fields by @JsonProperty, form fields by the Java name" do
      dto_source = <<-JAVA
        import lombok.Data;
        import com.fasterxml.jackson.annotation.JsonProperty;
        @Data
        class ProfileRequest {
            @JsonProperty("display_name")
            private String displayName;
            @JsonProperty(value = "e_mail")
            private String email;
            private Integer age;
        }
        record ProfileRecord(@JsonProperty("nick_name") String nickName, int age) {}
        JAVA
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(dto_source)

      controller = <<-JAVA
        class ProfileController {
            @PostMapping("/profile")
            public String add(@RequestBody ProfileRequest req) { return ""; }
            @PostMapping("/record")
            public String rec(@RequestBody ProfileRecord req) { return ""; }
            @PostMapping("/form")
            public String form(@ModelAttribute ProfileRequest req) { return ""; }
        }
        JAVA

      method_params(controller, "ProfileController", "add", "POST", "json", class_fields)
        .map(&.name).should eq(["display_name", "e_mail", "age"])
      method_params(controller, "ProfileController", "rec", "POST", "json", class_fields)
        .map(&.name).should eq(["nick_name", "age"])
      method_params(controller, "ProfileController", "form", "POST", "form", class_fields)
        .map(&.name).should eq(["displayName", "email", "age"])
    end

    it "names a primitive boolean isX field by its bean property x" do
      # Lombok and hand-written accessors for `boolean isPaid` are
      # `isPaid()` / `setPaid()`, so Jackson and WebDataBinder bind `paid`.
      # A `Boolean` wrapper gets `getIsGift()` / `setIsGift()`, and
      # `@JsonProperty` names the JSON key itself. `@Value` has no setters:
      # its constructor binds the field name. An acronym (`isURL`) keeps
      # its name, as `Introspector.decapitalize` would not lowercase it.
      dto_source = <<-JAVA
        import lombok.Data;
        import com.fasterxml.jackson.annotation.JsonProperty;
        @Data
        class Order {
            private boolean isPaid;
            private Boolean isGift;
            @JsonProperty("isPinned") private boolean isPinned;
            private boolean active;
            private boolean isURL;
        }
        @Value
        class Badge {
            boolean isActive;
            String label;
        }
        class Item {
            private boolean isHidden;
            private boolean isFeatured;
            public boolean isHidden() { return isHidden; }
            public void setHidden(boolean v) { isHidden = v; }
            public void setIsFeatured(boolean v) { isFeatured = v; }
        }
        JAVA
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(dto_source)

      controller = <<-JAVA
        class DemoController {
            @PostMapping("/orders")
            public String add(@RequestBody Order req) { return ""; }
            @GetMapping("/orders")
            public String list(Order req) { return ""; }
            @GetMapping("/items")
            public String items(Item req) { return ""; }
            @PostMapping("/badges")
            public String badges(@RequestBody Badge req) { return ""; }
            @GetMapping("/badges")
            public String findBadges(Badge req) { return ""; }
        }
        JAVA

      method_params(controller, "DemoController", "add", "POST", "json", class_fields)
        .map(&.name).should eq(["paid", "isGift", "isPinned", "active", "isURL"])
      method_params(controller, "DemoController", "list", "GET", nil, class_fields)
        .map(&.name).should eq(["paid", "isGift", "isPinned", "active", "isURL"])
      method_params(controller, "DemoController", "items", "GET", nil, class_fields)
        .map(&.name).should eq(["hidden", "isFeatured"])
      method_params(controller, "DemoController", "badges", "POST", "json", class_fields)
        .map(&.name).should eq(["isActive", "label"])
      method_params(controller, "DemoController", "findBadges", "GET", nil, class_fields)
        .map(&.name).should eq(["isActive", "label"])
    end

    it "resolves a qualified nested DTO type to the nested class it names" do
      dto_source = <<-JAVA
        public class UserDto {
            public static class Request { public String userName; public String email; }
        }
        public class OrderDto {
            public static class Request { public Long itemId; public int quantity; }
        }
        public class Model { public String secret; }
        JAVA
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(dto_source)

      controller = <<-JAVA
        class DemoController {
            @PostMapping("/users")
            public String users(@RequestBody UserDto.Request req) { return ""; }
            @PostMapping("/orders")
            public String orders(@RequestBody OrderDto.Request req) { return ""; }
            @PostMapping("/orders/bulk")
            public String bulk(@RequestBody List<OrderDto.Request> reqs) { return ""; }
            @GetMapping("/orders/search")
            public String search(OrderDto.Request req) { return ""; }
            @GetMapping("/model")
            public String model(org.example.Model model) { return ""; }
        }
        JAVA

      method_params(controller, "DemoController", "users", "POST", "json", class_fields)
        .map(&.name).should eq(["userName", "email"])
      method_params(controller, "DemoController", "orders", "POST", "json", class_fields)
        .map(&.name).should eq(["itemId", "quantity"])
      method_params(controller, "DemoController", "bulk", "POST", "json", class_fields)
        .map(&.name).should eq(["itemId", "quantity"])
      method_params(controller, "DemoController", "search", "GET", nil, class_fields)
        .map { |p| {p.name, p.param_type} }.should eq([{"itemId", "query"}, {"quantity", "query"}])
      # A fully-qualified framework type does not bind a project class
      # that only shares its simple name.
      method_params(controller, "DemoController", "model", "GET", nil, class_fields).should be_empty
    end
  end

  describe "implicit (un-annotated) parameter binding" do
    empty_fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new

    it "binds an un-annotated scalar on GET as a query param" do
      source = <<-JAVA
        class C {
            @GetMapping("/hr")
            public List<Hr> getAllHrs(String keywords) { return null; }
        }
        JAVA
      params = method_params(
        source, "C", "getAllHrs", "GET", nil, empty_fields
      )
      params.map { |p| {p.name, p.param_type} }.should eq([{"keywords", "query"}])
    end

    it "binds an un-annotated wrapper-array on DELETE as a query param" do
      source = <<-JAVA
        class C {
            @DeleteMapping("/")
            public RespBean deleteByIds(Integer[] ids) { return null; }
        }
        JAVA
      params = method_params(
        source, "C", "deleteByIds", "DELETE", nil, empty_fields
      )
      params.map { |p| {p.name, p.param_type} }.should eq([{"ids", "query"}])
    end

    it "binds an un-annotated scalar on POST as a form param" do
      source = <<-JAVA
        class C {
            @PostMapping("/login")
            public String login(String username, String password) { return ""; }
        }
        JAVA
      params = method_params(
        source, "C", "login", "POST", nil, empty_fields
      )
      params.map { |p| {p.name, p.param_type} }.should eq([{"username", "form"}, {"password", "form"}])
    end

    it "emits an annotated wrapper-array param (@RequestParam Integer[])" do
      source = <<-JAVA
        class C {
            @GetMapping("/x")
            public String x(@RequestParam Integer[] ids) { return ""; }
        }
        JAVA
      params = method_params(
        source, "C", "x", "GET", nil, empty_fields
      )
      params.map { |p| {p.name, p.param_type} }.should eq([{"ids", "query"}])
    end

    it "drops an @AuthenticationPrincipal command object instead of expanding its fields" do
      source = <<-JAVA
        class C {
            @PostMapping("/articles")
            public Object create(@RequestBody NewArticle a, @AuthenticationPrincipal User user) { return null; }
        }
        JAVA
      class_fields = {
        "NewArticle" => [Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("title", "private", true, "")],
        "User"       => [Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("password", "private", true, "")],
      }
      params = method_params(
        source, "C", "create", "POST", nil, class_fields
      )
      params.map(&.name).should eq(["title"])
    end

    it "skips support objects supplied by path-only @ModelAttribute methods" do
      source = <<-JAVA
        @RequestMapping("/owners/{ownerId}")
        class PetController {
            @ModelAttribute("owner")
            public Owner findOwner(@PathVariable("ownerId") int ownerId) { return null; }

            @GetMapping("/pets/new")
            public String init(Owner owner, Model model) { return ""; }

            @PostMapping("/pets/new")
            public String create(Owner owner, @Valid Pet pet, BindingResult result) { return ""; }
        }
        JAVA
      class_fields = {
        "Owner" => [
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("firstName", "private", true, ""),
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("lastName", "private", true, ""),
        ],
        "Pet" => [
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("name", "private", true, ""),
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("birthDate", "private", true, ""),
        ],
      }

      get_params = method_params(
        source, "PetController", "init", "GET", nil, class_fields
      )
      get_params.should be_empty

      post_params = method_params(
        source, "PetController", "create", "POST", nil, class_fields
      )
      post_params.map { |p| {p.name, p.param_type} }.should eq([
        {"name", "form"},
        {"birthDate", "form"},
      ])
    end

    it "keeps optional @ModelAttribute form objects bindable" do
      source = <<-JAVA
        class OwnerController {
            @ModelAttribute("owner")
            public Owner findOwner(@PathVariable(name = "ownerId", required = false) Integer ownerId) { return null; }

            @GetMapping("/owners")
            public String search(@RequestParam(defaultValue = "1") int page, Owner owner, BindingResult result) { return ""; }
        }
        JAVA
      class_fields = {
        "Owner" => [
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("firstName", "private", true, ""),
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("lastName", "private", true, ""),
        ],
      }
      params = method_params(
        source, "OwnerController", "search", "GET", nil, class_fields
      )
      params.map { |p| {p.name, p.param_type} }.should eq([
        {"page", "query"},
        {"firstName", "query"},
        {"lastName", "query"},
      ])
    end

    it "skips model.put support objects from @ModelAttribute supplier bodies" do
      source = <<-JAVA
        class VisitController {
            @ModelAttribute("visit")
            public Visit load(@PathVariable int ownerId, Map<String, Object> model) {
                Owner owner = owners.findById(ownerId).get();
                model.put("owner", owner);
                return new Visit();
            }

            @PostMapping("/visits")
            public String create(@ModelAttribute Owner owner, @Valid Visit visit, BindingResult result) { return ""; }
        }
        JAVA
      class_fields = {
        "Owner" => [
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("firstName", "private", true, ""),
        ],
        "Visit" => [
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("date", "private", true, ""),
          Noir::TreeSitterJavaParameterExtractor::FieldInfo.new("description", "private", true, ""),
        ],
      }
      params = method_params(
        source, "VisitController", "create", "POST", nil, class_fields
      )
      params.map { |p| {p.name, p.param_type} }.should eq([
        {"date", "form"},
        {"description", "form"},
      ])
    end

    it "skips framework argument-resolver types not present in the DTO index" do
      source = <<-JAVA
        class C {
            @GetMapping("/")
            public String list(Principal principal, Model model, String q) { return ""; }
        }
        JAVA
      params = method_params(
        source, "C", "list", "GET", nil, empty_fields
      )
      params.map(&.name).should eq(["q"])
    end
  end

  describe "@RequestBody field-visibility binding" do
    # A Lombok `@Getter`-only DTO has private fields and no setters.
    getter_dto = <<-JAVA
      class Body {
          private String email;
          private String password;
      }
      JAVA

    it "expands every field for a JSON @RequestBody even without setters" do
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(getter_dto)
      source = <<-JAVA
        class C {
            @PostMapping("/login")
            public String login(@RequestBody Body body) { return ""; }
        }
        JAVA
      params = method_params(
        source, "C", "login", "POST", nil, class_fields
      )
      params.map { |p| {p.name, p.param_type} }.sort!.should eq([{"email", "json"}, {"password", "json"}])
    end

    it "keeps the setter/public gate for un-annotated form binding" do
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(getter_dto)
      source = <<-JAVA
        class C {
            @PostMapping("/login")
            public String login(Body body) { return ""; }
        }
        JAVA
      params = method_params(
        source, "C", "login", "POST", nil, class_fields
      )
      params.should be_empty
    end

    it "keeps @RequestBody json after a preceding query/header/cookie/form param" do
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(getter_dto)
      source = <<-JAVA
        class C {
            @PostMapping("/a")
            public void a(@RequestParam("flag") boolean flag, @RequestBody Body body) {}
            @PostMapping("/c")
            public void c(@RequestHeader("X-T") String t, @RequestBody Body body) {}
            @PostMapping("/g")
            public void g(@CookieValue("sid") String sid, @RequestBody Body body) {}
            @PostMapping("/d")
            public void d(String plain, @RequestBody Body body) {}
        }
        JAVA
      # `plain` binds implicitly; next to a JSON body it can only be query (#3271).
      {"a" => {"flag", "query"}, "c" => {"X-T", "header"}, "g" => {"sid", "cookie"}, "d" => {"plain", "query"}}.each do |method, first|
        params = method_params(source, "C", method, "POST", nil, class_fields)
        params.map { |p| {p.name, p.param_type} }.should eq([first, {"email", "json"}, {"password", "json"}])
      end
    end

    it "leaves a sticky query carry-over intact past a @RequestBody" do
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(getter_dto)
      source = <<-JAVA
        class C {
            @PostMapping("/s")
            public void s(@RequestParam("q") String q, @RequestBody Body body, int page) {}
        }
        JAVA
      params = method_params(source, "C", "s", "POST", nil, class_fields)
      params.map { |p| {p.name, p.param_type} }.should eq([
        {"q", "query"}, {"email", "json"}, {"password", "json"}, {"page", "query"},
      ])
    end

    it "does not invent a form field for a raw string body" do
      source = <<-JAVA
        class C {
            @PostMapping(value = "/f", consumes = MediaType.APPLICATION_FORM_URLENCODED_VALUE)
            public void f(@RequestParam("flag") boolean flag, @RequestBody String body) {}
        }
        JAVA
      no_fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      params = method_params(source, "C", "f", "POST", "form", no_fields)
      params.map { |p| {p.name, p.param_type} }.should eq([{"flag", "query"}])
    end

    it "infers literal keys read from a Jackson JsonNode parsed from a raw body" do
      source = <<-JAVA
        import com.fasterxml.jackson.databind.JsonNode;
        import com.fasterxml.jackson.databind.ObjectMapper;
        class C {
            ObjectMapper mapper = new ObjectMapper();
            @PostMapping("/f")
            public void f(@RequestBody String jsonBody) throws Exception {
                JsonNode data = mapper.readTree(jsonBody);
                data.get("paymentKey").asText();
            }
        }
        JAVA
      no_fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
      params = method_params(source, "C", "f", "POST", "json", no_fields)
      params.map { |p| {p.name, p.param_type} }.should eq([{"paymentKey", "json"}])
    end
  end

  describe "record DTO components" do
    it "indexes record components as bindable fields" do
      source = <<-JAVA
        public record CreateArticle(String title, String description, int rank) {}
        JAVA
      fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)["CreateArticle"]
      fields.map(&.name).should eq(["title", "description", "rank"])
    end

    it "expands a record @RequestBody into its components" do
      record_src = <<-JAVA
        public record Body(String email, String password) {}
        JAVA
      class_fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(record_src)
      source = <<-JAVA
        class C {
            @PostMapping("/login")
            public String login(@RequestBody Body body) { return ""; }
        }
        JAVA
      params = method_params(
        source, "C", "login", "POST", nil, class_fields
      )
      params.map(&.name).sort!.should eq(["email", "password"])
    end
  end

  describe "overloaded handler disambiguation" do
    overloaded = <<-JAVA
      class VisitResource {
          @GetMapping("owners/*/pets/{petId}/visits")
          public List<Visit> read(@PathVariable int petId) { return null; }

          @GetMapping("pets/visits")
          public Visits read(@RequestParam List<Integer> petIds) { return null; }
      }
      JAVA

    empty_fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new

    it "selects the overload whose body contains the route annotation line" do
      # The second `read` overload's @GetMapping is on line 5 (0-based 4).
      params = method_params(
        overloaded, "VisitResource", "read", "GET", nil, empty_fields, 4
      )
      params.map(&.name).should eq(["petIds"])
    end

    it "falls back to the first overload without a line hint" do
      params = method_params(
        overloaded, "VisitResource", "read", "GET", nil, empty_fields
      )
      # First `read` takes a @PathVariable, which is not emitted as a param.
      params.should be_empty
    end
  end

  describe ".extract_class_supertypes_from" do
    it "maps each class to its superclass simple name" do
      source = <<-JAVA
        class Owner extends Person {}
        class Person extends BaseEntity {}
        class BaseEntity {}
        class Standalone {}
        JAVA
      supers = Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_class_supertypes_from(root, source) }
      supers["Owner"].should eq("Person")
      supers["Person"].should eq("BaseEntity")
      supers.has_key?("BaseEntity").should be_false
      supers.has_key?("Standalone").should be_false
    end

    it "strips package qualifiers and generic arguments" do
      source = <<-JAVA
        class Page extends org.example.base.AbstractPage<Item> {}
        JAVA
      Noir::TreeSitter.parse_java(source) { |root| Noir::TreeSitterJavaParameterExtractor.extract_class_supertypes_from(root, source) }["Page"].should eq("AbstractPage")
    end
  end

  describe "TreeSitterJavaDtoIndex cross-file inheritance" do
    it "propagates an ignored unwrapped parent only to JSON binding" do
      source = <<-JAVA
        class Details { public String label; }
        class Input {
          @JsonUnwrapped @JsonIgnore public Details hidden;
          @JsonUnwrapped(prefix = "shown_") public Details shown;
        }
        JAVA
      index = Noir::TreeSitterJavaDtoIndex.new.build_for("Input.java", source)
      fields = index["Input"]
      fields.map(&.name).should eq(%w[hidden.label shown.label])
      fields.reject(&.json_ignored?).map(&.json_name).should eq(["shown_label"])
    ensure
      Noir::TreeSitterJavaDtoIndex.clear_cache!
    end

    it "merges inherited fields from a superclass defined in another package" do
      Noir::TreeSitterJavaDtoIndex.clear_cache!
      tmp = File.tempname("noir-dto-inherit")
      Dir.mkdir_p(File.join(tmp, "src/main/java/com/example/web"))
      Dir.mkdir_p(File.join(tmp, "src/main/java/com/example/model"))

      controller_path = File.join(tmp, "src/main/java/com/example/web/OwnerController.java")
      owner_path = File.join(tmp, "src/main/java/com/example/web/Owner.java")
      person_path = File.join(tmp, "src/main/java/com/example/model/Person.java")

      File.write(controller_path, <<-JAVA)
        package com.example.web;
        class OwnerController {
            public String create(Owner owner) { return ""; }
        }
        JAVA
      File.write(owner_path, <<-JAVA)
        package com.example.web;
        import com.example.model.Person;
        public class Owner extends Person {
            private String city;
            public String getCity() { return city; }
            public void setCity(String city) { this.city = city; }
        }
        JAVA
      File.write(person_path, <<-JAVA)
        package com.example.model;
        public class Person {
            private String firstName;
            private String lastName;
            public void setFirstName(String firstName) { this.firstName = firstName; }
            public void setLastName(String lastName) { this.lastName = lastName; }
        }
        JAVA

      controller_src = File.read(controller_path)
      index = Noir::TreeSitterJavaDtoIndex.new.build_for(controller_path, controller_src)
      index["Owner"]?.should_not be_nil
      index["Owner"].map(&.name).should eq(["city", "firstName", "lastName"])
    ensure
      FileUtils.rm_rf(tmp) if tmp
      Noir::TreeSitterJavaDtoIndex.clear_cache!
    end
  end
end

describe "Spring request accessor arguments" do
  it "skips comments and resolves literal expressions at direct and forwarded reads" do
    source = <<-JAVA
      class Controller {
          @GetMapping("/pick")
          String pick(HttpServletRequest req, @RequestParam Map<String,String> map) {
              (req).getHeader(/* client */ ("X-" + "Id"));
              req.getParameterValues("tags");
              req.getHeaders("Accept");
              req.getParameter("prefix" + dynamic);
              map.getOrDefault(/* key */ ("pa" + "ge"), "fallback");
              map.getOrDefault(dynamic, "wrong");
              return read("text", /* forward */ (req));
          }
          String read(String label, HttpServletRequest request) {
              return request.getParameter(/* input */ "mode");
          }
      }
      JAVA
    fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
    params = method_params(source, "Controller", "pick", "GET", nil, fields)
    params.map { |p| {p.name, p.param_type} }.sort!.should eq([
      {"Accept", "header"}, {"X-Id", "header"}, {"mode", "query"}, {"page", "query"}, {"tags", "query"},
    ])
  end
end

describe "Spring request read tracking" do
  it "uses the object at each read and evaluates the right side before rebinding" do
    params = java_binding_params("@RequestParam Map<String,String> params", <<-JAVA)
      Map<String,String> alias;
      alias = (params);
      params = Map.of("internal", params.getOrDefault("first", ""));
      params.get("internal");
      alias.get("second");
      alias = other;
      alias.get("ignored");
      JAVA
    params.map(&.name).should eq %w[first second]
  end

  it "tracks aliases in blocks and lambdas without entering nested classes" do
    params = java_binding_params("HttpServletRequest req", <<-JAVA)
      { var copy = req; Runnable task = () -> copy.getHeader("X-Trace"); task.run(); }
      { var copy = other; copy.getHeader("not-an-input"); }
      class Local { void f(HttpServletRequest req) { req.getParameter("local"); } }
      var o = new Object() { HttpServletRequest req; String get() { return req.getHeader("hidden"); } };
      req = other;
      req.getParameter("replaced");
      JAVA
    params.map { |p| {p.name, p.param_type} }.should eq [{"X-Trace", "header"}]
  end

  it "distinguishes local keys, class constants and dynamic expressions" do
    source = <<-JAVA
      class Example {
        static final String PREFIX = "app-";
        static final String key = "wrong";
        void find(HttpServletRequest req) {
          String key = PREFIX + "one";
          req.getParameter(key);
          key = Example.PREFIX + "two";
          req.getParameter(key);
          key = req.getParameter("selector");
          req.getParameter(key);
          req.getHeader(HttpHeaders.USER_AGENT);
          req.getHeader("app-one");
        }
      }
      JAVA
    fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
    params = method_params(source, "Example", "find", "GET", nil, fields)
    params.map { |p| {p.name, p.param_type} }.should eq [
      {"app-one", "query"}, {"app-two", "query"}, {"selector", "query"},
      {"User-Agent", "header"}, {"app-one", "header"},
    ]
  end

  it "follows parameter maps through two helper calls without revisiting cycles" do
    source = <<-JAVA
      class Example {
        void find(NativeWebRequest req) {
          this.read(0, req.getParameterMap());
          this.read(1, req.getParameterMap());
          other.read(2, req.getParameterMap());
          overloaded(req);
        }
        void read(int n, Map<String,String[]> q) { var copy = q; extract(copy); }
        void extract(Map<String,String[]> q) { q.containsKey("id"); read(3, q); }
        void overloaded(Object r) {}
        void overloaded(NativeWebRequest r) { r.getParameter("ambiguous"); }
      }
      JAVA
    fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
    params = method_params(source, "Example", "find", "GET", nil, fields)
    params.map(&.name).should eq ["id"]
  end

  it "recognizes Spring and servlet request APIs and multipart locations" do
    params = java_binding_params("WebRequest web, jakarta.servlet.ServletRequest plain, HttpServletRequest req", <<-JAVA)
      web.getHeader("X-Web");
      plain.getParameterValues("values");
      req.getParameterMap().get("mode");
      req.getPart("attachment");
      JAVA
    params.map { |p| {p.name, p.param_type} }.should eq [
      {"X-Web", "header"}, {"values", "query"}, {"mode", "query"}, {"attachment", "form"},
    ]
  end

  it "tracks top-level reads on parsed bodies independently of later assignments" do
    params = java_binding_params("@RequestBody String body", <<-JAVA)
      { JsonNode data = mapper.readTree((body)); data.path("owner").get("nested"); }
      JsonNode data = mapper.readTree(body);
      body = "{}";
      data.has("id");
      data.hasNonNull("title");
      data = mapper.readTree(body);
      data.get("unrelated");
      JAVA
    params.map { |p| {p.name, p.param_type} }.should eq [
      {"owner", "json"}, {"id", "json"}, {"title", "json"},
    ]
  end
end

describe "Spring request read tracking boundaries" do
  it "keeps an application WebRequest DTO distinct from a Spring request" do
    source = <<-JAVA
      class WebRequest { public String title; }
      class Example {
        void find(WebRequest model, org.springframework.web.context.request.WebRequest req) {
          req.getParameter("filter");
        }
      }
      JAVA
    fields = Noir::TreeSitterJavaParameterExtractor.extract_class_fields(source)
    params = method_params(source, "Example", "find", "GET", nil, fields)
    params.map(&.name).should eq %w[title filter]
  end

  it "visits a shallower call even when a deeper path reached the helper first" do
    source = <<-JAVA
      class Example {
        void find(HttpServletRequest req) { wrap(req); read(req); }
        void wrap(HttpServletRequest req) { read(req); }
        void read(HttpServletRequest req) { next(req); }
        void next(HttpServletRequest req) { req.getHeader("X-Id"); }
      }
      JAVA
    fields = Hash(String, Array(Noir::TreeSitterJavaParameterExtractor::FieldInfo)).new
    params = method_params(source, "Example", "find", "GET", nil, fields)
    params.map(&.name).should eq ["X-Id"]
  end
end
