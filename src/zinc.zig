pub const Context = @import("zinc/context.zig");
pub const Cookie = Context.Cookie;
pub const ContextValue = Context.ContextValue;
pub const FormFile = Context.FormFile;
pub const MultipartForm = Context.MultipartForm;
pub const Bound = Context.Bound;
pub const Config = @import("zinc/config.zig");
pub const Catchers = @import("zinc/catchers.zig");
pub const Engine = @import("zinc/engine.zig");
pub const Param = @import("zinc/param.zig");
pub const Request = @import("zinc/request.zig");
pub const Response = @import("zinc/response.zig");
pub const Route = @import("zinc/route.zig");
pub const Router = @import("zinc/router.zig");
pub const Headers = @import("zinc/headers.zig");
pub const HandlerFn = @import("zinc/handler.zig").HandlerFn;
pub const Middleware = @import("zinc/middleware.zig");
pub const BasicAuthAccount = Middleware.BasicAuthAccount;
pub const CorsConfig = Middleware.CorsConfig;
pub const RouterGroup = @import("zinc/routergroup.zig");
pub const RouteTree = @import("zinc/routetree.zig").RouteTree;

/// The `IO` module provides utilities for working with files and directories.
// pub const IO = @import("zinc/io.zig");
pub const AIO = @import("aio");

// Create a new engine with the given config.
pub fn init(conf: Config.Engine) anyerror!*Engine {
    return Engine.init(conf);
}

// Create a new engine with default config.
pub fn default() anyerror!*Engine {
    return Engine.default();
}
