const std = @import("std");

pub fn main() !void {
    const addr = try std.net.Address.parseIp4("127.0.0.1", 8080);
    var server = try addr.listen(.{});
    defer server.deinit();

    while (true) {
        const conn = try server.accept();
        defer conn.stream.close();

        var read_buffer: [4096]u8 = undefined;
        var http_server = std.http.Server.init(conn, &read_buffer);
        var request = try http_server.receiveHead();
        try route(&request);
    }
}

fn route(request: *std.http.Server.Request) !void {
    if (request.head.method == .GET and std.mem.eql(u8, request.head.target, "/")) {
        try request.respond("ok", .{});
    } else if (std.mem.eql(u8, request.head.target, "/users") and request.head.method == .POST) {
        try createUser(request);
    } else if (request.head.method == .GET) {
        if (std.mem.eql(u8, request.head.target, "/users/:id")) {
            try getUser(request);
        }
    }

    switch (request.head.method) {
        .DELETE => {
            if (std.mem.eql(u8, request.head.target, "/users/:id")) {
                try deleteUser(request);
            }
        },
        .PATCH => {
            const target: []const u8 = request.head.target;
            if (std.mem.eql(u8, target, "/users/:id")) {
                try updateUser(request);
            }
        },
        else => {},
    }

    const path = request.head.target;
    if (std.mem.eql(u8, path, "/health")) {
        try health(request);
    }

    const method: std.http.Method = request.head.method;
    if (method == .OPTIONS and std.mem.eql(u8, request.head.target, "/options")) {
        try options(request);
    }

    if ((request.head.method == .GET or request.head.method == .HEAD) and
        std.mem.eql(u8, request.head.target, "/multi"))
    {
        try multi(request);
    }

    if (request.head.method == .GET or request.head.method == .HEAD) {
        if (std.mem.eql(u8, request.head.target, "/multi-nested")) {
            try multi(request);
        }
    }

    switch (request.head.target) {
        "/switch-health" => {
            try switchHealth(request);
        },
        "/outer" => {
            switch (request.head.method) {
                .GET => {
                    switch (mode) {
                        .POST => {
                            if (std.mem.eql(u8, request.head.target, "/nested-method")) {
                                try nestedMethod(request);
                            }
                        },
                        else => {},
                    }
                    switch (other_target) {
                        "/phantom" => {
                            try phantomRoute(request);
                        },
                        else => {},
                    }
                    try outerRoute(request);
                },
                else => {},
            }
        },
        else => {},
    }
}

fn createUser(request: *std.http.Server.Request) !void {
    try request.respond("created", .{});
}

fn getUser(request: *std.http.Server.Request) !void {
    try request.respond("user", .{});
}

fn deleteUser(request: *std.http.Server.Request) !void {
    try request.respond("deleted", .{});
}

fn updateUser(request: *std.http.Server.Request) !void {
    try request.respond("updated", .{});
}

fn health(request: *std.http.Server.Request) !void {
    try request.respond("ok", .{});
}

fn options(request: *std.http.Server.Request) !void {
    try request.respond("ok", .{});
}

fn switchHealth(request: *std.http.Server.Request) !void {
    try request.respond("ok", .{});
}

fn multi(request: *std.http.Server.Request) !void {
    try request.respond("ok", .{});
}

fn nestedMethod(request: *std.http.Server.Request) !void {
    try request.respond("ok", .{});
}

fn outerRoute(request: *std.http.Server.Request) !void {
    try request.respond("ok", .{});
}

fn phantomRoute(request: *std.http.Server.Request) !void {
    try request.respond("no", .{});
}

fn unrelatedTargetCheck(target: []const u8, request: *std.http.Server.Request) !void {
    if (std.mem.eql(u8, target, "/phantom")) {
        try phantomRoute(request);
    }
}

fn unrelatedModeCheck(method: SomeMode, request: *std.http.Server.Request) !void {
    if (method == .POST and std.mem.eql(u8, request.head.target, "/mode-phantom")) {
        try phantomRoute(request);
    }
}

test "routes in test blocks are ignored" {
    const request = fakeRequest();
    if (std.mem.eql(u8, request.head.target, "/test-only")) {
        try health(request);
    }
}
