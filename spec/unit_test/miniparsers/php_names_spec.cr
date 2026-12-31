require "spec"
require "../../../src/miniparsers/php_names"

describe Noir::PhpNames do
  it "resolves plain, aliased and grouped imports, the namespace and qualified names" do
    imports = Noir::PhpNames.imports("<?php\nuse App\\A;\nuse App\\B as C;\nuse Lib\\{D, Sub\\E as F};\n")
    imports.should eq({"A" => "App\\A", "C" => "App\\B", "D" => "Lib\\D", "F" => "Lib\\Sub\\E"})
    {"A" => "App\\A", "C\\X" => "App\\B\\X", "Z" => "My\\Z", "\\Z" => "Z"}.each do |ref, fqcn|
      Noir::PhpNames.qualify(ref, imports, "My").should eq(fqcn)
    end
    Noir::PhpNames.qualify("Z", imports, nil).should eq("Z")
  end
end

describe "PHP import source regions" do
  it "ignores imports in comments, strings and inline HTML" do
    source = <<-'PHP'
      <p>use Fake\Html;</p>
      <?php
      /* use Fake\Comment; */
      $example = 'text;
      use Fake\String;
      ';
      use Real\Controller;
      PHP
    Noir::PhpNames.imports(source).should eq({"Controller" => "Real\\Controller"})
  end
end

describe "PHP name resolution regression" do
  it "resolves each comma-separated import independently" do
    Noir::PhpNames.imports(%q(<?php use App\One, App\Two as Second;)).should eq({"One" => "App\\One", "Second" => "App\\Two"})
  end
end

describe "PHP name resolution regression" do
  it "keeps imports that share a line" do
    imports = Noir::PhpNames.imports(%q(<?php use App\One; use App\Two; use App\{Three}; use App\Four;))
    imports.keys.sort!.should eq(%w[Four One Three Two])
  end
end

describe "PHP name resolution regression" do
  it "accepts uppercase use and as keywords in ordinary and grouped imports" do
    imports = Noir::PhpNames.imports(%q(<?php USE App\One AS First; USE App\{Two AS Second};))
    imports.should eq({"First" => "App\\One", "Second" => "App\\Two"})
  end
end

describe "PHP name resolution regression" do
  it "resolves aliases case-insensitively while preserving declared spelling" do
    imports = {"UserController" => "App\\Http\\UserController"}
    Noir::PhpNames.qualify("usercontroller\\Nested", imports, "Other").should eq("App\\Http\\UserController\\Nested")
  end
end

describe "PHP name resolution regression" do
  it "resolves namespace-relative names before considering aliases" do
    imports = {"namespace" => "Wrong"}
    Noir::PhpNames.qualify("namespace\\Controller", imports, "App").should eq("App\\Controller")
    Noir::PhpNames.qualify("namespace\\Controller", imports, nil).should eq("Controller")
  end
end

describe "PHP name resolution regression" do
  it "does not prepend a separator for the global namespace" do
    Noir::PhpNames.qualify("Controller", {} of String => String, "").should eq("Controller")
    Noir::PhpNames.qualify("namespace\\Controller", {} of String => String, "").should eq("Controller")
  end
end

describe "PHP import grammar regressions" do
  it "resolves Unicode names and aliases in plain and grouped imports" do
    imports = Noir::PhpNames.imports(%q(<?php use 앱\제어기 as 페이지; use 앱\{다음};))
    imports.should eq({"페이지" => "앱\\제어기", "다음" => "앱\\다음"})
  end
end

describe "PHP import grammar regressions" do
  it "keeps every grouped and ungrouped entry in one use statement" do
    imports = Noir::PhpNames.imports(%q(<?php use App\{One, Two as Second}, Other\Three, More\{Four,};))
    imports.should eq({"One" => "App\\One", "Second" => "App\\Two", "Three" => "Other\\Three", "Four" => "More\\Four"})
  end
end

describe "PHP import grammar regressions" do
  it "keeps namespace imports separate from trait inclusion" do
    imports = Noir::PhpNames.imports(%q(<?php namespace App { use Vendor\Handler; class C { use Fake\Handler; } use Vendor\Other; }))
    imports.should eq({"Handler" => "Vendor\\Handler", "Other" => "Vendor\\Other"})
  end
end

describe "PHP import grammar regressions" do
  it "returns an empty import map for source without imports" do
    Noir::PhpNames.imports("<?php class Controller {}" * 100).should be_empty
    Noir::PhpNames.imports("<?php USE Vendor\\\\Controller;").keys.should eq(["Controller"])
  end
end

describe "PHP import grammar regressions" do
  it "accepts namespace-relative keyword casing" do
    Noir::PhpNames.qualify("NAMESPACE\\Controller", {} of String => String, "App").should eq("App\\Controller")
  end
end

describe "PHP alias byte identity" do
  it "folds ASCII letters without folding non-ASCII class names" do
    imports = {"Äpi" => "Vendor\\Original"}
    Noir::PhpNames.qualify("äpi", imports, "App").should eq("App\\äpi")
    Noir::PhpNames.qualify("ÄPI", imports, "App").should eq("Vendor\\Original")
    Noir::PhpNames.qualify("äpi", imports, nil).should eq("äpi")
  end
end
