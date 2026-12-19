const Shared = @import("beta_endpoint.zig");

pub fn build() void {
    const endpoint = Shared.init("/beta");
    _ = endpoint;
}
