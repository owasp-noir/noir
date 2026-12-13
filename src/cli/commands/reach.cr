require "../common"
require "../inspect"

# `noir reach <FILE[:LINE]> [paths...] [scan flags]`
#
# Reverse lookup: which endpoints are declared in, call into, or are
# guarded/validated/sunk in this file. Each row carries the evidence
# (`via`) from that file.
module Noir::CLI::ReachCommand
  # `src/users.go:42` → {"src/users.go", 42}. A trailing `:N` is only a
  # line when N is digits, so a Windows drive or a path with a colon is
  # left alone.
  def self.parse_target(arg : String) : {String, Int32?}
    if m = arg.match(/\A(.+):(\d+)\z/)
      line = m[2].to_i?
      raise ArgumentError.new("line must be between 1 and #{Int32::MAX}") unless line && line > 0
      {m[1], line}
    else
      {arg, nil}
    end
  end

  def self.run(argv : Array(String))
    common = Inspect.parse_common(argv)
    if common.help
      print_help
      exit
    end
    Noir::CLI.die("noir reach: #{common.errors.join("; ")}", Inspect::EXIT_USAGE) unless common.errors.empty?

    positionals, scan_args = Inspect.split_positionals(common.rest)
    target = positionals.first?
    unless target
      Noir::CLI.die("noir reach: expected <FILE[:LINE]> first. Run `noir reach --help`.", Inspect::EXIT_USAGE)
    end
    file, line = begin
      parse_target(target)
    rescue ex : ArgumentError
      Noir::CLI.die("noir reach: #{ex.message}", Inspect::EXIT_USAGE)
    end

    endpoints = Inspect.load(common, scan_args + positionals[1..], verb: "reach").first.endpoints
    rows = Inspect.reach(endpoints, file, line, common.full)
    if rows.empty?
      STDERR.puts "noir reach: no recorded location matches #{file.inspect}. Check the path or try a shorter suffix."
    elsif line && rows.none? { |row| row.via.any?(&.line) }
      STDERR.puts "noir reach: no line is recorded for the evidence in #{file}; :#{line} did not order anything"
    end
    exit(Inspect.emit(rows, common))
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir reach <FILE[:LINE]> [paths...] [flags]

      Lists the endpoints that touch FILE — declared there, calling into it, or
      guarded / validated / sunk there — with the evidence in `via`. Use a
      path suffix (`users.go`, `api/users.go`) to match across directories.
      Absolute paths and paths starting with `./` or `../` match one file
      from the current directory. Each `via` entry outside the row's own
      file carries its path. For inherited Rails actions, `dispatch` points
      to the routed controller and `handler` points to the action definition.
      With `:LINE`, evidence is ordered by distance to that line and
      `nearest_line` is set when a line is recorded. The query uses recorded
      locations and orders all matches, including file-only evidence.

      #{Noir::CLI.section("EXAMPLES:")}
        noir reach src/handlers/users.go:57 ./app
        noir reach users.go --from report.json -f text

      #{Noir::CLI.section("OPTIONS:")}
      #{Inspect.common_help}
      HELP
  end
end
