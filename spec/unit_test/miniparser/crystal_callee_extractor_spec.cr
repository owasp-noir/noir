require "spec"
require "../../../src/miniparsers/crystal_callee_extractor"

describe Noir::CrystalCalleeExtractor do
  describe "callees_for_body" do
    it "extracts receiver, namespaced, and bare callees" do
      body = <<-CR
        UserService.find(id)
        Noir::Models::User.create!
        log("hello")
        render "ok"
        CR

      callees = Noir::CrystalCalleeExtractor.callees_for_body(body, "svc.cr", 10)
      names = callees.map { |name, _, line| {name, line} }

      names.should contain({"UserService.find", 10})
      names.should contain({"Noir::Models::User.create!", 11})
      names.should contain({"log", 12})
      names.should contain({"render", 13})
    end

    it "preserves source file and start_line offsets" do
      body = "do_work(arg)\n"
      callees = Noir::CrystalCalleeExtractor.callees_for_body(body, "app/foo.cr", 42)
      callees.size.should eq(1)
      name, path, line = callees[0]
      name.should eq("do_work")
      path.should eq("app/foo.cr")
      line.should eq(42)
    end

    it "ignores Crystal reserved words even when followed by parens" do
      body = <<-CR
        return(value)
        if(condition)
        while(more)
        CR

      callees = Noir::CrystalCalleeExtractor.callees_for_body(body, "x.cr", 1)
      callees.map { |name, _, _| name }.should be_empty
    end

    it "skips callees that appear inside a comment" do
      body = <<-CR
        real_call(arg)
        # ignored_call("nope")
        CR

      callees = Noir::CrystalCalleeExtractor.callees_for_body(body, "x.cr", 1)
      names = callees.map { |name, _, _| name }
      names.should contain("real_call")
      names.should_not contain("ignored_call")
    end

    it "dedups identical name+path+line entries" do
      # Same line, same call: should appear once
      body = "save(x) save(y)\n"
      callees = Noir::CrystalCalleeExtractor.callees_for_body(body, "x.cr", 1)
      callees.count { |name, _, _| name == "save" }.should eq(1)
    end

    it "captures instance and class variable receivers" do
      body = "@logger.info(\"hi\")\n@@cache.fetch!(key)\n"
      callees = Noir::CrystalCalleeExtractor.callees_for_body(body, "x.cr", 1)
      names = callees.map { |name, _, _| name }
      names.should contain("@logger.info")
      names.should contain("@@cache.fetch!")
    end
  end

  describe "strip_comment" do
    it "removes everything after an unquoted '#'" do
      Noir::CrystalCalleeExtractor.strip_comment("foo # bar").should eq("foo ")
    end

    it "ignores '#' inside a double-quoted string" do
      line = "puts \"value #x\" # trailing"
      result = Noir::CrystalCalleeExtractor.strip_comment(line)
      result.should eq("puts \"value #x\" ")
    end

    it "ignores '#' inside a single-quoted character literal" do
      line = "x = '#' # comment"
      result = Noir::CrystalCalleeExtractor.strip_comment(line)
      result.should eq("x = '#' ")
    end

    it "respects escaped quotes so the string is not closed prematurely" do
      line = "puts \"a\\\"#\" # actual comment"
      result = Noir::CrystalCalleeExtractor.strip_comment(line)
      result.should eq("puts \"a\\\"#\" ")
    end

    it "returns the line unchanged when no comment is present" do
      Noir::CrystalCalleeExtractor.strip_comment("call_thing(a, b)")
        .should eq("call_thing(a, b)")
    end
  end

  describe "attach_to" do
    it "pushes each callee onto the endpoint" do
      endpoint = Endpoint.new("/api/v1/users", "GET")
      entries = [
        {"Service.find", "app/svc.cr", 10},
        {"helper", "app/svc.cr", 12},
      ] of Noir::CrystalCalleeExtractor::Entry

      Noir::CrystalCalleeExtractor.attach_to(endpoint, entries)

      endpoint.callees.size.should eq(2)
      endpoint.callees[0].name.should eq("Service.find")
      endpoint.callees[1].line.should eq(12)
    end

    it "dedups callees with the same name+path inside the endpoint" do
      endpoint = Endpoint.new("/", "GET")
      entries = [
        {"helper", "app/svc.cr", 10},
        {"helper", "app/svc.cr", 99}, # same name+path => deduped by push_callee
      ] of Noir::CrystalCalleeExtractor::Entry

      Noir::CrystalCalleeExtractor.attach_to(endpoint, entries)
      endpoint.callees.size.should eq(1)
    end
  end
end

describe Noir::CrystalCalleeExtractor do
  it "uses byte offsets after UTF-8 text and inside nested interpolation" do
    body = <<-'SOURCE'
      "한글문자열"; Store.save(x)
      "🎈🎈"; save(x)
      "한글한글#{real(x)}fake()"
      `echo #{show({x: "#{other()}"})} ignore()`
      SOURCE
    entries = Noir::CrystalCalleeExtractor.callees_for_body(body, "app.cr", 10)
    entries.map { |name, _, line| {name, line} }.should eq([
      {"Store.save", 10}, {"save", 11}, {"real", 12}, {"show", 13}, {"other", 13},
    ])
  end
end

describe "Crystal accuracy regressions" do
  it "keeps heredoc and multiline documentation out of raw callee bodies" do
    body = <<-SOURCE
      note = <<-TEXT
        Ghost.call()
      TEXT
      real_call()
      SOURCE
    entries = Noir::CrystalCalleeExtractor.callees_for_body(body, "app.cr", 10)
    entries.map { |name, _, line| {name, line} }.should eq [{"real_call", 13}]
  end
end

require "../../../src/miniparsers/crystal_source_index"

describe Noir::CrystalCalleeExtractor do
  it "retains real callees when an indexed heredoc body is parsed again" do
    source = Noir::CrystalSourceIndex.new("def action\n docs = <<-TEXT\n Ghost.call()\n TEXT\n RealService.fetch\nend")
    body, row = source.body(0).not_nil!
    entries = Noir::CrystalCalleeExtractor.callees_for_body(body, "app.cr", row)
    entries.should eq [{"RealService.fetch", "app.cr", 5}]
  end

  it "preserves executable arguments after multiple heredoc opening tokens" do
    body = "render(<<-FIRST, <<-'SECOND', Store.save(x))\n ghost_one()\nFIRST\n ghost_two()\nSECOND\nreal_call()"
    entries = Noir::CrystalCalleeExtractor.callees_for_body(body, "app.cr", 1)
    entries.map { |name, _, line| {name, line} }.should eq [{"Store.save", 1}, {"render", 1}, {"real_call", 6}]
  end
end
