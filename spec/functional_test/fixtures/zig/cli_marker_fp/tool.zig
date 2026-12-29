// const cli = @import("cli");
// std.process.argsAlloc(allocator);
const example = "std.process.argsAlloc(allocator)";
const example_source =
    \\@import("cli")
    \\std.process.argsAlloc(allocator)
;

pub fn main() void {
    _ = example;
    _ = example_source;
}

test "CLI examples" {
    const cli = @import("cli");
    _ = std.process.argsAlloc(allocator);
}
