require "../../spec_helper"
require "file_utils"
require "../../../src/utils/codeowners"

private def with_temp_repo(&)
  root = File.tempname("noir-codeowners-spec-")
  Dir.mkdir_p(root)
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
    CodeLocator.instance.clear_all
  end
end

describe Noir::CodeOwners do
  describe ".parse and Ruleset#match" do
    it "applies last-matching-rule semantics across overlapping patterns" do
      ruleset = Noir::CodeOwners.parse(<<-CODEOWNERS, ".github/CODEOWNERS")
        # Default fallback
        * @org/default

        # Language and directory rules
        *.py @org/python
        /services/billing/ @org/billing @alice
        /services/billing/webhooks.py @org/webhooks
        CODEOWNERS

      root_file = ruleset.match_path("README.md").not_nil!
      root_file.path.should eq("README.md")
      root_file.owners.should eq(["@org/default"])
      root_file.pattern.should eq("*")
      root_file.source.should eq(".github/CODEOWNERS")

      py_file = ruleset.match_path("services/orders/app.py").not_nil!
      py_file.owners.should eq(["@org/python"])
      py_file.pattern.should eq("*.py")

      billing = ruleset.match_path("services/billing/app.py").not_nil!
      billing.owners.should eq(["@org/billing", "@alice"])
      billing.pattern.should eq("/services/billing/")

      webhook = ruleset.match_path("services/billing/webhooks.py").not_nil!
      webhook.owners.should eq(["@org/webhooks"])
      webhook.pattern.should eq("/services/billing/webhooks.py")
    end

    it "preserves multiple owners in order and deduplicates exact repeats" do
      ruleset = Noir::CodeOwners.parse(<<-CODEOWNERS)
        /api/ @org/api @alice api@example.com @org/api # inline comment
        CODEOWNERS

      matched = ruleset.match_path("api/users.rb").not_nil!
      matched.owners.should eq(["@org/api", "@alice", "api@example.com"])
    end

    it "clears ownership when the last matching rule lists no owners" do
      ruleset = Noir::CodeOwners.parse(<<-CODEOWNERS)
        * @org/default
        /apps/ @org/apps
        /apps/github
        /apps/generated/ # intentionally unowned
        CODEOWNERS

      ruleset.match_path("apps/web/routes.js").not_nil!.owners.should eq(["@org/apps"])
      ruleset.match_path("apps/github/routes.js").should be_nil
      ruleset.match_path("apps/github/nested/routes.js").should be_nil
      ruleset.match_path("apps/generated/routes.js").should be_nil
    end

    it "matches GitHub CODEOWNERS directory, wildcard, globstar, and anchored patterns" do
      ruleset = Noir::CodeOwners.parse(<<-CODEOWNERS)
        /* @root-only
        docs/* @docs-direct
        /docs/ @docs-root
        apps/ @any-apps
        **/logs @logs-team
        /services/**/admin.py @admin-team
        docs/my\\ file.md @space-owner
        CODEOWNERS

      # `/*` matches root files only, not nested files.
      ruleset.match_path("app.py").not_nil!.owners.should eq(["@root-only"])
      ruleset.match_path("src/app.py").should be_nil

      # `/docs/` overrides `docs/*` because it appears later; test `docs/*` alone too.
      direct_only = Noir::CodeOwners.parse("docs/* @docs-direct\n")
      direct_only.match_path("docs/getting-started.md").not_nil!.owners.should eq(["@docs-direct"])
      direct_only.match_path("docs/build-app/troubleshooting.md").should be_nil
      direct_only.match_path("sub/docs/getting-started.md").should be_nil

      # Anchored `/docs/` does not match `sub/docs/`.
      ruleset.match_path("docs/build-app/troubleshooting.md").not_nil!.owners.should eq(["@docs-root"])
      ruleset.match_path("sub/docs/intro.md").should be_nil

      # Unanchored `apps/` matches at any depth, but not partial segment names.
      ruleset.match_path("apps/a.go").not_nil!.owners.should eq(["@any-apps"])
      ruleset.match_path("packages/apps/b.go").not_nil!.owners.should eq(["@any-apps"])
      ruleset.match_path("myapps/a.go").should be_nil

      # `**/logs` matches file or directory anywhere.
      ruleset.match_path("logs").not_nil!.owners.should eq(["@logs-team"])
      ruleset.match_path("logs/app.log").not_nil!.owners.should eq(["@logs-team"])
      ruleset.match_path("build/logs/app.log").not_nil!.owners.should eq(["@logs-team"])

      # Middle globstar matches zero or more directories.
      ruleset.match_path("services/admin.py").not_nil!.owners.should eq(["@admin-team"])
      ruleset.match_path("services/billing/v1/admin.py").not_nil!.owners.should eq(["@admin-team"])

      # Escaped spaces in file paths preserve the raw pattern spelling.
      space_match = ruleset.match_path("docs/my file.md").not_nil!
      space_match.owners.should eq(["@space-owner"])
      space_match.pattern.should eq("docs/my\\ file.md")

      # Trailing slash on `**/` requires a subdirectory before the file.
      any_dir = Noir::CodeOwners.parse("**/ @org/nested\n")
      any_dir.match_path("README.md").should be_nil
      any_dir.match_path("dir/file.md").not_nil!.owners.should eq(["@org/nested"])

      docs_subdirs = Noir::CodeOwners.parse("docs/**/ @org/docs-sub\n")
      docs_subdirs.match_path("docs/index.md").should be_nil
      docs_subdirs.match_path("docs/guide/index.md").not_nil!.owners.should eq(["@org/docs-sub"])
    end

    it "handles UTF-8 BOM, indented rules, wildcard directories, repeated stars, and rejects consecutive slashes" do
      ruleset = Noir::CodeOwners.parse("\uFEFF  /bom/ @org/bom\n  \\#indented-hash.py @ignored\nservices/*/ @org/svc\na/// @bad\n/wild/a****b.py @org/wild\n/esc\\\\ @org/esc\n")
      ruleset.match_path("bom/app.py").not_nil!.owners.should eq(["@org/bom"])
      ruleset.match_path("#indented-hash.py").should be_nil
      ruleset.match_path("services/billing/app.py").not_nil!.owners.should eq(["@org/svc"])
      ruleset.match_path("services/app.py").should be_nil
      ruleset.match_path("a/file.py").should be_nil
      ruleset.match_path("wild/a1234b.py").not_nil!.owners.should eq(["@org/wild"])
      ruleset.rules.last.pattern.should eq("/esc\\\\")
      ruleset.rules.last.owners.should eq(["@org/esc"])
    end

    {% if flag?(:windows) %}
      it "normalizes Windows backslash separators when matching rules" do
        ruleset = Noir::CodeOwners.parse("/src/ @org/src\n")
        matched = ruleset.match_path("src\\app.rb").not_nil!
        matched.path.should eq("src/app.rb")
        matched.owners.should eq(["@org/src"])
      end
    {% else %}
      it "treats backslashes as literal filename characters on POSIX" do
        ruleset = Noir::CodeOwners.parse(<<-CODEOWNERS)
          * @org/default
          /src/ @org/src
          CODEOWNERS

        matched = ruleset.match_path("src\\app.rb").not_nil!
        matched.path.should eq("src\\app.rb")
        matched.owners.should eq(["@org/default"])
      end
    {% end %}

    it "is case-sensitive and skips unsupported gitignore syntax" do
      ruleset = Noir::CodeOwners.parse(<<-CODEOWNERS)
        /Services/ @capital-team
        !excluded.py @negation-ignored
        \\#hash.py @hash-ignored
        [a-z].py @range-ignored
        /invalid-owner.py not_an_owner
        /valid.py @ok-team
        CODEOWNERS

      ruleset.match_path("Services/app.py").not_nil!.owners.should eq(["@capital-team"])
      ruleset.match_path("services/app.py").should be_nil
      ruleset.match_path("excluded.py").should be_nil
      ruleset.match_path("#hash.py").should be_nil
      ruleset.match_path("a.py").should be_nil
      ruleset.match_path("invalid-owner.py").should be_nil
      ruleset.match_path("valid.py").not_nil!.owners.should eq(["@ok-team"])
    end

    it "preserves UTF-8 filenames in patterns" do
      ruleset = Noir::CodeOwners.parse("/서비스/경로.py @org/kr-team\n")
      ruleset.match_path("서비스/경로.py").not_nil!.owners.should eq(["@org/kr-team"])
    end
  end

  describe ".load_for_root" do
    it "follows GitHub precedence: .github/CODEOWNERS > CODEOWNERS > docs/CODEOWNERS" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".github"))
        Dir.mkdir_p(File.join(root, "docs"))
        File.write(File.join(root, "docs", "CODEOWNERS"), "* @docs-owner\n")

        Noir::CodeOwners.load_for_root(root).not_nil!.match_path("app.py").not_nil!.tap do |m|
          m.owners.should eq(["@docs-owner"])
          m.source.should eq("docs/CODEOWNERS")
        end

        File.write(File.join(root, "CODEOWNERS"), "* @root-owner\n")
        Noir::CodeOwners.load_for_root(root).not_nil!.match_path("app.py").not_nil!.tap do |m|
          m.owners.should eq(["@root-owner"])
          m.source.should eq("CODEOWNERS")
        end

        File.write(File.join(root, ".github", "CODEOWNERS"), "* @github-owner\n")
        Noir::CodeOwners.load_for_root(root).not_nil!.match_path("app.py").not_nil!.tap do |m|
          m.owners.should eq(["@github-owner"])
          m.source.should eq(".github/CODEOWNERS")
        end
      end
    end

    it "does not fall back when a higher-precedence CODEOWNERS file is empty" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".github"))
        File.write(File.join(root, ".github", "CODEOWNERS"), "# empty\n")
        File.write(File.join(root, "CODEOWNERS"), "* @root-owner\n")

        ruleset = Noir::CodeOwners.load_for_root(root).not_nil!
        ruleset.source.should eq(".github/CODEOWNERS")
        ruleset.match_path("app.py").should be_nil
      end
    end

    it "returns nil when no CODEOWNERS file exists" do
      with_temp_repo do |root|
        Noir::CodeOwners.load_for_root(root).should be_nil
      end
    end
  end

  describe ".apply" do
    it "resolves nested scan roots against the enclosing git repository root" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".git"))
        Dir.mkdir_p(File.join(root, ".github"))
        Dir.mkdir_p(File.join(root, "services", "billing"))
        File.write(File.join(root, ".github", "CODEOWNERS"), "/services/billing/ @org/billing @alice\n")
        route_file = File.join(root, "services", "billing", "app.py")
        File.write(route_file, "# route\n")

        endpoints = [Endpoint.new("/invoices", "GET", Details.new(PathInfo.new(route_file, 1)))]
        Noir::CodeOwners.apply(endpoints, [File.join(root, "services", "billing")])

        ownership = endpoints.first.ownership.not_nil!
        ownership.size.should eq(1)
        ownership[0].path.should eq("services/billing/app.py")
        ownership[0].owners.should eq(["@org/billing", "@alice"])
        ownership[0].pattern.should eq("/services/billing/")
        ownership[0].source.should eq(".github/CODEOWNERS")
      end
    end

    it "keeps evidence distinct for different source files and deduplicates same-file locations" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".git"))
        Dir.mkdir_p(File.join(root, "routes"))
        Dir.mkdir_p(File.join(root, "handlers"))
        Dir.mkdir_p(File.join(root, "openapi"))
        File.write(File.join(root, "CODEOWNERS"), <<-CODEOWNERS)
          /routes/ @org/platform
          /handlers/ @org/billing @bob
          /openapi/ @org/docs
          CODEOWNERS

        route_file = File.join(root, "routes", "api.py")
        handler_file = File.join(root, "handlers", "billing.py")
        spec_file = File.join(root, "openapi", "spec.yaml")

        details = Details.new(PathInfo.new(route_file, 10))
        details.add_path(PathInfo.new(route_file, 25)) # same file, different line
        details.add_path(PathInfo.new(spec_file, 4))
        endpoint = Endpoint.new("/charges", "POST", details)
        endpoint.handler = Handler.new("create_charge", handler_file, 12)
        endpoints = [endpoint]

        Noir::CodeOwners.apply(endpoints, [root])

        ownership = endpoints.first.ownership.not_nil!
        ownership.map { |entry| {entry.path, entry.owners} }.should eq([
          {"routes/api.py", ["@org/platform"]},
          {"openapi/spec.yaml", ["@org/docs"]},
          {"handlers/billing.py", ["@org/billing", "@bob"]},
        ])
      end
    end

    it "leaves ownership unassigned when source locations are missing, unmatched, or cleared" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".git"))
        File.write(File.join(root, "CODEOWNERS"), <<-CODEOWNERS)
          /owned/ @org/team
          /owned/unowned/
          CODEOWNERS

        missing_loc = Endpoint.new("/missing", "GET")
        unmatched = Endpoint.new("/other", "GET", Details.new(PathInfo.new(File.join(root, "other", "app.py"), 1)))
        cleared = Endpoint.new("/cleared", "GET", Details.new(PathInfo.new(File.join(root, "owned", "unowned", "app.py"), 1)))

        endpoints = [missing_loc, unmatched, cleared]
        Noir::CodeOwners.apply(endpoints, [root])

        endpoints.each do |endpoint|
          endpoint.ownership.should be_nil
        end
      end
    end

    it "keeps evidence distinct even when different source files resolve to the same owner" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".git"))
        File.write(File.join(root, "CODEOWNERS"), "* @org/shared\n")

        details = Details.new(PathInfo.new(File.join(root, "a.py"), 1))
        details.add_path(PathInfo.new(File.join(root, "b.py"), 2))
        endpoints = [Endpoint.new("/shared", "GET", details)]

        Noir::CodeOwners.apply(endpoints, [root])
        ownership = endpoints.first.ownership.not_nil!
        ownership.map { |entry| {entry.path, entry.owners} }.should eq([
          {"a.py", ["@org/shared"]},
          {"b.py", ["@org/shared"]},
        ])
      end
    end

    it "uses root_override for materialized baseline snapshots" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".github"))
        Dir.mkdir_p(File.join(root, "services", "billing"))
        File.write(File.join(root, ".github", "CODEOWNERS"), "/services/billing/ @org/baseline\n")
        file = File.join(root, "services", "billing", "app.py")
        File.write(file, "# baseline\n")

        endpoints = [Endpoint.new("/old", "GET", Details.new(PathInfo.new(file, 1)))]
        Noir::CodeOwners.apply(endpoints, [File.join(root, "services", "billing")], root_override: root)

        ownership = endpoints.first.ownership.not_nil!
        ownership.size.should eq(1)
        ownership[0].path.should eq("services/billing/app.py")
        ownership[0].owners.should eq(["@org/baseline"])
      end
    end

    it "leaves ownership unassigned when the repository has no CODEOWNERS file and clears stale entries" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".git"))
        ep = Endpoint.new("/health", "GET", Details.new(PathInfo.new(File.join(root, "app.py"), 1)))
        ep.ownership = [CodeOwnership.new("app.py", ["@org/stale"], "*", "CODEOWNERS")]
        endpoints = [ep]
        Noir::CodeOwners.apply(endpoints, [root])
        endpoints.first.ownership.should be_nil
      end
    end

    it "ignores CODEOWNERS files at or above GitHub's 3 MB limit without falling back" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".github"))
        File.write(File.join(root, ".github", "CODEOWNERS"), "#" * Noir::CodeOwners::MAX_FILE_SIZE)
        File.write(File.join(root, "CODEOWNERS"), "* @org/fallback\n")
        Noir::CodeOwners.load_for_root(root).should be_nil
      end
    end

    it "resolves repository-relative paths accurately when the checkout path contains multi-byte UTF-8 characters" do
      with_temp_repo do |parent|
        root = File.join(parent, "café-저장소")
        Dir.mkdir_p(File.join(root, ".git"))
        Dir.mkdir_p(File.join(root, ".github"))
        Dir.mkdir_p(File.join(root, "services", "billing"))
        File.write(File.join(root, ".github", "CODEOWNERS"), "/services/billing/ @org/billing\n")
        route_file = File.join(root, "services", "billing", "app.py")
        File.write(route_file, "# route\n")

        endpoints = [Endpoint.new("/invoices", "GET", Details.new(PathInfo.new(route_file, 1)))]
        Noir::CodeOwners.apply(endpoints, [File.join(root, "services", "billing")])

        ownership = endpoints.first.ownership.not_nil!
        ownership.size.should eq(1)
        ownership[0].path.should eq("services/billing/app.py")
        ownership[0].owners.should eq(["@org/billing"])
      end
    end

    it "requires exact spelling for CODEOWNERS candidate paths" do
      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".github"))
        File.write(File.join(root, ".github", "codeowners"), "* @org/wrong-case\n")
        File.write(File.join(root, "CODEOWNERS"), "* @org/root\n")

        ruleset = Noir::CodeOwners.load_for_root(root).not_nil!
        ruleset.source.should eq("CODEOWNERS")
        ruleset.match_path("app.rb").not_nil!.owners.should eq(["@org/root"])
      end

      with_temp_repo do |root|
        Dir.mkdir_p(File.join(root, ".GitHub"))
        File.write(File.join(root, ".GitHub", "CODEOWNERS"), "* @org/wrong-dir-case\n")
        File.write(File.join(root, "CODEOWNERS"), "* @org/root\n")

        ruleset = Noir::CodeOwners.load_for_root(root).not_nil!
        ruleset.source.should eq("CODEOWNERS")
        ruleset.match_path("app.rb").not_nil!.owners.should eq(["@org/root"])
      end
    end

    {% unless flag?(:windows) %}
      it "does not follow symlinked CODEOWNERS files or fall back to lower-precedence files" do
        with_temp_repo do |root|
          outside = File.tempname("noir-codeowners-outside-")
          File.write(outside, "* @org/outside\n")
          begin
            Dir.mkdir_p(File.join(root, ".github"))
            File.symlink(outside, File.join(root, ".github", "CODEOWNERS"))
            File.write(File.join(root, "CODEOWNERS"), "* @org/fallback\n")
            Noir::CodeOwners.load_for_root(root).should be_nil
          ensure
            File.delete?(outside)
          end
        end
      end

      it "skips candidates under symlinked .github or docs directories" do
        with_temp_repo do |root|
          Dir.mkdir_p(File.join(root, "config"))
          File.write(File.join(root, "config", "CODEOWNERS"), "* @org/from-config\n")
          File.symlink("config", File.join(root, ".github"))
          File.write(File.join(root, "CODEOWNERS"), "* @org/root\n")

          ruleset = Noir::CodeOwners.load_for_root(root).not_nil!
          ruleset.source.should eq("CODEOWNERS")
          ruleset.match_path("app.rb").not_nil!.owners.should eq(["@org/root"])
        end

        with_temp_repo do |root|
          Dir.mkdir_p(File.join(root, "other_docs"))
          File.write(File.join(root, "other_docs", "CODEOWNERS"), "* @org/from-docs-link\n")
          File.symlink("other_docs", File.join(root, "docs"))

          Noir::CodeOwners.load_for_root(root).should be_nil
        end
      end

      it "resolves a symlinked nested scan base against its real git repository root" do
        with_temp_repo do |root|
          Dir.mkdir_p(File.join(root, ".git"))
          Dir.mkdir_p(File.join(root, ".github"))
          Dir.mkdir_p(File.join(root, "services", "billing"))
          File.write(File.join(root, ".github", "CODEOWNERS"), "/services/billing/ @org/billing\n")
          route_file = File.join(root, "services", "billing", "app.py")
          File.write(route_file, "# route\n")

          link = File.tempname("noir-codeowners-link-")
          File.symlink(File.join(root, "services", "billing"), link)
          begin
            linked_file = File.join(link, "app.py")
            endpoints = [Endpoint.new("/invoices", "GET", Details.new(PathInfo.new(linked_file, 1)))]
            Noir::CodeOwners.apply(endpoints, [link])

            ownership = endpoints.first.ownership.not_nil!
            ownership.size.should eq(1)
            ownership[0].path.should eq("services/billing/app.py")
            ownership[0].owners.should eq(["@org/billing"])
          ensure
            File.delete?(link)
          end
        end
      end

      it "resolves an inside-repo symlinked scan base via its real path consistently with Git" do
        with_temp_repo do |root|
          Dir.mkdir_p(File.join(root, ".git"))
          Dir.mkdir_p(File.join(root, ".github"))
          Dir.mkdir_p(File.join(root, "services", "billing"))
          File.write(File.join(root, ".github", "CODEOWNERS"), "* @org/default\n/services/billing/ @org/billing\n")
          File.write(File.join(root, "services", "billing", "app.rb"), "# route\n")
          File.symlink("services/billing", File.join(root, "billing"))

          symlinked_base = File.join(root, "billing")
          symlinked_file = File.join(symlinked_base, "app.rb")
          endpoints = [Endpoint.new("/invoices", "GET", Details.new(PathInfo.new(symlinked_file, 1)))]
          Noir::CodeOwners.apply(endpoints, [symlinked_base])

          ownership = endpoints.first.ownership.not_nil!
          ownership.size.should eq(1)
          ownership[0].path.should eq("services/billing/app.rb")
          ownership[0].owners.should eq(["@org/billing"])
        end
      end

      it "leaves ownership unassigned for a symlink inside the repo that points outside" do
        with_temp_repo do |root|
          outside = File.tempname("noir-codeowners-outside-dir-")
          Dir.mkdir_p(outside)
          begin
            File.write(File.join(outside, "app.rb"), "# outside\n")
            Dir.mkdir_p(File.join(root, ".git"))
            Dir.mkdir_p(File.join(root, ".github"))
            File.write(File.join(root, ".github", "CODEOWNERS"), "* @org/default\n")
            File.symlink(outside, File.join(root, "external"))

            endpoints = [Endpoint.new("/leak", "GET", Details.new(PathInfo.new(File.join(root, "external", "app.rb"), 1)))]
            Noir::CodeOwners.apply(endpoints, [root])
            endpoints.first.ownership.should be_nil
          ensure
            FileUtils.rm_rf(outside)
          end
        end
      end
    {% end %}
  end
end
