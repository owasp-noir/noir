const tk = @import("tokamak");
const widgets = @import ("api/audit_widgets.zig");

pub const routes: []const tk.Route = &.{
    .group ("/admin", &.{
        .router (widgets),
    }),
};
