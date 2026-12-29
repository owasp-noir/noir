const Router = @import("../api.zig").AppRouter;

pub fn registerFormatted(router: *Router) void {
    router.get ( // example
        "/formatted", formatted, .{});
}

fn formatted(_: anytype, res: anytype) !void {
    const Formatter = struct {
        fn @"render-text"() []const u8 {
            return formatLabel();
        }
    };
    try res.write(Formatter.@"render-text"());
}

fn formatLabel() []const u8 {
    return "formatted";
}
