require "../../spec_helper"
require "file_utils"
require "../../../src/models/logger"
require "../../../src/miniparsers/java_parameter_extractor_ts"
require "../../../src/miniparsers/kotlin_parameter_extractor_ts"

# One package of `n` controllers, each with its own DTO. Returns the time
# to build the DTO index of every controller, and the field names one
# controller sees for its DTO.
private def index_package(n : Int32, kotlin : Bool) : {Time::Span, Array(String)}
  tmp = File.tempname("noir-dto-scaling")
  dir = File.join(tmp, "src/main/#{kotlin ? "kotlin" : "java"}/com/acme")
  Dir.mkdir_p(dir)
  controllers = (0...n).map do |i|
    if kotlin
      path = File.join(dir, "C#{i}.kt")
      File.write(path, "package com.acme\ndata class D#{i}(val a: String, val b: Int)\nclass C#{i} { fun save(d: D#{i}) = \"x\" }\n")
    else
      path = File.join(dir, "C#{i}.java")
      File.write(path, "package com.acme;\npublic class C#{i} { public String save(D#{i} d) { return \"x\"; } }\n")
      File.write(File.join(dir, "D#{i}.java"), "package com.acme;\npublic class D#{i} { public String a; public int b; }\n")
    end
    {path, File.read(path)}
  end

  fields = [] of String
  elapsed = measure_without_gc do
    if kotlin
      builder = Noir::TreeSitterKotlinDtoIndex.new
      controllers.each_with_index do |(path, content), i|
        index = builder.build_for(path, content)
        fields = index["D#{i}"].map(&.name) if i == 1
      end
    else
      builder = Noir::TreeSitterJavaDtoIndex.new
      controllers.each_with_index do |(path, content), i|
        index = builder.build_for(path, content)
        fields = index["D#{i}"].map(&.name) if i == 1
      end
    end
  end
  {elapsed, fields}
ensure
  FileUtils.rm_rf(tmp) if tmp
  Noir::TreeSitterJavaDtoIndex.clear_cache!
  Noir::TreeSitterKotlinDtoIndex.clear_cache!
end

describe "DTO index scaling" do
  # Every controller sees its whole package; merging the package once per
  # controller made the total time quadratic in the package size.
  it "builds Java indexes in time linear in the package size" do
    small, small_fields = index_package(400, kotlin: false)
    large, large_fields = index_package(800, kotlin: false)
    small_fields.should eq(["a", "b"])
    large_fields.should eq(["a", "b"])
    large.should be < (small * 3 + 300.milliseconds)
  end

  it "builds Kotlin indexes in time linear in the package size" do
    small, small_fields = index_package(600, kotlin: true)
    large, large_fields = index_package(1200, kotlin: true)
    small_fields.should eq(["a", "b"])
    large_fields.should eq(["a", "b"])
    large.should be < (small * 3 + 300.milliseconds)
  end

  it "reuses the Kotlin package index without losing same-file precedence" do
    dir = File.tempname("noir-kotlin-dto-lookup")
    Dir.mkdir_p(dir)
    first = File.join(dir, "A.kt")
    second = File.join(dir, "B.kt")
    third = File.join(dir, "C.kt")
    first_source = "package sample\nimport kotlin.time.Duration\ndata class Item(val first: String)"
    second_source = "package sample\ndata class Order(val count: Int)"
    third_source = "package sample\ndata class Item(val last: String)"
    File.write(first, first_source)
    File.write(second, second_source)
    File.write(third, third_source)

    builder = Noir::TreeSitterKotlinDtoIndex.new
    first_index = builder.build_for(first, first_source)
    second_index = builder.build_for(second, second_source)
    third_index = builder.build_for(third, third_source)

    first_index.same?(second_index).should be_true
    first_index["Item"].map(&.name).should eq(["first"])
    third_index["Item"].map(&.name).should eq(["last"])
    third_index["Order"].map(&.name).should eq(["count"])
  ensure
    FileUtils.rm_rf(dir) if dir
    Noir::TreeSitterKotlinDtoIndex.clear_cache!
  end
end
