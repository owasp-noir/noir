const Router = @import("../api.zig").AppRouter;

pub fn registerFormatted(router: *Router) void {
    router.get ( // example
        "/formatted", formatted, .{});
}

fn formatted(_: anytype, res: anytype) !void {
    try res.write("formatted");
}
