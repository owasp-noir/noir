const zap = @import("zap");
pub const Self = @This();

pub fn get(_: *Self, r: zap.Request) !void {
    try alpha.read(r);
}
