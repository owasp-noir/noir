require "spec"
require "../../../src/tui/session"
require "../../support/fake_terminal"

private def browser
  report = File.join(__DIR__, "fixtures", "report.json")
  Noir::TUI::Session.new(Noir::CLI::Inspect.load_report(report).first.endpoints)
end

describe Noir::TUI::Session do
  small = Noir::TerminalSize.new(60, 4)

  it "shows an empty state and bounds movement even with no endpoints" do
    session = Noir::TUI::Session.new([] of Endpoint)
    terminal = FakeTerminal.new(['G', 'k', ' ', 'q'])
    session.run(terminal)
    terminal.frames.last.first.should contain("0/0")
    terminal.frames.last.should contain("No endpoints in this report.")
    {session.selection, session.offset}.should eq({0, 0})
  end

  it "keeps a single endpoint selected and renders control characters as text" do
    session = Noir::TUI::Session.new([Endpoint.new("/a\e[2J\nb", "GET")])
    terminal = FakeTerminal.new(['j', 'b', 'G', 'q'])
    session.run(terminal)
    terminal.frames.last.first.should contain("1/1")
    terminal.frames.last[1].should eq("> GET     /a\\x1b[2J\\x0ab")
  end

  it "selects duplicate URLs independently and lists all contributing technologies" do
    terminal = FakeTerminal.new([Noir::TUI::Key::Down, 'q'], size: small)
    browser.run(terminal)
    terminal.frames.first[1].should eq("> GET     /books  [go_gin]")
    terminal.frames.last[2].should eq("> POST    /books  [go_gin, oas3]")
    terminal.frames.last.first.should contain("2/5")
  end

  it "scrolls only at the edge and clamps jumps and page movement" do
    session = browser
    terminal = FakeTerminal.new(['j', 'j', Noir::TUI::Key::PageDown, 'G', Noir::TUI::Key::PageUp, 'g', 'k', 'q'], size: small)
    session.run(terminal)
    terminal.frames.map(&.size).uniq!.should eq([4])
    terminal.frames[2][1].should contain("POST    /books")
    terminal.frames[2][2].should start_with("> GET     /books/{id}")
    terminal.frames[3][2].should eq("> GET     /도서관")
    terminal.frames[4].should eq(terminal.frames[3])
    terminal.frames[5][1].should start_with("> GET     /books/{id}")
    terminal.frames.last.should eq(terminal.frames.first)
    {session.selection, session.offset}.should eq({0, 0})
  end

  it "quits on q, Ctrl-C and Ctrl-D, ignoring other keys" do
    {'q', 'Q', '\u0003', '\u0004'}.each do |quit|
      terminal = FakeTerminal.new(['x', 'j', quit, 'z'])
      browser.run(terminal)
      terminal.keys_read.should eq(3)
      terminal.raw_active?.should be_false
    end
  end

  it "ends when the input closes" do
    terminal = FakeTerminal.new([] of Char)
    browser.run(terminal)
    terminal.raw_active?.should be_false
  end

  it "restores the terminal when reading fails" do
    terminal = FakeTerminal.new([] of Char, fail: true)
    expect_raises(IO::Error) { browser.run(terminal) }
    terminal.raw_active?.should be_false
  end
end

describe "Noir::TUI filters" do
  it "combines query criteria using URL globs, comma lists and secondary technologies" do
    terminal = FakeTerminal.new("j/*books*\rmget, post\rtoas3\r#catalog\rq".chars)
    browser.run(terminal)
    frame = terminal.frames.last
    frame.first.should contain("1/5 matches")
    frame[1].should eq("Route=*books*  Method=get, post  Tech=oas3  Tag=catalog")
    frame[2].should start_with("> POST    /books")
  end

  it "retains literal route spaces and removes blank routes" do
    apply = "/ books \r"
    terminal = FakeTerminal.new((apply + "/\u0015   \rq").chars)
    browser.run(terminal)
    terminal.frames[apply.size].first.should contain("0/5 matches")
    terminal.frames[apply.size][1].should eq("Route= books ")
    terminal.frames.last.should eq(terminal.frames.first)
  end

  it "discards empty alternatives and removes a list with only separators" do
    apply = "m, get,, post ,\rt , ,\r#,,\r"
    terminal = FakeTerminal.new((apply + "m\u0015 , ,\rq").chars)
    browser.run(terminal)
    terminal.frames[apply.size][1].should eq("Method=get, post")
    terminal.frames.last.should eq(terminal.frames.first)
  end

  it "skips redundant searches on reset and unchanged edits" do
    filters = Noir::TUI::Filters.new
    filters.clear.should be_false
    filters.start('m')
    "get".each_char { |key| filters.edit(key) }
    filters.edit('\r').should be_true
    filters.start('m')
    filters.edit(',')
    filters.edit('\r').should be_false
    filters.clear.should be_true
  end

  it "edits a prior value, cancels without applying and clears one criterion" do
    keys = "/books\rmget\rm\u0015post\r".chars
    terminal = FakeTerminal.new(keys + ['/', 'q', Noir::TUI::Key::Escape, 'm', '\u0015', '\r', 'q'])
    browser.run(terminal)
    frame = terminal.frames[keys.size]
    frame.first.should contain("1/5 matches")
    terminal.frames[keys.size + 2].last.should contain("Route> booksq_")
    terminal.frames[keys.size + 3].should eq(frame)
    terminal.frames.last.first.should contain("3/5 matches")
    terminal.frames.last[1].should eq("Route=books")
    terminal.frames.last[3].should start_with("> POST")
  end

  it "recovers the same report row after no matches and reset" do
    terminal = FakeTerminal.new("G/missing\rjrq".chars, size: Noir::TerminalSize.new(60, 4))
    browser.run(terminal)
    empty = terminal.frames[-2]
    empty.first.should contain("0/5 matches")
    empty[2].should contain("Press r to reset")
    terminal.frames.last.should eq(terminal.frames[1])
  end

  it "accepts non-ASCII input, backspace and an interrupt in the editor" do
    terminal = FakeTerminal.new("/도서X\u007f관\r/\u0003x".chars)
    browser.run(terminal)
    terminal.frames.last[2].should eq("> GET     /도서관")
    terminal.keys_read.should eq(9)
    terminal.raw_active?.should be_false
  end
end

describe "Noir::TUI endpoint details" do
  it "shows recorded fields, choices and source paths without inventing line numbers" do
    terminal = FakeTerminal.new(['j', '\r', 'q'])
    browser.run(terminal)
    rows = terminal.frames.last
    rows.should contain("POST /books")
    rows.should contain("  json title  |  string  |  required")
    rows.should contain("  json cover  |  string  |  optional")
    rows.should contain(%(    enum: "hard", "soft"))
    rows.should contain("  books.go:18")
    rows.should contain("  openapi.yml")
  end

  it "distinguishes missing schema and requiredness from optional fields" do
    terminal = FakeTerminal.new(['\n', Noir::TUI::Key::Escape, 'G', '\r', 'q'])
    browser.run(terminal)
    terminal.frames[1].should contain("  query page  |  type unknown  |  requiredness unknown")
    terminal.frames.last.should contain("  No parameters recorded.")
    terminal.frames.last.should contain("  No source locations recorded.")
  end

  it "scrolls long details without moving the filtered list" do
    terminal = FakeTerminal.new("/books\rj\rGg\bq".chars, size: Noir::TerminalSize.new(52, 4))
    browser.run(terminal)
    frames = terminal.frames
    frames[-5].should eq(frames.last)
    frames.last[2].should start_with("> POST")
    frames.last[1].should eq("Route=books")
    frames[-4].should eq(frames[-2])
    frames[-3].should contain("  openapi.yml")
  end

  it "keeps nested schema types, handler locations and escaped text readable" do
    child = Param.new("size", "private example", "json")
    child.schema = ParamSchema.new("integer", types: ["integer", "string"], nullable: true)
    param = Param.new("books", "", "json")
    param.schema = ParamSchema.new("array", items: ParamSchema.new("object", properties: [child]))
    endpoint = Endpoint.new("/books", "POST", [param])
    endpoint.handler = Handler.new("create", "src/\e[2Jbooks.go", 42)
    session = Noir::TUI::Session.new([endpoint])
    terminal = FakeTerminal.new(['\r', 'q'])
    session.run(terminal)
    rows = terminal.frames.last.join("\n")
    rows.should contain("books[].size  |  integer | string | null")
    rows.should contain("src/\\x1b[2Jbooks.go:42")
    rows.should_not contain("private example")
  end

  it "ignores Enter on an empty result" do
    terminal = FakeTerminal.new("/missing\r\rq".chars)
    browser.run(terminal)
    terminal.frames.last.should eq(terminal.frames[-2])
  end
end

# Change the size while the session is waiting for a key, before a resize event.
private class ResizingTerminal < FakeTerminal
  property sizes = [] of Noir::TerminalSize

  def read_key : Noir::TUI::Input?
    @size = @sizes.shift? || @size
    super
  end
end

describe "Noir::TUI layout" do
  it "fits a narrow screen, keeps the selected row on resize and survives a tiny window" do
    session = browser
    session.handle('G')
    wide = session.screen(Noir::TerminalSize.new)
    narrow = session.screen(Noir::TerminalSize.new(12, 3))
    narrow.size.should eq(3)
    narrow[0].should eq("5/5")
    narrow[1].should eq("> GET /도서")
    session.screen(Noir::TerminalSize.new(1, 1)).should eq(["q"])
    session.handle('k')
    session.screen(Noir::TerminalSize.new(0, 0)).should be_empty
    session.screen(Noir::TerminalSize.new).should eq(wide)
  end

  it "uses the new viewport for keys that arrive with a resize" do
    normal = Noir::TerminalSize.new(36, 4)
    tiny = Noir::TerminalSize.new(8, 2)
    terminal = ResizingTerminal.new("/xqQy\u0003".chars, size: normal)
    terminal.sizes = [normal, tiny, tiny, tiny, normal]
    browser.run(terminal)
    terminal.frames[2].first.should contain("Ctrl-C")
    terminal.frames.last.last.should contain("Route> y_")

    page = ResizingTerminal.new([Noir::TUI::Key::PageDown, 'q'])
    page.sizes = [normal]
    browser.run(page)
    page.frames.last.first.should eq("3/5")
  end

  it "lists every active condition in help when the summary is clipped" do
    terminal = FakeTerminal.new("/books\rmPOST\rtoas3\r#catalog\r??q".chars, size: Noir::TerminalSize.new(28, 6))
    browser.run(terminal)
    terminal.frames.last[1].should end_with("... ?")
    help = terminal.frames[-2]
    help.first.should start_with("Keyboard help")
    help[1..4].should eq(["Route=books", "Method=POST", "Tech=oas3", "Tag=catalog"])
    terminal.frames.last.should eq(terminal.frames[-3])
  end

  it "keeps the end of the details in view on width and height changes" do
    session = browser
    "j\r".each_char { |key| session.handle(key) }
    session.screen(Noir::TerminalSize.new(60, 5))
    session.handle('G')
    session.screen(Noir::TerminalSize.new(60, 5)).should contain("  openapi.yml")
    session.screen(Noir::TerminalSize.new(12, 5))[1..-2].join.should end_with("openapi.yml")
    session.screen(Noir::TerminalSize.new(12, 4))[1..-2].join.should end_with("openapi.yml")
  end

  it "anchors the first visible content when earlier lines rewrap" do
    page = Noir::TUI::Page.new("Title", ["a" * 45, "가나다라마바사아자차카타파하", "tail", "end"])
    page.screen(24, 2)
    page.offset = 3
    page.screen(24, 2)[1].should eq("파하")
    page.screen(12, 2)[1].should eq("파하")
  end

  it "remembers a logical position across consecutive resizes and a full-page view" do
    page = Noir::TUI::Page.new("Title", ["a" * 60 + "seek" + "b" * 136])
    page.screen(20, 2)
    page.offset = 3
    {20, 21, 22, 23, 120, 20}.each do |columns|
      page.screen(columns, 2)[1..-2].join.should contain("seek")
    end
    page.offset = page.limit
    page.screen(120, 2)
    page.screen(20, 2)
    page.offset.should eq(page.limit)
  end

  it "keeps the end of a long search visible while editing" do
    session = browser
    "/1234567890도서관".each_char { |key| session.handle(key) }
    session.screen(Noir::TerminalSize.new(12, 3)).last.should eq("67890도서관_")
  end

  it "keeps the prompt suffix intact with emoji and combining marks" do
    session = browser
    "/⚡⚡⚡⚡⚡⚡".each_char { |key| session.handle(key) }
    session.screen(Noir::TerminalSize.new(12, 3)).last.should eq("⚡⚡⚡⚡⚡_")
    "\u0015👩‍💻1234567890".each_char { |key| session.handle(key) }
    session.screen(Noir::TerminalSize.new(12, 3)).last.should eq("1234567890_")
    "\u0015a\u03011234567890".each_char { |key| session.handle(key) }
    session.screen(Noir::TerminalSize.new(12, 3)).last.should eq("a\u03011234567890_")
  end

  it "deletes a whole grapheme and retains the draft when resized" do
    session = browser
    "/books👩‍💻".each_char { |key| session.handle(key) }
    session.screen(Noir::TerminalSize.new(10, 2))
    session.handle('x')
    session.screen(Noir::TerminalSize.new)
    session.handle('\b')
    session.handle('\r')
    session.screen(Noir::TerminalSize.new).first.should contain("3/5 matches")
  end

  it "reflows details and closes help onto the same scrolled view" do
    session = browser
    session.handle('\r')
    size = Noir::TerminalSize.new(18, 5)
    session.screen(size)
    session.handle('j')
    detail = session.screen(size)
    session.handle('?')
    session.screen(size).first.should start_with("Keyboard help")
    session.handle('G')
    session.screen(size).join.should contain("Ctrl-C")
    session.handle(Noir::TUI::Key::Escape)
    session.screen(size).should eq(detail)
    session.screen(Noir::TerminalSize.new).should contain("  books.go:12")
  end

  it "can interrupt help and restore the terminal" do
    terminal = FakeTerminal.new(['?', '\u0003', 'j'])
    browser.run(terminal)
    terminal.frames.last.first.should start_with("Keyboard help")
    terminal.keys_read.should eq(2)
    terminal.raw_active?.should be_false
  end
end
