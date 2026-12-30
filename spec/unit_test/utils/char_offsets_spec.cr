require "spec"
require "../../../src/utils/char_offsets"

describe Noir::CharOffsets do
  ["plain ascii\nRoute::get('/a');\n  x", "// 한글 주석 😀\nRoute::get('/경로');\n  x"].each do |content|
    it "answers like the char-indexed String API (#{content.ascii_only? ? "ASCII" : "non-ASCII"})" do
      offsets = Noir::CharOffsets.new(content)
      (0..content.size).each do |i|
        offsets.char(offsets.byte(i)).should eq(i)
        offsets.line(i).should eq(content[0, i].count('\n') + 1)
        offsets.ascii_whitespace?(i).should eq(content[i]?.try(&.ascii_whitespace?) || false)
      end
      offsets.slice(3, 12).should eq(content[3...12])

      m = offsets.match(/get\('([^']+)'/, 2).should_not be_nil
      plain = content.match!(/get\('([^']+)'/, 2)
      {offsets.begin(m), offsets.end(m), m[1]}.should eq({plain.begin(0), plain.end(0), plain[1]})
      offsets.match(/\Gx/, content.size - 1).should_not be_nil
    end
  end

  it "counts paired newlines left to right only when requested" do
    source = "가\r\n\rb\n\r\nc\r\rd"
    paired = Noir::CharOffsets.new(source, paired_newlines: true)
    default = Noir::CharOffsets.new(source)
    %w[가 b c d].map { |s| paired.line(source.index!(s)) }.should eq [1, 3, 5, 7]
    (0..source.size).each do |i|
      default.line(i).should eq source[0, i].count('\n') + 1
      paired.byte(i).should eq default.byte(i)
    end
  end

  it "finds the next break from either half of a pair or an adjacent break" do
    ["", "no break", "\r\n\r\n\n\r\r", "가\r\n\rb\n\r\n😀\r\rc\n\n끝"].each do |source|
      paired = Noir::CharOffsets.new(source, paired_newlines: true, collect_chars: true)
      default = Noir::CharOffsets.new(source)
      paired.chars.should eq source.chars
      paired.chars.same?(paired.chars).should be_true
      (0..source.size).each do |pos|
        paired.char(paired.byte(pos)).should eq pos
        paired.line_end(pos).should eq(source.index(/[\r\n]/, pos) || source.size)
        default.line_end(pos).should eq(source.index('\n', pos) || source.size)
      end
    end
  end
end
