const jetzig = @import("jetzig");

const Helper = struct {
    pub fn index() void {
        _ = params.get("nested");
    }

    pub fn delete() void {}
};

pub fn @"index"(request: *jetzig.Request, data: *jetzig.Data) !jetzig.View {
    const params = try request.params();
    _ = params.get("sort",);
    _ = params.get("prefix" ++ key);
    _ = cache.params.get("other");
    return request.render(.ok);
}

pub fn get(id: []const u8, request: *jetzig.Request, data: *jetzig.Data) !jetzig.View {
    _ = id;
    return request.render(.ok);
}
