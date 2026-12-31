require "spec"
require "../../../src/miniparsers/python_request_fields"

private alias InterpolationKeys = Noir::PythonRequestKeys

private def interpolation_key(text : String, values = {} of String => String)
  InterpolationKeys.resolve(text, InterpolationKeys::Lookup.new { |name| values[name]? })
end

describe "Python concrete f-string keys" do
  {
    %q(rf'\{NAME}')                   => "\\page",
    %q(f'line\n{NAME}')               => "line\npage",
    %q(f'{{{NAME}}}')                 => "{page}",
    %q(f'{NAME + "_size"}')           => "page_size",
    %q(f'{"page"}')                   => "page",
    %q(f'{"-".join([NAME, "size"])}') => "page-size",
    "f\"\"\"line\n{NAME}\"\"\""       => "line\npage",
    %q(f'{NAME!s}')                   => "page",
    %q(f'{NAME}' f'_{LAST}')          => "page_size",
    %q(f"quote\'{NAME}")              => "quote'page",
    %q(f'{EMPTY}')                    => "",
  }.each do |source, expected|
    it "resolves concrete interpolation #{source}" do
      interpolation_key(source, {"NAME" => "page", "LAST" => "size", "EMPTY" => ""}).should eq(expected)
    end
  end

  [
    %q(f'{NAME!r}'),
    %q(f'{NAME:>5}'),
    %q(f'{NAME=}'),
    %q(f'{UNKNOWN}'),
  ].each do |source|
    it "does not guess unsupported interpolation #{source}" do
      interpolation_key(source, {"NAME" => "page"}).should be_nil
    end
  end

  it "bounds the completed interpolation" do
    interpolation_key(%q(f'{NAME}{NAME}'), {"NAME" => "x" * 3000}).should be_nil
  end

  it "bounds input before parsing" do
    interpolation_key("'#{"x" * InterpolationKeys::MAX_SIZE}'").should be_nil
  end

  it "bounds nested interpolation expressions" do
    interpolation_key("f'{#{"'a' + (" * 20}'z'#{")" * 20}}'").should be_nil
  end

  it "normalizes physical newlines before decoding explicit escapes" do
    interpolation_key("f'''line\r\n{NAME}'''", {"NAME" => "page"}).should eq("line\npage")
    interpolation_key("rf'''line\r{NAME}'''", {"NAME" => "page"}).should eq("line\npage")
    interpolation_key(%q(f'\r{NAME}'), {"NAME" => "page"}).should eq("\rpage")
    interpolation_key(%q(f'\x7b\x7b{NAME}'), {"NAME" => "page"}).should eq("{{page")
  end

  it "keeps unsupported Unicode escapes unresolved" do
    values = {"NAME" => "page"}
    interpolation_key(%q(f'\N{SNOWMAN}{NAME}'), values).should be_nil
    interpolation_key(%q(f'\ud800{NAME}'), values).should be_nil
    interpolation_key(%q(f'\U00110000{NAME}'), values).should be_nil
    interpolation_key(%q(f'{"\N{SNOWMAN}"}{NAME}'), values).should be_nil
  end

  it "preserves escaped backslashes and supported text escapes" do
    values = {"NAME" => "page"}
    interpolation_key(%q(f'\\N{{SNOWMAN}}{NAME}'), values).should eq("\\N{SNOWMAN}page")
    interpolation_key(%q(f'\u2603{NAME}'), values).should eq("☃page")
    interpolation_key(%q(f'\q{NAME}'), values).should eq("\\qpage")
  end
end
