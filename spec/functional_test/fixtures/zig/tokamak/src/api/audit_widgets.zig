pub fn @"GET /audit"() !void {
    try audit.read();
}
