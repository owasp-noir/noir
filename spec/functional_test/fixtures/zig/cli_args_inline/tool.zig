const argsParser = @import("args");

pub fn main() void {
    const options = argsParser.parse(struct { color: bool = false, output: bool = false }, allocator, .print) catch return;
    _ = options;
}

const alt = @import("args");

fn other() void {
    const Options = struct { unrelated: bool };
    _ = Options;
}

fn parseMore() void {
    const Options = struct {
        pub fn init() @This() {
            return .{};
        }

        verbose: bool = false,
        @"dry-run": bool = false,
        @"test": bool = false,
    };
    _ = alt.parse(Options, allocator, .print);
    _ = unrelated.alt.parse(struct { foreign: bool }, allocator, .print);
}
