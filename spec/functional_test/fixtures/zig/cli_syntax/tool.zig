const std = @import("std");
const cli = @import("cli");

test main {
    _ = args[9];
    _ = std.posix.getenv("TEST_ONLY");
    _ = .{ .long_name = "--ghost" };
}

pub fn main() !void {
    const args = try std.process.argsAlloc(allocator);
    _ = args[0]; _ = args[1]; _ = args[
        2
    ];
    _ = obj.args[3];
    _ = .{ .long_name = "--all" }; _ = .{ .long_name = // same option list
        "--verbose" };
    _ = .{ .long_name = "part" ++ suffix };
    _ = std.process.getEnvVarOwned(arena.allocator(), "MODE");
    _ = std.posix.getenv("DYNAMIC" ++ suffix);
    _ = std.posix.getenv("HOME",);
    const help =
        \\--example
    ;
}
