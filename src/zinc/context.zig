const std = @import("std");
const URL = @import("url");
const RespondOptions = std.http.Server.Request.RespondOptions;
const Header = std.http.Header;
const Stringify = std.json.Stringify;

const zinc = @import("../zinc.zig");
const Request = zinc.Request;
const Response = zinc.Response;
const Config = zinc.Config;
const Param = zinc.Param;
const Route = zinc.Route;

const IO = zinc.AIO.IO;

pub const Context = @This();
const Self = @This();

const handlerFn = *const fn (*Context) anyerror!void;

pub const ContextValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,
    ptr: *anyopaque,
};

pub const SameSite = enum {
    lax,
    strict,
    none,

    pub fn asString(self: SameSite) []const u8 {
        return switch (self) {
            .lax => "Lax",
            .strict => "Strict",
            .none => "None",
        };
    }
};

pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    path: []const u8 = "/",
    domain: []const u8 = "",
    max_age: ?i64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: ?SameSite = null,
};

pub const FormFile = struct {
    name: []const u8,
    filename: []const u8,
    content_type: []const u8,
    content: []const u8,
};

pub const MultipartForm = struct {
    allocator: std.mem.Allocator,
    values: std.StringHashMapUnmanaged([]const u8) = .empty,
    files: std.StringHashMapUnmanaged(FormFile) = .empty,

    pub fn deinit(self: *MultipartForm) void {
        self.values.deinit(self.allocator);
        self.files.deinit(self.allocator);
    }
};

/// Result wrapper returned by `ctx.bind(T)` so callers can uniformly `defer bound.deinit()`
/// whether the request was bound from JSON (which allocates) or from query/form (zero-copy).
pub fn Bound(comptime T: type) type {
    return struct {
        value: T,
        parsed: ?std.json.Parsed(T) = null,

        pub fn deinit(self: *const @This()) void {
            if (self.parsed) |p| p.deinit();
        }
    };
}

allocator: std.mem.Allocator,

// TODO, Remove.
// conn is no longer used, we use socket fd directly
conn: std.posix.socket_t = undefined,

// TODO
io: *IO = undefined,

done: bool = false,
// server: posix.socket_t,
// client: posix.socket_t,
accepted_sock: std.posix.socket_t = IO.INVALID_SOCKET,
// send_buf: [10]u8 = [_]u8{ 1, 0, 1, 0, 1, 0, 1, 0, 1, 0 },
// recv_buf: [5]u8 = [_]u8{ 0, 1, 0, 1, 0 },
recv_buf: []u8 = undefined,
// sent: usize = 0,
received: usize = 0,

request: *Request = undefined,
response: *Response = undefined,

query: ?std.Uri.Component = null,

params: std.StringHashMap(Param) = undefined,

query_map: ?std.StringHashMap(std.ArrayList([]const u8)) = null,

// Slice of optional function pointers
handlers: std.array_list.Managed(handlerFn) = undefined,

index: u8 = 0, // Adjust the type based on your specific needs

aborted: bool = false,

/// Matched route pattern (e.g. `"/users/:id"`), set by `Route.handle`.
full_path: []const u8 = "",

/// Lazy per-request key-value store for passing data between middleware and handlers.
keys: ?std.StringHashMapUnmanaged(ContextValue) = null,

/// Lazy list of errors collected during request handling (Gin's `c.Errors`).
errors: ?std.ArrayListUnmanaged(anyerror) = null,

/// Lazy list of allocator-owned strings created for response headers (e.g. Set-Cookie).
owned_strings: ?std.ArrayListUnmanaged([]u8) = null,

data: *anyopaque = undefined,

pub fn deinitOwnedResources(self: *Self) void {
    if (self.keys) |*k| {
        k.deinit(self.allocator);
        self.keys = null;
    }
    if (self.errors) |*errs| {
        errs.deinit(self.allocator);
        self.errors = null;
    }
    if (self.owned_strings) |*list| {
        for (list.items) |s| {
            self.allocator.free(s);
        }
        list.deinit(self.allocator);
        self.owned_strings = null;
    }
}

/// Allocate a string owned by this Context (freed when the Context is destroyed).
/// Useful for dynamically formatted response headers (Set-Cookie, Content-Disposition, X-Request-ID).
pub fn allocOwnedString(self: *Self, slice: []u8) anyerror![]const u8 {
    if (self.owned_strings == null) {
        self.owned_strings = .empty;
    }
    try self.owned_strings.?.append(self.allocator, slice);
    return slice;
}

pub fn destroy(self: *Self) void {
    self.params.deinit();
    if (self.query_map != null) {
        self.query_map.?.deinit();
    }
    self.deinitOwnedResources();
    // Don't deinit handlers - they may be borrowed from route
    // The route/router will handle deinit of handlers
    // This prevents double-free when handlers are assigned from route.handlers

    // self.io.cancelAll();

    // Note: In object pool scenario, request and response are managed by the pool
    // They should not be destroyed here. The pool will handle their lifecycle.
    // Only destroy them if they are not from pool (legacy behavior)
    // For now, we'll always destroy them for backward compatibility
    // TODO: Add a flag to indicate if request/response are from pool
    self.response.deinit();

    self.request.deinit();

    const allocator = self.allocator;
    allocator.destroy(self);
}

/// Destroy context without destroying request and response
/// Used when request/response are managed by object pool
pub fn destroyWithoutRequestResponse(self: *Self) void {
    self.params.deinit();
    if (self.query_map != null) {
        self.query_map.?.deinit();
    }
    self.deinitOwnedResources();

    // Don't destroy request and response - they are managed by object pool
    // Just destroy the context itself
    const allocator = self.allocator;
    allocator.destroy(self);
}

/// Reset the context object for reuse in object pool
/// Clears params, query_map, handlers and resets fields
/// Note: HashMaps and ArrayLists are not cleared here to avoid API issues
/// They will be overwritten on next use, which is safe for object pool
pub fn reset(self: *Self) void {
    // Don't clear HashMaps/ArrayLists - they will be overwritten on next use
    // Clearing requires complex iteration and can be expensive
    // For object pool, we can just reset the fields
    // The data structures will be reused and overwritten naturally
    self.query = null;
    self.index = 0;
    self.done = false;
    self.aborted = false;
    self.deinitOwnedResources();
}

pub fn init(self: Self) anyerror!*Context {
    // var io = try IO.IO.init(32, 0);
    const ctx = try self.allocator.create(Context);
    errdefer self.allocator.destroy(ctx);

    ctx.* = .{
        // .io = &io,
        .allocator = self.allocator,
        .request = self.request,
        .response = self.response,
        .params = std.StringHashMap(Param).init(self.allocator),
        .query = self.request.query,
        .query_map = self.query_map,
        .handlers = std.array_list.Managed(handlerFn).init(self.allocator),
        .index = self.index,
        .conn = self.conn,
        .recv_buf = self.recv_buf,
        .data = self.data,
    };

    return ctx;
}

pub fn html(self: *Self, content: []const u8, conf: Config.Context) anyerror!void {
    if (conf.keep_alive) {
        try self.setHeader("Connection", "keep-alive");
    }
    try self.setHeader("Content-Type", "text/html");
    try self.setBody(content);
    try self.setStatus(conf.status);
}

pub fn text(self: *Self, content: []const u8, conf: Config.Context) anyerror!void {
    if (conf.keep_alive) {
        try self.setHeader("Connection", "keep-alive");
    }
    try self.setHeader("Content-Type", "text/plain");
    // Always append to existing body in middleware chain
    // This allows middleware to build up the response body
    try self.response.appendBody(content);
    try self.setStatus(conf.status);
}

pub fn json(self: *Self, value: anytype, conf: Config.Context) anyerror!void {
    if (conf.keep_alive) {
        try self.setHeader("Connection", "keep-alive");
    }

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();

    var stringify = Stringify{
        .writer = &out.writer,
        .options = .{},
    };
    try writeJson(&stringify, value);

    try self.setHeader("Content-Type", "application/json");
    const slice = try out.toOwnedSlice();
    if (self.response.body) |old_body| {
        self.allocator.free(old_body);
    }
    self.response.body = slice;
    try self.setStatus(conf.status);
}

pub fn send(self: *Self, content: []const u8, options: RespondOptions) anyerror!void {
    try self.response.send(content, options);
}

pub fn file(
    self: *Self,
    file_path: []const u8,
    conf: Config.Context,
) anyerror!void {
    if (!isFilePath(file_path)) {
        return error.NotFound;
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    var f = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer f.close(io);

    // Read the file into a buffer using the 0.17 std.Io API
    const stat = try f.stat(io);
    if (stat.kind == .directory) return error.NotFound;
    const buffer = try self.allocator.alloc(u8, stat.size);
    defer self.allocator.free(buffer);
    _ = try f.readPositionalAll(io, buffer, 0);

    try self.setHeader("Content-Type", mimeTypeForPath(file_path));
    try self.setBody(buffer);

    try self.setStatus(conf.status);
}

pub fn dir(self: *Self, dir_name: []const u8, conf: Config.Context) anyerror!void {
    const target = self.request.target;

    const target_file = std.fs.path.basename(target);

    var targets = std.mem.splitSequence(u8, target, "/");

    // Todo, ????
    _ = targets.first();

    var dirs = std.mem.splitSequence(u8, dir_name, targets.next().?);

    var sub_path: []u8 = undefined;
    if (dirs.buffer.len > 0) {
        sub_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dirs.first(), target });
    } else {
        sub_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir_name, target_file });
    }
    defer self.allocator.free(sub_path);

    const io = std.Io.Threaded.global_single_threaded.io();
    var f = std.Io.Dir.cwd().openFile(io, sub_path, .{}) catch |err| {
        return err;
    };
    defer f.close(io);

    // Read the file into a buffer using the 0.17 std.Io API
    const stat = try f.stat(io);
    const buffer = try self.allocator.alloc(u8, stat.size);
    defer self.allocator.free(buffer);
    _ = try f.readPositionalAll(io, buffer, 0);

    try self.setHeader("Content-Type", mimeTypeForPath(sub_path));
    try self.setBody(buffer);
    try self.setStatus(conf.status);
}

pub fn getParam(self: *Self, key: []const u8) ?Param {
    return self.params.get(key);
}

/// Gin-style path parameter lookup. Returns `""` when `key` is not present.
pub fn param(self: *Self, key: []const u8) []const u8 {
    if (self.params.get(key)) |p| return p.value;
    return "";
}

pub fn getQuery(self: *Self, key: []const u8) ?[]const u8 {
    const values = self.queryValues(key) catch return null;
    if (values.items.len == 0) return null;
    return values.items[0];
}

/// Gin-style query parameter lookup. Returns `""` when `key` is not present.
pub fn queryParam(self: *Self, key: []const u8) []const u8 {
    return self.getQuery(key) orelse "";
}

/// Gin-style query parameter lookup with fallback default value.
pub fn defaultQuery(self: *Self, key: []const u8, default_value: []const u8) []const u8 {
    return self.getQuery(key) orelse default_value;
}

/// Read a request header (case-insensitive, zero-copy when parsed from raw HTTP).
pub fn getHeader(self: *Self, key: []const u8) ?[]const u8 {
    return self.request.getHeader(key);
}

/// Gin-style response header setter (alias for `setHeader`).
pub fn header(self: *Self, key: []const u8, value: []const u8) anyerror!void {
    try self.setHeader(key, value);
}

/// Return the request's `Content-Type` header value, if present.
pub fn contentType(self: *Self) ?[]const u8 {
    return self.request.getContentType();
}

/// Return the raw request body bytes.
/// Prefers `request.body` (populated by the HTTP parser) and falls back to
/// `recv_buf[0..content_length]` for in-process test contexts that place raw
/// body bytes directly in `recv_buf`.
pub fn requestBody(self: *Self) []const u8 {
    if (self.request.body.len > 0) return self.request.body;
    if (self.request.head.content_length) |cl| {
        const len: usize = @intCast(cl);
        if (self.recv_buf.len >= len) {
            return self.recv_buf[0..len];
        }
    }
    return self.recv_buf;
}

/// Parse the JSON request body into a Zig type `T`.
/// Caller owns the returned `std.json.Parsed(T)` and should `defer parsed.deinit()`.
pub fn bindJson(self: *Self, comptime T: type) anyerror!std.json.Parsed(T) {
    const body = self.requestBody();
    if (body.len == 0) return error.EmptyBody;
    return std.json.parseFromSlice(T, self.allocator, body, .{
        .ignore_unknown_fields = true,
    });
}

/// Gin-style formatted plain-text response: `try ctx.string(.ok, "hello {s}", .{name});`.
pub fn string(self: *Self, status_code: std.http.Status, comptime fmt: []const u8, args: anytype) anyerror!void {
    const formatted = try std.fmt.allocPrint(self.allocator, fmt, args);
    defer self.allocator.free(formatted);
    try self.setHeader("Content-Type", "text/plain");
    try self.setBody(formatted);
    try self.setStatus(status_code);
}

/// Send raw bytes with an explicit status code and `Content-Type` (Gin's `c.Data`).
pub fn bytes(self: *Self, status_code: std.http.Status, content_type: []const u8, payload: []const u8) anyerror!void {
    try self.setHeader("Content-Type", content_type);
    try self.setBody(payload);
    try self.setStatus(status_code);
}

/// Respond with `204 No Content`.
pub fn noContent(self: *Self) anyerror!void {
    try self.setStatus(.no_content);
}

/// Store a typed value in the per-request key-value map (Gin's `c.Set`).
pub fn set(self: *Self, key: []const u8, value: ContextValue) anyerror!void {
    if (self.keys == null) {
        self.keys = .empty;
    }
    try self.keys.?.put(self.allocator, key, value);
}

/// Retrieve a typed value from the per-request key-value map (Gin's `c.Get`).
pub fn get(self: *const Self, key: []const u8) ?ContextValue {
    if (self.keys) |k| return k.get(key);
    return null;
}

pub fn setString(self: *Self, key: []const u8, value: []const u8) anyerror!void {
    try self.set(key, .{ .string = value });
}

pub fn getString(self: *const Self, key: []const u8) ?[]const u8 {
    const v = self.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn setInt(self: *Self, key: []const u8, value: i64) anyerror!void {
    try self.set(key, .{ .int = value });
}

pub fn getInt(self: *const Self, key: []const u8) ?i64 {
    const v = self.get(key) orelse return null;
    return switch (v) {
        .int => |n| n,
        else => null,
    };
}

pub fn setBool(self: *Self, key: []const u8, value: bool) anyerror!void {
    try self.set(key, .{ .boolean = value });
}

pub fn getBool(self: *const Self, key: []const u8) ?bool {
    const v = self.get(key) orelse return null;
    return switch (v) {
        .boolean => |b| b,
        else => null,
    };
}

/// Read a cookie value by name from the request `Cookie` header (zero-allocation).
pub fn cookie(self: *Self, name: []const u8) ?[]const u8 {
    const raw = self.getHeader("Cookie") orelse return null;
    var parts = std.mem.splitScalar(u8, raw, ';');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const k = std.mem.trim(u8, trimmed[0..eq], " \t");
        if (std.mem.eql(u8, k, name)) {
            return std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        }
    }
    return null;
}

/// Append a `Set-Cookie` header to the response.
pub fn setCookie(self: *Self, c: Cookie) anyerror!void {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();

    try out.writer.print("{s}={s}", .{ c.name, c.value });
    if (c.path.len > 0) {
        try out.writer.print("; Path={s}", .{c.path});
    }
    if (c.domain.len > 0) {
        try out.writer.print("; Domain={s}", .{c.domain});
    }
    if (c.max_age) |age| {
        try out.writer.print("; Max-Age={d}", .{age});
    }
    if (c.http_only) {
        try out.writer.writeAll("; HttpOnly");
    }
    if (c.secure) {
        try out.writer.writeAll("; Secure");
    }
    if (c.same_site) |ss| {
        try out.writer.print("; SameSite={s}", .{ss.asString()});
    }

    const slice = try out.toOwnedSlice();
    errdefer self.allocator.free(slice);

    if (self.owned_strings == null) {
        self.owned_strings = .empty;
    }
    try self.owned_strings.?.append(self.allocator, slice);
    try self.setHeader("Set-Cookie", slice);
}

/// Prevent pending handlers in the middleware chain from being called (Gin's `c.Abort`).
pub fn abort(self: *Self) void {
    self.aborted = true;
}

/// Return true if the current handler chain was aborted.
pub fn isAborted(self: *const Self) bool {
    return self.aborted;
}

/// Abort the chain and set the HTTP response status (Gin's `c.AbortWithStatus`).
pub fn abortWithStatus(self: *Self, status_code: std.http.Status) anyerror!void {
    self.abort();
    try self.setStatus(status_code);
}

/// Abort the chain and write a plain-text response with `status_code`.
pub fn abortWithText(self: *Self, status_code: std.http.Status, content: []const u8) anyerror!void {
    self.abort();
    try self.setHeader("Content-Type", "text/plain");
    try self.setBody(content);
    try self.setStatus(status_code);
}

/// Abort the chain and write a JSON response with `status_code` (Gin's `c.AbortWithStatusJSON`).
pub fn abortWithJson(self: *Self, status_code: std.http.Status, value: anytype) anyerror!void {
    self.abort();
    try self.json(value, .{ .status = status_code });
}

/// Return the matched route template pattern (e.g. `"/users/:id"`), like Gin's `c.FullPath()`.
pub fn fullPath(self: *const Self) []const u8 {
    return self.full_path;
}

/// Pretty-printed 2-space indented JSON response (Gin's `c.IndentedJSON`).
pub fn indentedJson(self: *Self, value: anytype, conf: Config.Context) anyerror!void {
    if (conf.keep_alive) {
        try self.setHeader("Connection", "keep-alive");
    }

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();

    var stringify = Stringify{
        .writer = &out.writer,
        .options = .{ .whitespace = .indent_2 },
    };
    try writeJson(&stringify, value);

    try self.setHeader("Content-Type", "application/json; charset=utf-8");
    const slice = try out.toOwnedSlice();
    if (self.response.body) |old_body| {
        self.allocator.free(old_body);
    }
    self.response.body = slice;
    try self.setStatus(conf.status);
}

/// JSONP response (Gin's `c.JSONP`): wraps serialized JSON in `callback(...);`.
pub fn jsonp(self: *Self, callback: []const u8, value: anytype, conf: Config.Context) anyerror!void {
    if (conf.keep_alive) {
        try self.setHeader("Connection", "keep-alive");
    }

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();

    if (callback.len > 0) {
        try out.writer.writeAll(callback);
        try out.writer.writeByte('(');
    }
    var stringify = Stringify{
        .writer = &out.writer,
        .options = .{},
    };
    try writeJson(&stringify, value);
    if (callback.len > 0) {
        try out.writer.writeAll(");");
    }

    try self.setHeader("Content-Type", "application/javascript; charset=utf-8");
    const slice = try out.toOwnedSlice();
    if (self.response.body) |old_body| {
        self.allocator.free(old_body);
    }
    self.response.body = slice;
    try self.setStatus(conf.status);
}

/// Serve a file as a downloadable attachment (Gin's `c.FileAttachment`).
pub fn fileAttachment(self: *Self, file_path: []const u8, filename: []const u8) anyerror!void {
    const disp = try std.fmt.allocPrint(self.allocator, "attachment; filename=\"{s}\"", .{filename});
    errdefer self.allocator.free(disp);
    const owned = try self.allocOwnedString(disp);
    try self.setHeader("Content-Disposition", owned);
    try self.file(file_path, .{});
}

/// Append a Server-Sent Event frame (`event: ...\ndata: ...\n\n`) and set SSE headers (Gin's `c.SSEvent`).
pub fn sseEvent(self: *Self, event: ?[]const u8, payload: []const u8) anyerror!void {
    if (!self.hasResponseHeader("Content-Type")) {
        try self.setHeader("Content-Type", "text/event-stream");
        try self.setHeader("Cache-Control", "no-cache");
    }
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();
    if (event) |ev| {
        if (ev.len > 0) {
            try out.writer.print("event: {s}\n", .{ev});
        }
    }
    try out.writer.print("data: {s}\n\n", .{payload});
    try self.response.appendBody(out.written());
    try self.setStatus(.ok);
}

fn hasResponseHeader(self: *Self, key: []const u8) bool {
    for (self.response.getHeaders()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, key)) return true;
    }
    return false;
}

/// Record an error on the context for downstream/post-processing middleware (Gin's `c.Error`).
pub fn pushError(self: *Self, err: anyerror) anyerror!void {
    if (self.errors == null) {
        self.errors = .empty;
    }
    try self.errors.?.append(self.allocator, err);
}

/// Return all errors recorded on this context (Gin's `c.Errors`).
pub fn getErrors(self: *const Self) []const anyerror {
    if (self.errors) |errs| return errs.items;
    return &.{};
}

/// Return the best-effort client IP address (Gin's `c.ClientIP()`).
/// Checks `X-Forwarded-For` (first IP in list), then `X-Real-IP`.
pub fn clientIP(self: *Self) []const u8 {
    if (self.getHeader("X-Forwarded-For")) |xff| {
        const first = if (std.mem.indexOfScalar(u8, xff, ',')) |idx| xff[0..idx] else xff;
        const trimmed = std.mem.trim(u8, first, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    if (self.getHeader("X-Real-IP")) |xri| {
        const trimmed = std.mem.trim(u8, xri, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

/// Content negotiation helper (Gin's `c.Negotiate` / `Accept` matching).
/// Returns the first MIME type in `offers` accepted by the request's `Accept` header.
pub fn accepts(self: *Self, offers: []const []const u8) ?[]const u8 {
    if (offers.len == 0) return null;
    const accept_hdr = self.getHeader("Accept") orelse return offers[0];
    var parts = std.mem.splitScalar(u8, accept_hdr, ',');
    while (parts.next()) |raw_part| {
        const part = if (std.mem.indexOfScalar(u8, raw_part, ';')) |semi| raw_part[0..semi] else raw_part;
        const mime = std.mem.trim(u8, part, " \t");
        if (mime.len == 0) continue;
        if (std.mem.eql(u8, mime, "*/*")) return offers[0];
        for (offers) |offer| {
            if (std.ascii.eqlIgnoreCase(mime, offer)) return offer;
            if (std.mem.endsWith(u8, mime, "/*")) {
                const prefix = mime[0 .. mime.len - 1];
                if (std.ascii.startsWithIgnoreCase(offer, prefix)) return offer;
            }
        }
    }
    return null;
}

/// Bind URL query parameters into a Zig struct `T` (Gin's `c.ShouldBindQuery`).
pub fn bindQuery(self: *Self, comptime T: type) anyerror!T {
    const Lookup = struct {
        ctx: *Self,
        fn get(l: @This(), name: []const u8) ?[]const u8 {
            return l.ctx.getQuery(name);
        }
    };
    return bindStruct(T, Lookup{ .ctx = self }, Lookup.get);
}

/// Bind URI path parameters (`:id`, etc.) into a Zig struct `T` (Gin's `c.ShouldBindUri`).
pub fn bindUri(self: *Self, comptime T: type) anyerror!T {
    const Lookup = struct {
        ctx: *Self,
        fn get(l: @This(), name: []const u8) ?[]const u8 {
            if (l.ctx.getParam(name)) |p| return p.value;
            return null;
        }
    };
    return bindStruct(T, Lookup{ .ctx = self }, Lookup.get);
}

/// Bind `application/x-www-form-urlencoded` body fields into a Zig struct `T` (Gin's `c.ShouldBind`).
pub fn bindForm(self: *Self, comptime T: type) anyerror!T {
    var form = (try self.getPostFormMap()) orelse return error.InvalidForm;
    defer form.deinit();
    const Lookup = struct {
        map: *const std.StringHashMap([]const u8),
        fn get(l: @This(), name: []const u8) ?[]const u8 {
            return l.map.get(name);
        }
    };
    return bindStruct(T, Lookup{ .map = &form }, Lookup.get);
}

/// Bind HTTP request headers into a Zig struct `T` (Gin's `c.ShouldBindHeader`).
pub fn bindHeader(self: *Self, comptime T: type) anyerror!T {
    const Lookup = struct {
        ctx: *Self,
        fn get(l: @This(), name: []const u8) ?[]const u8 {
            return l.ctx.getHeader(name);
        }
    };
    return bindStruct(T, Lookup{ .ctx = self }, Lookup.get);
}

/// Automatically bind request data into `T` based on method & `Content-Type` (Gin's `c.ShouldBind`).
/// Always call `defer bound.deinit();`.
pub fn bind(self: *Self, comptime T: type) anyerror!Bound(T) {
    if (self.contentType()) |ct| {
        if (std.mem.indexOf(u8, ct, "application/json") != null) {
            const parsed = try self.bindJson(T);
            return .{ .value = parsed.value, .parsed = parsed };
        }
        if (std.mem.indexOf(u8, ct, "application/x-www-form-urlencoded") != null) {
            return .{ .value = try self.bindForm(T) };
        }
    }
    return .{ .value = try self.bindQuery(T) };
}

/// Parse a `multipart/form-data` request body zero-copy (Gin's `c.MultipartForm`).
/// Caller owns the returned `MultipartForm` and must `defer form.deinit()`.
pub fn multipartForm(self: *Self) anyerror!MultipartForm {
    const boundary = extractMultipartBoundary(self.contentType() orelse return error.InvalidContentType) orelse return error.InvalidContentType;
    const body = self.requestBody();

    var form = MultipartForm{ .allocator = self.allocator };
    errdefer form.deinit();

    var delim_buf: [128]u8 = undefined;
    const delim = std.fmt.bufPrint(&delim_buf, "--{s}", .{boundary}) catch return error.BoundaryTooLong;

    var parts = std.mem.splitSequence(u8, body, delim);
    _ = parts.next(); // preamble before first boundary
    while (parts.next()) |raw_part| {
        if (std.mem.startsWith(u8, raw_part, "--")) break; // closing `--boundary--`
        const part = if (std.mem.startsWith(u8, raw_part, "\r\n")) raw_part[2..] else raw_part;
        const header_end = std.mem.indexOf(u8, part, "\r\n\r\n") orelse continue;
        const part_headers = part[0..header_end];
        var part_body = part[header_end + 4 ..];
        if (std.mem.endsWith(u8, part_body, "\r\n")) {
            part_body = part_body[0 .. part_body.len - 2];
        }

        const disp = findPartHeader(part_headers, "content-disposition") orelse continue;
        const field_name = extractDispositionParam(disp, "name") orelse continue;
        if (extractDispositionParam(disp, "filename")) |filename| {
            const part_ct = findPartHeader(part_headers, "content-type") orelse "application/octet-stream";
            try form.files.put(self.allocator, field_name, .{
                .name = field_name,
                .filename = filename,
                .content_type = part_ct,
                .content = part_body,
            });
        } else {
            try form.values.put(self.allocator, field_name, part_body);
        }
    }

    return form;
}

/// Zero-copy lookup of a single uploaded file from `multipart/form-data` (Gin's `c.FormFile`).
pub fn formFile(self: *Self, name: []const u8) anyerror!?FormFile {
    const boundary = extractMultipartBoundary(self.contentType() orelse return error.InvalidContentType) orelse return error.InvalidContentType;
    const body = self.requestBody();

    var delim_buf: [128]u8 = undefined;
    const delim = std.fmt.bufPrint(&delim_buf, "--{s}", .{boundary}) catch return error.BoundaryTooLong;

    var parts = std.mem.splitSequence(u8, body, delim);
    _ = parts.next();
    while (parts.next()) |raw_part| {
        if (std.mem.startsWith(u8, raw_part, "--")) break;
        const part = if (std.mem.startsWith(u8, raw_part, "\r\n")) raw_part[2..] else raw_part;
        const header_end = std.mem.indexOf(u8, part, "\r\n\r\n") orelse continue;
        const part_headers = part[0..header_end];
        var part_body = part[header_end + 4 ..];
        if (std.mem.endsWith(u8, part_body, "\r\n")) {
            part_body = part_body[0 .. part_body.len - 2];
        }

        const disp = findPartHeader(part_headers, "content-disposition") orelse continue;
        const field_name = extractDispositionParam(disp, "name") orelse continue;
        if (!std.mem.eql(u8, field_name, name)) continue;
        const filename = extractDispositionParam(disp, "filename") orelse continue;
        const part_ct = findPartHeader(part_headers, "content-type") orelse "application/octet-stream";
        return .{
            .name = field_name,
            .filename = filename,
            .content_type = part_ct,
            .content = part_body,
        };
    }
    return null;
}

/// Infer MIME `Content-Type` from file extension.
pub fn mimeTypeForPath(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "text/html; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".ico")) return "image/x-icon";
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain; charset=utf-8";
    if (std.ascii.eqlIgnoreCase(ext, ".xml")) return "application/xml";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn bindStruct(comptime T: type, lookup_ctx: anytype, comptime lookup_fn: anytype) anyerror!T {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("bindStruct requires a struct type");
    const s = info.@"struct";

    var result: T = undefined;
    inline for (s.field_names, s.field_types, s.field_attrs) |fname, FType, fattrs| {
        if (lookup_fn(lookup_ctx, fname)) |raw| {
            @field(result, fname) = try parseFieldValue(FType, raw);
        } else if (fattrs.defaultValue(FType)) |def| {
            @field(result, fname) = def;
        } else if (@typeInfo(FType) == .optional) {
            @field(result, fname) = null;
        } else {
            return error.MissingField;
        }
    }
    return result;
}

fn parseFieldValue(comptime F: type, raw: []const u8) anyerror!F {
    if (F == []const u8) return raw;
    switch (@typeInfo(F)) {
        .optional => |opt| return try parseFieldValue(opt.child, raw),
        .int => return try std.fmt.parseInt(F, raw, 10),
        .float => return try std.fmt.parseFloat(F, raw),
        .bool => {
            if (std.ascii.eqlIgnoreCase(raw, "true") or std.mem.eql(u8, raw, "1") or std.ascii.eqlIgnoreCase(raw, "yes") or std.ascii.eqlIgnoreCase(raw, "on")) return true;
            if (std.ascii.eqlIgnoreCase(raw, "false") or std.mem.eql(u8, raw, "0") or std.ascii.eqlIgnoreCase(raw, "no") or std.ascii.eqlIgnoreCase(raw, "off")) return false;
            return error.InvalidBool;
        },
        else => @compileError("Unsupported field type for binding: " ++ @typeName(F)),
    }
}

fn extractMultipartBoundary(ct: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, ct, "multipart/form-data") == null) return null;
    const key = "boundary=";
    const idx = std.mem.indexOf(u8, ct, key) orelse return null;
    var rest = std.mem.trim(u8, ct[idx + key.len ..], " \t");
    if (std.mem.indexOfScalar(u8, rest, ';')) |semi| {
        rest = rest[0..semi];
    }
    if (rest.len >= 2 and rest[0] == '"' and rest[rest.len - 1] == '"') {
        rest = rest[1 .. rest.len - 1];
    }
    return if (rest.len > 0) rest else null;
}

fn findPartHeader(headers: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, key)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn extractDispositionParam(disp: []const u8, param_name: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, disp, ';');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
        const k = std.mem.trim(u8, part[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(k, param_name)) continue;
        var v = std.mem.trim(u8, part[eq + 1 ..], " \t");
        if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') {
            v = v[1 .. v.len - 1];
        }
        return v;
    }
    return null;
}

pub fn setStatus(self: *Self, status_code: std.http.Status) !void {
    self.response.setStatus(status_code);
}

pub fn status(self: *Self, status_code: std.http.Status) !void {
    self.response.setStatus(status_code);
}
pub fn setHeader(self: *Self, key: []const u8, value: []const u8) anyerror!void {
    try self.response.setHeader(key, value);
}

pub fn setBody(self: *Self, body: []const u8) !void {
    try self.response.setBody(body);
}

pub fn getHeaders(self: *Self) []std.http.Header {
    return self.response.header.items;
}

/// Run the next middleware or handler in the chain.
/// This increments the index and recursively calls the handler
pub fn next(self: *Context) anyerror!void {
    if (self.aborted) return;
    self.index += 1;

    if (self.index >= self.handlers.items.len) return;
    const handler = self.handlers.items[self.index];
    try handler(self);
    // After handler returns, if it called next(), the chain continues
    // If it didn't call next(), we're done with this handler
}

pub fn redirect(self: *Self, http_status: std.http.Status, url: []const u8) anyerror!void {
    try self.response.setHeader("Location", url);

    try self.send("", .{
        .status = http_status,
        .reason = http_status.phrase(),
        .extra_headers = self.response.getHeaders(),
        .keep_alive = self.response.isKeepAlive(),
    });
}

pub const queryError = error{
    Empty,
    NotFound,
    InvalidValue,
    MultipleValues,
    AccessDenied,
};

/// Get the query value by name.
/// query values is an array of strings.
/// e.g /post?name=foo => queryString("name") => "foo"
/// e.g /post?name=foo&name=bar => queryString("name") => queryError.MultipleValues
/// e.g /post?name=foo&name=bar => queryString("any") => queryError.Empty
pub fn queryString(self: *Self, name: []const u8) anyerror![]const u8 {
    const values = try self.queryValues(name);
    if (values.items.len > 1) {
        return queryError.MultipleValues;
    }
    return values.items[0];
}

/// Get the query value by name.
/// e.g /post?name=foo => queryValues("name") => ["foo"]
/// e.g /post?name=foo&name=bar => queryValues("name") => ["foo", "bar"]
/// e.g /post?name=foo&name=bar => queryValues("any") => queryError.Empty
pub fn queryValues(self: *Self, name: []const u8) anyerror!std.ArrayList([]const u8) {
    const query_map = self.getQueryMap() orelse return queryError.InvalidValue;
    const values: std.ArrayList([]const u8) = query_map.get(name) orelse return queryError.NotFound;

    if (values.items.len == 0) {
        return queryError.Empty;
    }

    return values;
}

/// e.g /query?ids[a]=1234&ids[b]=hello&ids[b]=world
/// queryMap("ids") => {"a": ["1234"], "b": ["hello", "world"]}
pub fn queryMap(self: *Self, map_key: []const u8) ?std.StringHashMap(std.ArrayList([]const u8)) {
    var qm: std.StringHashMap(std.ArrayList([]const u8)) = self.getQueryMap() orelse return null;
    // defer qm.deinit();

    var qit = qm.iterator();
    var inner_map: std.StringHashMap(std.ArrayList([]const u8)) = std.StringHashMap(std.ArrayList([]const u8)).init(self.allocator);

    // defer inner_map.deinit();

    while (qit.next()) |kv| {
        const key = kv.key_ptr.*;
        const trimmed_key = std.mem.trim(u8, key, "");
        var splited_key = std.mem.splitSequence(u8, trimmed_key, "[");
        if (splited_key.index == null) continue;
        const key_name = splited_key.first();

        if (!std.mem.eql(u8, key_name, map_key)) continue;

        const key_rest = splited_key.next();
        if (key_rest == null) continue;
        var inner_key = std.mem.splitSequence(u8, key_rest.?, "]");
        if (inner_key.index == null) continue;
        inner_map.put(inner_key.first(), kv.value_ptr.*) catch continue;
    }
    if (inner_map.capacity() == 0) {
        return null;
    }
    return inner_map;
}

/// Get the query values as a map.
/// e.g /post?name=foo&name=bar => getQueryMap() => {"name": ["foo", "bar"]}
pub fn getQueryMap(self: *Self) ?std.StringHashMap(std.ArrayList([]const u8)) {
    if (self.query_map != null) {
        return self.query_map;
    }
    var url = URL.init(.{ .allocator = self.allocator });
    _ = url.parseUrl(self.request.target) catch return null;

    self.query_map = url.values;
    return self.query_map;
}

pub fn queryArray(self: *Self, name: []const u8) anyerror![][]const u8 {
    const query_map = self.getQueryMap() orelse return queryError.InvalidValue;
    const values: std.ArrayList([]const u8) = query_map.get(name) orelse return queryError.NotFound;
    if (values.items.len == 0) {
        return error.Empty;
    }
    return values.items;
}

/// Get the post form values as a map.
pub fn getPostFormMap(self: *Self) !?std.StringHashMap([]const u8) {
    const content_type = self.request.getContentType() orelse return null;
    const content_length = self.request.head.content_length orelse return null;

    _ = std.mem.indexOf(u8, content_type, "application/x-www-form-urlencoded") orelse return null;

    const body_buffer: []const u8 = if (self.request.body.len > 0) blk: {
        if (self.request.body.len < content_length) return null;
        break :blk self.request.body[0..content_length];
    } else blk: {
        if (self.recv_buf.len < content_length) return null;
        break :blk self.recv_buf[0..content_length];
    };

    var form = std.StringHashMap([]const u8).init(self.allocator);
    var form_data = std.mem.splitSequence(u8, body_buffer, "&");
    while (form_data.next()) |data| {
        var kv = std.mem.splitSequence(u8, data, "=");
        if (kv.buffer.len <= 2) continue;
        const key = kv.first();
        const value = kv.next() orelse continue;
        form.put(key, value) catch continue;
    }
    return form;
}

/// Gin-style single POST form field lookup (`c.PostForm`).
pub fn postForm(self: *Self, key: []const u8) !?[]const u8 {
    var form = try self.getPostFormMap() orelse return null;
    defer form.deinit();
    return form.get(key);
}

/// Gin-style single POST form field lookup with default (`c.DefaultPostForm`).
pub fn defaultPostForm(self: *Self, key: []const u8, default_value: []const u8) ![]const u8 {
    return (try self.postForm(key)) orelse default_value;
}

/// Get the post form values as a map.
/// e.g name[first]=foo&name[last]=bar
/// postFormMap("name") => {"first": ["foo"], "last": ["bar"]}
pub fn postFormMap(self: *Self, map_key: []const u8) !?std.StringHashMap([]const u8) {
    var qm: std.StringHashMap([]const u8) = try self.getPostFormMap() orelse return null;
    defer qm.deinit();
    var qit = qm.iterator();
    var inner_map: std.StringHashMap([]const u8) = std.StringHashMap([]const u8).init(self.allocator);

    while (qit.next()) |kv| {
        const trimmed_key = std.mem.trim(u8, std.Uri.percentDecodeInPlace(@constCast(kv.key_ptr.*)), "");
        var splited_key = std.mem.splitSequence(u8, trimmed_key, "[");
        if (splited_key.index == null) continue;
        const key_name = splited_key.first();
        if (!std.mem.eql(u8, key_name, map_key)) continue;

        const key_rest = splited_key.next();
        if (key_rest == null) continue;
        var inner_key = std.mem.splitSequence(u8, key_rest.?, "]");
        if (inner_key.index == null) continue;

        inner_map.put(inner_key.first(), std.Uri.percentDecodeInPlace(@constCast(kv.value_ptr.*))) catch continue;
    }
    if (inner_map.capacity() == 0) {
        return null;
    }
    return inner_map;
}

pub fn handlersProcess(self: *Self) anyerror!void {
    if (self.handlers.items.len == 0) return;

    // Reset index and abort flag to start from the beginning
    self.index = 0;
    self.aborted = false;

    // Process handlers sequentially
    // Each handler can call next() to proceed to the next handler
    // The first handler is called here, and it can call next() to continue the chain
    if (self.handlers.items.len > 0) {
        const handler = self.handlers.items[0];
        try handler(self);
    }
    // After the chain completes, all handlers have been executed
}

// pub fn routeHanlde(self: *Self, route: *Route) anyerror!void {
//     try self.handlers.appendSlice(route.handlers.items);
//     try self.handle();
// }

pub fn handle(self: *Self) anyerror!void {
    try self.handlersProcess();
    // Send the response after all handlers are executed.
    try self.doRequest();
}

pub fn doRequest(self: *Self) anyerror!void {
    // TODO: handle the case where the request is not fully received.
    // if (self.request.req.head_end == 0) return;
    const body = self.response.body orelse "";
    const keep_alive = self.request.head.keep_alive and self.response.isKeepAlive();
    if (keep_alive) {
        try self.setHeader("Connection", "keep-alive");
    } else {
        try self.setHeader("Connection", "close");
    }
    try self.send(body, .{
        .status = self.response.status,
        .extra_headers = self.response.getHeaders(),
        .keep_alive = keep_alive,
    });
}

pub fn getBody(self: *Self) []const u8 {
    return self.response.body orelse "";
}

pub fn getMethod(self: *Self) std.http.Method {
    return self.request.method;
}

/// `.{}` is an empty tuple, which `std.json.Stringify` emits as `[]`.
/// `json()` callers mean an empty object, so treat that case as `{}`.
fn writeJson(stringify: *Stringify, value: anytype) !void {
    const info = @typeInfo(@TypeOf(value));
    if (info == .@"struct" and info.@"struct".is_tuple and info.@"struct".field_names.len == 0) {
        try stringify.beginObject();
        try stringify.endObject();
        return;
    }
    try stringify.write(value);
}

/// True when `path` names a file rather than a directory or the filesystem root.
/// Zig 0.17's `std.fs.path.basename` returns the last component even when the
/// path ends with a separator, so a trailing `/` has to be checked separately.
fn isFilePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isSep(path[path.len - 1])) return false;
    return std.fs.path.basename(path).len != 0;
}
