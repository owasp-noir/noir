const zap = @import("zap");

// Test modules can declare an endpoint-shaped type with an example path. It
// must not be surfaced as an application route.
const TestEndpoint = struct {
    path: []const u8 = "/test-only",

    pub fn get(_: *TestEndpoint, r: zap.Request) !void {
        try r.sendBody("test fixture");
    }
};

comptime {
    _ = TestEndpoint;
}
