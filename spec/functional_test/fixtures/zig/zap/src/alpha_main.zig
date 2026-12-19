const Shared = @import("alpha_endpoint.zig");

pub fn build() void {
    const endpoint = Shared.init("/alpha");
    _ = endpoint;
}
