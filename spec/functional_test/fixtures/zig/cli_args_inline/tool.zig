const argsParser = @import("args");

pub fn main() void {
    const options = argsParser.parse(struct { color: bool = false, output: bool = false }, allocator, .print) catch return;
    _ = options;
}
