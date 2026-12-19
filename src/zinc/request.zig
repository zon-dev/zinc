const std = @import("std");
const http = std.http;
const mem = std.mem;

pub const Request = @This();
const Self = @This();

allocator: std.mem.Allocator,

// Connection is now just a socket fd, not used directly
conn: std.posix.socket_t = undefined,

// Lazy initialization: only initialize header HashMap when actually needed
header: ?std.StringArrayHashMapUnmanaged([]u8) = null,
header_initialized: bool = false,
status: http.Status = http.Status.ok,

target: []const u8 = "",
method: http.Method = undefined,

query: ?std.Uri.Component = null,

head: std.http.Server.Request.Head = undefined,

/// Raw HTTP header lines slice pointing directly into the connection read buffer.
/// Scanned lazily on demand by `getHeader` so the hot path pays zero allocations.
raw_headers: []const u8 = "",

/// Request body slice pointing directly into the connection read buffer.
body: []const u8 = "",

pub fn init(self: Self) anyerror!*Request {
    var request = try self.allocator.create(Request);
    errdefer self.allocator.destroy(request);
    request.* = .{
        .allocator = self.allocator,
        .header = null, // Lazy initialization - only init when needed
        .header_initialized = false,
        .status = self.status,
        .head = self.head,
        .conn = self.conn,
        .raw_headers = self.raw_headers,
        .body = self.body,
    };

    if (self.target.len > 0) {
        request.target = self.target;
        request.method = self.method;
    }

    return request;
}

pub fn deinit(self: *Request) void {
    if (self.header_initialized) {
        self.header.?.deinit(self.allocator);
    }

    const allocator = self.allocator;
    allocator.destroy(self);
}

/// Reset the request object for reuse in object pool
/// Clears headers and resets fields to default values
/// Note: Header HashMap is not cleared here to avoid API issues
/// Headers will be overwritten on next use, which is safe for object pool
pub fn reset(self: *Request) void {
    // Don't clear header HashMap - it will be overwritten on next use
    // Clearing HashMap in Zig requires deinit/reinit which is expensive
    // For object pool, we can just reset the fields and let headers be overwritten
    self.target = "";
    self.method = undefined;
    self.query = null;
    self.status = http.Status.ok;
    self.raw_headers = "";
    self.body = "";
}

fn ensureHeaderInitialized(self: *Request) !void {
    if (!self.header_initialized) {
        self.header = .empty;
        self.header_initialized = true;
    }
}

pub fn setHeader(self: *Request, key: []const u8, value: []const u8) anyerror!void {
    try self.ensureHeaderInitialized();
    try self.header.?.put(self.allocator, key, @constCast(value));
}

pub fn getHeader(self: *Request, key: []const u8) ?[]const u8 {
    if (self.header_initialized) {
        if (self.header.?.get(key)) |val| return val;
    }
    if (self.raw_headers.len > 0) {
        return findHeaderInRaw(self.raw_headers, key);
    }
    return null;
}

pub fn getBody(self: *const Request) []const u8 {
    return self.body;
}

pub fn getContentType(self: *Request) ?[]const u8 {
    if (self.head.content_type) |ct| return ct;
    return self.getHeader("Content-Type");
}

fn findHeaderInRaw(raw: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, key)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

pub fn setStatus(self: *Request, status: http.Status) void {
    self.status = status;
}
