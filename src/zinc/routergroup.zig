const std = @import("std");

const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

const zinc = @import("../zinc.zig");

const Context = zinc.Context;
const Request = zinc.Request;
const Response = zinc.Response;
const Route = zinc.Route;
const HandlerFn = zinc.HandlerFn;
const Router = zinc.Router;

pub const RouterGroup = @This();
const Self = @This();

const RouteTree = zinc.RouteTree;

allocator: Allocator,
router: *Router,

prefix: []const u8,

root: bool = false,

middlewares: std.array_list.Managed(HandlerFn),

fn relativePath(self: *RouterGroup, path: []const u8) anyerror![]const u8 {
    // Use arena allocator to avoid memory leaks
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    const result = try arena.allocator().alloc(u8, self.prefix.len + path.len);
    @memcpy(result[0..self.prefix.len], self.prefix);
    @memcpy(result[self.prefix.len..], path);

    // Copy to main allocator to return
    const owned = try self.allocator.dupe(u8, result);
    return owned;
}

/// Create a new nested RouterGroup that inherits this group's prefix and middlewares.
pub fn group(self: *Self, prefix: []const u8) anyerror!*RouterGroup {
    const group_path = try self.relativePath(prefix);
    defer self.allocator.free(group_path);
    const child = try self.router.group(group_path);
    errdefer child.deinit();
    if (self.middlewares.items.len > 0) {
        try child.middlewares.appendSlice(self.middlewares.items);
    }
    return child;
}

pub fn deinit(self: *Self) void {
    // Free the copied prefix and group-scoped middleware list
    self.middlewares.deinit();
    self.allocator.free(self.prefix);

    self.router = undefined;
    const allocator = self.allocator;
    allocator.destroy(self);
}

/// Add a route under this group with group-scoped middlewares applied.
pub fn add(self: *RouterGroup, method: std.http.Method, target: []const u8, handler: HandlerFn) anyerror!void {
    const path = try self.relativePath(target);
    defer self.allocator.free(path);
    try self.router.addWithMiddlewares(method, path, self.middlewares.items, handler);
}

/// Register a route with an inline handler chain under this group.
pub fn handle(self: *RouterGroup, method: std.http.Method, target: []const u8, handlers: []const HandlerFn) anyerror!void {
    if (handlers.len == 0) return Route.RouteError.HandlersEmpty;
    const path = try self.relativePath(target);
    defer self.allocator.free(path);

    var combined = std.array_list.Managed(HandlerFn).init(self.allocator);
    defer combined.deinit();
    try combined.appendSlice(self.middlewares.items);
    if (handlers.len > 1) {
        try combined.appendSlice(handlers[0 .. handlers.len - 1]);
    }
    try self.router.addWithMiddlewares(method, path, combined.items, handlers[handlers.len - 1]);
}

pub fn getWith(self: *RouterGroup, target: []const u8, handlers: []const HandlerFn) anyerror!void {
    try self.handle(.GET, target, handlers);
}
pub fn postWith(self: *RouterGroup, target: []const u8, handlers: []const HandlerFn) anyerror!void {
    try self.handle(.POST, target, handlers);
}
pub fn putWith(self: *RouterGroup, target: []const u8, handlers: []const HandlerFn) anyerror!void {
    try self.handle(.PUT, target, handlers);
}
pub fn deleteWith(self: *RouterGroup, target: []const u8, handlers: []const HandlerFn) anyerror!void {
    try self.handle(.DELETE, target, handlers);
}
pub fn patchWith(self: *RouterGroup, target: []const u8, handlers: []const HandlerFn) anyerror!void {
    try self.handle(.PATCH, target, handlers);
}

/// Add a route with all HTTP methods.
pub fn any(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    const methods = &[_]std.http.Method{ .GET, .POST, .PUT, .DELETE, .OPTIONS, .HEAD, .PATCH, .CONNECT, .TRACE };
    const path = try self.relativePath(target);
    defer self.allocator.free(path);
    for (methods) |method| {
        try self.router.addWithMiddlewares(method, path, self.middlewares.items, handler);
    }
}

/// Add a route with any method.
pub fn addAny(self: *RouterGroup, methods: []const std.http.Method, target: []const u8, handler: HandlerFn) anyerror!void {
    const path = try self.relativePath(target);
    defer self.allocator.free(path);
    for (methods) |method| {
        try self.router.addWithMiddlewares(method, path, self.middlewares.items, handler);
    }
}

/// Add a route with the GET method.
pub fn get(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.GET, target, handler);
}

/// Add a route with the POST method.
pub fn post(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.POST, target, handler);
}

/// Add a route with the PUT method.
pub fn put(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.PUT, target, handler);
}

/// Add a route with DELETE method.
pub fn delete(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.DELETE, target, handler);
}

/// Add a route with the PATCH method.
pub fn patch(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.PATCH, target, handler);
}

/// Add a route with the OPTIONS method.
pub fn options(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.OPTIONS, target, handler);
}

/// Add a route for the HEAD method.
pub fn head(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.HEAD, target, handler);
}

/// Add a route for the CONNECT method.
pub fn connect(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.CONNECT, target, handler);
}

/// Add a route for the TRACE method.
pub fn trace(self: *RouterGroup, target: []const u8, handler: HandlerFn) anyerror!void {
    try self.add(.TRACE, target, handler);
}

/// Add scoped middleware to this RouterGroup (applies to routes registered on
/// this group and any nested child groups, without affecting other routes).
pub fn use(self: *RouterGroup, handlers: []const HandlerFn) anyerror!void {
    try self.middlewares.appendSlice(handlers);
}

/// Serve a static file under this group's prefix.
pub fn staticFile(self: *RouterGroup, url: []const u8, filepath: []const u8) anyerror!void {
    const path = try self.relativePath(url);
    defer self.allocator.free(path);
    try self.router.staticFile(path, filepath);
}

/// Serve a static directory under this group's prefix.
pub fn staticDir(self: *RouterGroup, url: []const u8, dirpath: []const u8) anyerror!void {
    const path = try self.relativePath(url);
    defer self.allocator.free(path);
    try self.router.staticDir(path, dirpath);
}

/// Return routes.
pub fn getRoutes(self: *RouterGroup) std.array_list.Managed(*Route) {
    return self.router.getRoutes();
}

pub fn getRootTree(self: *Self) *RouteTree {
    return self.router.route_tree.getRoot().?;
}
