const std = @import("std");
const zinc = @import("../zinc.zig");
const Context = zinc.Context;
const HandlerFn = zinc.HandlerFn;

pub const Middleware = @This();
const Self = @This();

pub fn cors() HandlerFn {
    const H = struct {
        fn handle(ctx: *Context) anyerror!void {
            try ctx.response.setHeader("Access-Control-Allow-Origin", ctx.request.getHeader("Origin") orelse "*");

            if (ctx.request.method == .OPTIONS) {
                try ctx.response.setHeader("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS");
                try ctx.response.setHeader("Access-Control-Allow-Headers", "Content-Type");
                try ctx.response.setHeader("Access-Control-Allow-Private-Network", "true");
                ctx.response.setStatus(.no_content);
                return;
            }

            try ctx.next();
        }
    };
    return H.handle;
}

/// Request logging middleware (Gin's `gin.Logger()`).
/// Logs HTTP method, target, response status code, and latency in microseconds.
pub fn logger() HandlerFn {
    const H = struct {
        fn handle(ctx: *Context) anyerror!void {
            const io = std.Io.Threaded.global_single_threaded.io();
            const start = std.Io.Clock.now(.awake, io).nanoseconds;
            defer {
                const elapsed_ns = std.Io.Clock.now(.awake, io).nanoseconds - start;
                const elapsed_us = @divTrunc(elapsed_ns, std.time.ns_per_us);
                std.log.info("[ZINC] {s} {s} -> {d} ({d}us)", .{
                    @tagName(ctx.request.method),
                    ctx.request.target,
                    @intFromEnum(ctx.response.status),
                    elapsed_us,
                });
            }
            try ctx.next();
        }
    };
    return H.handle;
}

/// Error-recovery middleware (Gin's `gin.Recovery()`).
/// Catches errors returned by downstream middleware/handlers and responds with
/// `500 Internal Server Error` instead of terminating the connection.
pub fn recovery() HandlerFn {
    const H = struct {
        fn handle(ctx: *Context) anyerror!void {
            ctx.next() catch |err| {
                std.log.warn("[ZINC] recovered error on {s} {s}: {}", .{
                    @tagName(ctx.request.method),
                    ctx.request.target,
                    err,
                });
                try ctx.abortWithText(.internal_server_error, "Internal Server Error");
            };
        }
    };
    return H.handle;
}

pub const BasicAuthAccount = struct {
    username: []const u8,
    password: []const u8,
};

/// HTTP Basic Authentication middleware (Gin's `gin.BasicAuth(accounts)`).
/// Decodes `Authorization: Basic <base64>` on the stack (zero heap allocations).
/// On success sets `ctx.setString("auth_user", username)` and calls `ctx.next()`.
pub fn basicAuth(comptime accounts: []const BasicAuthAccount) HandlerFn {
    const H = struct {
        fn handle(ctx: *Context) anyerror!void {
            const auth = ctx.getHeader("Authorization") orelse {
                try ctx.setHeader("WWW-Authenticate", "Basic realm=\"Authorization Required\"");
                try ctx.abortWithText(.unauthorized, "Unauthorized");
                return;
            };
            const prefix = "Basic ";
            if (!std.mem.startsWith(u8, auth, prefix)) {
                try ctx.setHeader("WWW-Authenticate", "Basic realm=\"Authorization Required\"");
                try ctx.abortWithText(.unauthorized, "Unauthorized");
                return;
            }
            const encoded = std.mem.trim(u8, auth[prefix.len..], " \t");
            var decoded_buf: [256]u8 = undefined;
            const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch {
                try ctx.abortWithText(.unauthorized, "Unauthorized");
                return;
            };
            if (decoded_len > decoded_buf.len) {
                try ctx.abortWithText(.unauthorized, "Unauthorized");
                return;
            }
            std.base64.standard.Decoder.decode(decoded_buf[0..decoded_len], encoded) catch {
                try ctx.abortWithText(.unauthorized, "Unauthorized");
                return;
            };
            const creds = decoded_buf[0..decoded_len];
            const colon = std.mem.indexOfScalar(u8, creds, ':') orelse {
                try ctx.abortWithText(.unauthorized, "Unauthorized");
                return;
            };
            const user = creds[0..colon];
            const pass = creds[colon + 1 ..];

            inline for (accounts) |acc| {
                if (std.mem.eql(u8, user, acc.username) and std.mem.eql(u8, pass, acc.password)) {
                    try ctx.setString("auth_user", acc.username);
                    try ctx.next();
                    return;
                }
            }

            try ctx.setHeader("WWW-Authenticate", "Basic realm=\"Authorization Required\"");
            try ctx.abortWithText(.unauthorized, "Unauthorized");
        }
    };
    return H.handle;
}

pub const CorsConfig = struct {
    allow_origin: []const u8 = "*",
    allow_methods: []const u8 = "GET, POST, PUT, DELETE, PATCH, OPTIONS",
    allow_headers: []const u8 = "Content-Type, Authorization",
    allow_credentials: bool = false,
    max_age: ?[]const u8 = null,
};

/// Configurable CORS middleware evaluated at comptime for zero runtime overhead.
pub fn corsWithConfig(comptime config: CorsConfig) HandlerFn {
    const H = struct {
        fn handle(ctx: *Context) anyerror!void {
            if (comptime std.mem.eql(u8, config.allow_origin, "*")) {
                try ctx.setHeader("Access-Control-Allow-Origin", ctx.request.getHeader("Origin") orelse "*");
            } else {
                try ctx.setHeader("Access-Control-Allow-Origin", config.allow_origin);
            }
            if (comptime config.allow_credentials) {
                try ctx.setHeader("Access-Control-Allow-Credentials", "true");
            }
            if (ctx.request.method == .OPTIONS) {
                try ctx.setHeader("Access-Control-Allow-Methods", config.allow_methods);
                try ctx.setHeader("Access-Control-Allow-Headers", config.allow_headers);
                if (comptime config.max_age != null) {
                    try ctx.setHeader("Access-Control-Max-Age", config.max_age.?);
                }
                ctx.response.setStatus(.no_content);
                return;
            }
            try ctx.next();
        }
    };
    return H.handle;
}

var request_id_counter: std.atomic.Value(u64) = .init(1);

/// Request ID middleware: echoes incoming `X-Request-ID` or generates a unique
/// hex ID, storing it under `ctx.setString("request_id", id)` and response header `X-Request-ID`.
pub fn requestId() HandlerFn {
    const H = struct {
        fn handle(ctx: *Context) anyerror!void {
            const id: []const u8 = if (ctx.getHeader("X-Request-ID")) |incoming|
                incoming
            else blk: {
                const seq = request_id_counter.fetchAdd(1, .monotonic);
                const formatted = try std.fmt.allocPrint(ctx.allocator, "req-{x:0>12}", .{seq});
                errdefer ctx.allocator.free(formatted);
                break :blk try ctx.allocOwnedString(formatted);
            };
            try ctx.setString("request_id", id);
            try ctx.setHeader("X-Request-ID", id);
            try ctx.next();
        }
    };
    return H.handle;
}
