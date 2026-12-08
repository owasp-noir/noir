require "../../spec_helper"
require "../../../src/detector/detector"

describe "shared detector dependency matchers" do
  registry = build_detector_list(create_test_options).index_by(&.name)
  base_detector = Detector.new(create_test_options)

  describe "composer_dependency?" do
    it "matches require and require-dev in composer.json but ignores conflict, suggest, replace, and prose" do
      base_detector.composer_dependency?("composer.json", %({"require": {"api-platform/core": "^3.2"}}), "api-platform/core").should be_true
      base_detector.composer_dependency?("composer.json", %({"require-dev": {"api-platform/core": "^3.2"}}), "api-platform/core").should be_true
      base_detector.composer_dependency?("composer.json", %({"conflict": {"api-platform/core": "<3.4"}}), "api-platform/core").should be_false
      base_detector.composer_dependency?("composer.json", %({"suggest": {"api-platform/core": "API support"}}), "api-platform/core").should be_false
      base_detector.composer_dependency?("composer.json", %({"replace": {"api-platform/core": "*"}}), "api-platform/core").should be_false
      base_detector.composer_dependency?("composer.json", %({"description": "Compatible with api-platform/core"}), "api-platform/core").should be_false
    end

    it "matches both pretty-printed and compact package entries in composer.lock" do
      base_detector.composer_dependency?("composer.lock", %({"packages": [{"name": "api-platform/core"}]}), "api-platform/core").should be_true
      base_detector.composer_dependency?("composer.lock", %({"packages":[{"name":"api-platform/core"}]}), "api-platform/core").should be_true
      base_detector.composer_dependency?("composer.lock", %({"packages": [{"name": "roave/security-advisories", "conflict": {"api-platform/core": "<3.4"}}]}), "api-platform/core").should be_false
    end
  end

  describe "go_mod_dependency? and go_dependency?" do
    it "ignores module, replace, exclude, and retract directives and non-go.mod filenames" do
      base_detector.go_mod_dependency?("go.mod", "module github.com/gin-gonic/gin\n", "github.com/gin-gonic/gin").should be_false
      base_detector.go_mod_dependency?("go.mod", "replace github.com/gin-gonic/gin => ./fork\n", "github.com/gin-gonic/gin").should be_false
      base_detector.go_mod_dependency?("go.mod", "exclude (\n\tgithub.com/gin-gonic/gin v1.7.0\n)\n", "github.com/gin-gonic/gin").should be_false
      base_detector.go_mod_dependency?("go.mod", "require github.com/gin-gonic/gin-contrib v1.0.0\n", "github.com/gin-gonic/gin").should be_false
      base_detector.go_mod_dependency?("go.mod.bak", "require github.com/gin-gonic/gin v1.9.0\n", "github.com/gin-gonic/gin").should be_false
      base_detector.go_mod_dependency?("go.mod", "require (\n\tgithub.com/gin-gonic/gin v1.9.0\n)\n", "github.com/gin-gonic/gin").should be_true
    end

    it "ignores multiline block comments inside Go import blocks" do
      source = <<-GO
        package main

        import (
          /*
          "github.com/labstack/echo/v4"
          */
          "fmt"
        )
        GO
      base_detector.go_dependency?("main.go", source, /github\.com\/labstack\/echo(?=$|[\/\s"`])/).should be_false
    end
  end

  describe "javascript_import?" do
    it "ignores JSX prose containing from followed by a quoted word" do
      egg = registry["js_egg"]
      egg.detect("Menu.jsx", "export const Menu = () => <p>Select from 'egg' or 'milk'</p>;\n").should be_false
      egg.detect("app.js", "import egg from 'egg';\n").should be_true
      egg.detect("app.js", "export { Application } from 'egg';\n").should be_true
      egg.detect("app.js", "export * as egg from 'egg';\n").should be_true
      egg.detect("app.js", "import 'egg';\n").should be_true
    end
  end

  describe "package_json_or_ts_import?" do
    it "scopes package.json matches to dependency objects, skips .d.ts and comments, and accepts .mts/.cts/.tsx" do
      tsoa = registry["ts_tsoa"]
      tsoa.detect("package.json", %({"scripts": {"tsoa": "tsoa routes"}})).should be_false
      tsoa.detect("package.json", %({"dependencies": {"tsoa": "^6.4.0"}})).should be_true
      tsoa.detect("types.d.ts", "import { Route } from 'tsoa';\n").should be_false
      tsoa.detect("notes.ts", "// import { Route } from 'tsoa';\n").should be_false
      tsoa.detect("notes.ts", "/* import { Route } from 'tsoa'; */\n").should be_false
      tsoa.detect("controller.mts", "import { Route } from 'tsoa';\n").should be_true
      tsoa.detect("controller.cts", "const { Route } = require('tsoa');\n").should be_true
    end
  end
end
