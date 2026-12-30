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
