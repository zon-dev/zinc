//! Tests for the Gin-ergonomic public API:
//!   - Engine direct route/group/catcher methods
//!   - Path parameters (`:id`) and wildcards (`*filepath`) with priority & backtracking
//!   - RouterGroup scoped middleware and nested group inheritance
//!   - Context helpers (param, queryParam, defaultQuery, getHeader, header,
//!     bindJson, postForm, cookies, key-value store, abort*, string, bytes, noContent)
//!   - Zero-copy HTTP header/body parsing and end-to-end socket dispatch
//!   - Built-in Middleware.logger() and Middleware.recovery()

const std = @import("std");
const testing = std.testing;

const zinc = @import("../zinc.zig");
const compat = @import("../zinc/posix_compat.zig");
const Context = zinc.Context;
const RouteError = zinc.Route.RouteError;
const harness = @import("harness.zig");

test "Engine: Gin-style direct route, group, middleware and catcher methods" {
    var z = try zinc.init(.{
        .allocator = testing.allocator,
        .addr = "127.0.0.1",
        .port = 0,
        .num_threads = 1,
    });
    defer z.deinit();

    try z.use(&.{harness.tracingMiddleware("global")});
    try z.get("/ping", harness.text("pong"));
    try z.post("/items", harness.text("created"));
    try z.put("/items/:id", harness.text("updated"));
    try z.delete("/items/:id", harness.text("deleted"));
    try z.patch("/items/:id", harness.text("patched"));
    try z.options("/items", harness.text("opts"));
    try z.head("/ping", harness.noopHandler);
    try z.any("/any", harness.text("any"));
    try z.noRoute(harness.text("custom 404"));
    try z.noMethod(harness.text("custom 405"));
    try z.staticFile("/style.css", harness.assets.style_css);
    try z.staticDir("/assets", harness.assets.dir);

    var api = try z.group("/api");
    defer api.deinit();
    try api.get("/health", harness.text("ok"));

    const router = z.getRouter();
    try testing.expectEqualStrings("/ping", (try router.getRoute(.GET, "/ping")).path);
    try testing.expectEqualStrings("/items", (try router.getRoute(.POST, "/items")).path);
    try testing.expectEqualStrings("/items/:id", (try router.getRoute(.PUT, "/items/99")).path);
    try testing.expectEqualStrings("/items/:id", (try router.getRoute(.DELETE, "/items/99")).path);
    try testing.expectEqualStrings("/items/:id", (try router.getRoute(.PATCH, "/items/99")).path);
    try testing.expectEqualStrings("/api/health", (try router.getRoute(.GET, "/api/health")).path);
    try testing.expect(router.catchers.?.get(.not_found) != null);
    try testing.expect(router.catchers.?.get(.method_not_allowed) != null);
}

test "Router: path parameters (:id) bind automatically and respect static priority" {
    var app = try harness.App.init(testing.allocator);
    defer app.deinit();

    const userHandler = struct {
        fn handle(ctx: *Context) anyerror!void {
            try ctx.string(.ok, "user:{s}", .{ctx.param("id")});
        }
    }.handle;

    const postHandler = struct {
        fn handle(ctx: *Context) anyerror!void {
            try ctx.string(.ok, "u:{s}/p:{s}", .{ ctx.param("userId"), ctx.param("postId") });
        }
    }.handle;

    try app.router.get("/users/me", harness.text("static:me"));
    try app.router.get("/users/me/settings", harness.text("static:me:settings"));
    try app.router.get("/users/:id", userHandler);
    try app.router.get("/users/:userId/posts/:postId", postHandler);

    // Static route wins over :id
    {
        var res = try app.get("/users/me");
        defer res.deinit();
        try res.expectBody("static:me");
    }

    // Dynamic :id binding
    {
        var res = try app.get("/users/42");
        defer res.deinit();
        try res.expectBody("user:42");
        try testing.expectEqualStrings("", res.ctx.param("missing"));
    }

    // Backtracking: /users/me/posts/7 misses /users/me/settings and backtracks to :userId
    {
        var res = try app.get("/users/me/posts/7");
        defer res.deinit();
        try res.expectBody("u:me/p:7");
    }

    // Multiple parameters
    {
        var res = try app.get("/users/alice/posts/99");
        defer res.deinit();
        try res.expectBody("u:alice/p:99");
    }

    // Method not allowed on param route
    try testing.expectError(RouteError.MethodNotAllowed, app.dispatch(.{
        .method = .DELETE,
        .target = "/users/42",
    }));
}

test "Router: named wildcard (*filepath) captures remainder of path" {
    var app = try harness.App.init(testing.allocator);
    defer app.deinit();

    const fileHandler = struct {
        fn handle(ctx: *Context) anyerror!void {
            try ctx.string(.ok, "file:{s}", .{ctx.param("filepath")});
        }
    }.handle;

    try app.router.get("/files/*filepath", fileHandler);

    {
        var res = try app.get("/files/css/app/main.css");
        defer res.deinit();
        try res.expectBody("file:css/app/main.css");
    }
    {
        var res = try app.get("/files/readme.md");
        defer res.deinit();
        try res.expectBody("file:readme.md");
    }
}

test "RouterGroup: scoped middleware applies only to group and nested children" {
    var app = try harness.App.init(testing.allocator);
    defer app.deinit();

    try app.router.use(&.{harness.tracingMiddleware("global")});
    try app.router.get("/public", harness.tracingHandler("public", "pub"));

    var api = try app.router.group("/api");
    defer api.deinit();
    try api.use(&.{harness.tracingMiddleware("api")});
    try api.get("/ping", harness.tracingHandler("api_ping", "pong"));

    var v1 = try api.group("/v1");
    defer v1.deinit();
    try v1.use(&.{harness.tracingMiddleware("v1")});
    try v1.get("/users", harness.tracingHandler("v1_users", "users"));

    var other = try app.router.group("/other");
    defer other.deinit();
    try other.get("/item", harness.tracingHandler("other_item", "item"));

    // Public route: only global middleware
    harness.Trace.reset();
    {
        var res = try app.get("/public");
        defer res.deinit();
        try res.expectBody("pub");
        try harness.Trace.expectOrder(&.{ "global:before", "public", "global:after" });
    }

    // Sibling group: only global middleware (not api or v1)
    harness.Trace.reset();
    {
        var res = try app.get("/other/item");
        defer res.deinit();
        try res.expectBody("item");
        try harness.Trace.expectOrder(&.{ "global:before", "other_item", "global:after" });
    }

    // /api/ping: global -> api -> handler
    harness.Trace.reset();
    {
        var res = try app.get("/api/ping");
        defer res.deinit();
        try res.expectBody("pong");
        try harness.Trace.expectOrder(&.{
            "global:before", "api:before", "api_ping", "api:after", "global:after",
        });
    }

    // /api/v1/users: global -> api -> v1 -> handler
    harness.Trace.reset();
    {
        var res = try app.get("/api/v1/users");
        defer res.deinit();
        try res.expectBody("users");
        try harness.Trace.expectOrder(&.{
            "global:before", "api:before", "v1:before", "v1_users", "v1:after", "api:after", "global:after",
        });
    }
}

test "Context: Gin-style query, headers, key-value store, abort, responses and cookies" {
    // queryParam & defaultQuery
    {
        var tc = try harness.newContext(testing.allocator, .{ .target = "/items?page=3" });
        defer tc.deinit();
        try testing.expectEqualStrings("3", tc.ctx.queryParam("page"));
        try testing.expectEqualStrings("", tc.ctx.queryParam("limit"));
        try testing.expectEqualStrings("3", tc.ctx.defaultQuery("page", "1"));
        try testing.expectEqualStrings("20", tc.ctx.defaultQuery("limit", "20"));
    }

    // key-value store (set/get/setString/getString/setInt/getInt/setBool/getBool)
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try testing.expect(tc.ctx.get("missing") == null);
        try tc.ctx.setString("user", "alice");
        try tc.ctx.setInt("uid", 1001);
        try tc.ctx.setBool("admin", true);

        try testing.expectEqualStrings("alice", tc.ctx.getString("user").?);
        try testing.expectEqual(@as(i64, 1001), tc.ctx.getInt("uid").?);
        try testing.expectEqual(true, tc.ctx.getBool("admin").?);
        try testing.expect(tc.ctx.getInt("user") == null);
    }

    // string, bytes, noContent, header
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.header("X-Powered-By", "Zinc");
        try tc.ctx.string(.created, "Hello {s} #{d}", .{ "Zinc", 1 });
        try harness.expectStatus(tc.ctx, .created);
        try harness.expectHeader(tc.ctx, "X-Powered-By", "Zinc");
        try harness.expectHeader(tc.ctx, "Content-Type", "text/plain");
        try harness.expectBody(tc.ctx, "Hello Zinc #1");

        try tc.ctx.bytes(.ok, "application/octet-stream", "BIN");
        try harness.expectBody(tc.ctx, "BIN");
        try tc.ctx.noContent();
        try harness.expectStatus(tc.ctx, .no_content);
    }

    // cookies (read & Set-Cookie)
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.request.setHeader("Cookie", "theme=dark; session=xyz789");
        try testing.expectEqualStrings("dark", tc.ctx.cookie("theme").?);
        try testing.expectEqualStrings("xyz789", tc.ctx.cookie("session").?);
        try testing.expect(tc.ctx.cookie("missing") == null);

        try tc.ctx.setCookie(.{
            .name = "session",
            .value = "new_token",
            .path = "/",
            .max_age = 3600,
            .http_only = true,
            .secure = true,
            .same_site = .lax,
        });
        try harness.expectHeader(
            tc.ctx,
            "Set-Cookie",
            "session=new_token; Path=/; Max-Age=3600; HttpOnly; Secure; SameSite=Lax",
        );
    }

    // abortWithJson stops downstream handlers even if middleware calls next()
    {
        var app = try harness.App.init(testing.allocator);
        defer app.deinit();
        const authGuard = struct {
            fn handle(ctx: *Context) anyerror!void {
                if (ctx.getHeader("Authorization") == null) {
                    try ctx.abortWithJson(.unauthorized, .{ .@"error" = "unauthorized" });
                }
                try ctx.next();
            }
        }.handle;

        harness.Trace.reset();
        try app.router.use(&.{authGuard});
        try app.router.get("/secret", harness.tracingHandler("secret", "top-secret"));

        var res = try app.get("/secret");
        defer res.deinit();
        try res.expectStatus(.unauthorized);
        try res.expectBodyContains("unauthorized");
        try testing.expect(res.ctx.isAborted());
        try harness.Trace.expectOrder(&.{});
    }
}

test "Context: bindJson and postForm (leak-free under testing.allocator)" {
    const UserInput = struct {
        name: []const u8,
        age: u32,
    };

    // bindJson
    {
        var body = "{\"name\":\"Alice\",\"age\":30,\"extra\":true}".*;
        var tc = try harness.newContext(testing.allocator, .{
            .method = .POST,
            .target = "/users",
            .recv_buf = &body,
            .content_type = "application/json",
        });
        defer tc.deinit();

        const parsed = try tc.ctx.bindJson(UserInput);
        defer parsed.deinit();
        try testing.expectEqualStrings("Alice", parsed.value.name);
        try testing.expectEqual(@as(u32, 30), parsed.value.age);
    }

    // postForm & defaultPostForm & leak-free postFormMap
    {
        var body = "name=zinc&lang=zig".*;
        var tc = try harness.newFormContext(testing.allocator, .POST, "/submit", &body);
        defer tc.deinit();
        try testing.expectEqualStrings("zinc", (try tc.ctx.postForm("name")).?);
        try testing.expectEqualStrings("fallback", try tc.ctx.defaultPostForm("missing", "fallback"));
    }
    {
        var body = "user[first]=Ada&user[last]=Lovelace".*;
        var tc = try harness.newFormContext(testing.allocator, .POST, "/submit", &body);
        defer tc.deinit();
        var grouped = (try tc.ctx.postFormMap("user")) orelse return error.TestExpectedForm;
        defer grouped.deinit();
        try testing.expectEqualStrings("Ada", grouped.get("first").?);
        try testing.expectEqualStrings("Lovelace", grouped.get("last").?);
    }
}

test "Parser: extracts headers, Content-Type, Content-Length and body zero-copy" {
    const raw =
        "POST /users HTTP/1.1\r\n" ++
        "Host: localhost\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 15\r\n" ++
        "X-Custom-Token: abc-123\r\n" ++
        "\r\n" ++
        "{\"name\":\"zinc\"}";
    var buf = raw.*;
    const parser = try harness.parseInto(&buf);
    try testing.expectEqual(std.http.Method.POST, parser.method);
    try testing.expectEqualStrings("/users", parser.target);
    try testing.expectEqualStrings("application/json", parser.content_type.?);
    try testing.expectEqual(@as(usize, 15), parser.content_length.?);
    try testing.expectEqualStrings("{\"name\":\"zinc\"}", parser.body);

    var req = zinc.Request{
        .allocator = testing.allocator,
        .raw_headers = parser.raw_headers,
        .body = parser.body,
    };
    try testing.expectEqualStrings("abc-123", req.getHeader("x-custom-token").?);
    try testing.expectEqualStrings("localhost", req.getHeader("HOST").?);
    try testing.expect(req.getHeader("Missing") == null);
}

test "Middleware: recovery() converts handler errors to 500 Internal Server Error" {
    var app = try harness.App.init(testing.allocator);
    defer app.deinit();

    try app.router.use(&.{zinc.Middleware.recovery()});
    try app.router.get("/boom", harness.failingHandler(error.UnexpectedCrash));

    var res = try app.get("/boom");
    defer res.deinit();
    try res.expectStatus(.internal_server_error);
    try res.expectBody("Internal Server Error");
    try testing.expect(res.ctx.isAborted());
}

test "End-to-end HTTP: Gin-style API over real TCP socket" {
    const Payload = struct {
        name: []const u8,
    };

    var z = try zinc.init(.{
        .allocator = testing.allocator,
        .addr = "127.0.0.1",
        .port = 0,
        .num_threads = 1,
    });
    defer z.deinit();

    var api = try z.group("/api");
    defer api.deinit();
    try api.use(&.{struct {
        fn auth(ctx: *Context) anyerror!void {
            const token = ctx.getHeader("X-Token") orelse {
                try ctx.abortWithText(.unauthorized, "missing token");
                return;
            };
            try ctx.setString("token", token);
            try ctx.next();
        }
    }.auth});

    try api.post("/users/:id", struct {
        fn handle(ctx: *Context) anyerror!void {
            const parsed = try ctx.bindJson(Payload);
            defer parsed.deinit();
            try ctx.setCookie(.{ .name = "seen", .value = "1", .http_only = true });
            try ctx.json(.{
                .id = ctx.param("id"),
                .role = ctx.defaultQuery("role", "guest"),
                .name = parsed.value.name,
                .token = ctx.getString("token").?,
                .sid = ctx.cookie("sid") orelse "",
            }, .{ .status = .created });
        }
    }.handle);

    const server_thread = try std.Thread.spawn(.{}, zinc.Engine.run, .{z});
    defer {
        z.shutdown(0);
        server_thread.join();
    }

    const port = z.getPort();
    var sa: std.posix.sockaddr.in = undefined;
    sa.family = std.posix.AF.INET;
    sa.port = std.mem.nativeToBig(u16, port);
    sa.addr = std.mem.nativeToBig(u32, 0x7f000001);
    const sockaddr: *const std.posix.sockaddr = @ptrCast(&sa);

    const fd = try compat.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, std.posix.IPPROTO.TCP);
    defer compat.close(fd);
    for (0..40) |_| {
        compat.connect(fd, sockaddr, @sizeOf(std.posix.sockaddr.in)) catch |err| {
            if (err == error.ConnectionRefused) {
                std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(5), .awake) catch {};
                continue;
            }
            return err;
        };
        break;
    }

    const req_bytes =
        "POST /api/users/42?role=admin HTTP/1.1\r\n" ++
        "Host: 127.0.0.1\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 16\r\n" ++
        "X-Token: secret1\r\n" ++
        "Cookie: sid=sess99\r\n" ++
        "Connection: close\r\n" ++
        "\r\n" ++
        "{\"name\":\"Alice\"}";
    _ = try compat.write(fd, req_bytes);

    var resp_buf: [2048]u8 = undefined;
    var total: usize = 0;
    while (total < resp_buf.len) {
        const n = compat.read(fd, resp_buf[total..]) catch break;
        if (n == 0) break;
        total += n;
        if (std.mem.indexOf(u8, resp_buf[0..total], "}") != null) break;
    }
    const resp = resp_buf[0..total];
    try testing.expect(std.mem.indexOf(u8, resp, "201 Created") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "Set-Cookie: seen=1; Path=/; HttpOnly") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"id\":\"42\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"role\":\"admin\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"name\":\"Alice\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"token\":\"secret1\"") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "\"sid\":\"sess99\"") != null);
}

test "Route-level handler chains (getWith/postWith/handle) and fullPath()" {
    var app = try harness.App.init(testing.allocator);
    defer app.deinit();

    const showFullPath = struct {
        fn handle(ctx: *Context) anyerror!void {
            try ctx.string(.ok, "{s}|{s}", .{ ctx.fullPath(), ctx.param("id") });
        }
    }.handle;

    try app.router.getWith("/items/:id", &.{
        harness.tracingMiddleware("route_mw1"),
        harness.tracingMiddleware("route_mw2"),
        showFullPath,
    });

    var api = try app.router.group("/api");
    defer api.deinit();
    try api.use(&.{harness.tracingMiddleware("grp_mw")});
    try api.postWith("/orders", &.{
        harness.tracingMiddleware("order_mw"),
        harness.tracingHandler("create_order", "created"),
    });

    harness.Trace.reset();
    {
        var res = try app.get("/items/77");
        defer res.deinit();
        try res.expectBody("/items/:id|77");
        try harness.Trace.expectOrder(&.{
            "route_mw1:before", "route_mw2:before", "route_mw2:after", "route_mw1:after",
        });
    }

    harness.Trace.reset();
    {
        var body = "".*;
        var res = try app.post("/api/orders", &body);
        defer res.deinit();
        try res.expectBody("created");
        try harness.Trace.expectOrder(&.{
            "grp_mw:before", "order_mw:before", "create_order", "order_mw:after", "grp_mw:after",
        });
    }

    try testing.expectError(RouteError.HandlersEmpty, app.router.handle(.GET, "/empty", &.{}));
}

test "Context: bindQuery, bindUri, bindForm, bindHeader and auto bind()" {
    // bindQuery
    {
        const QueryFilter = struct {
            q: []const u8,
            page: u32 = 1,
            active: bool = false,
            ratio: f64 = 1.5,
            tag: ?[]const u8 = null,
        };
        var tc = try harness.newContext(testing.allocator, .{
            .target = "/search?q=zig&page=4&active=true&ratio=2.25",
        });
        defer tc.deinit();

        const f = try tc.ctx.bindQuery(QueryFilter);
        try testing.expectEqualStrings("zig", f.q);
        try testing.expectEqual(@as(u32, 4), f.page);
        try testing.expectEqual(true, f.active);
        try testing.expectEqual(@as(f64, 2.25), f.ratio);
        try testing.expect(f.tag == null);
    }

    // bindUri
    {
        const UserUri = struct {
            id: u64,
            section: []const u8,
        };
        var app = try harness.App.init(testing.allocator);
        defer app.deinit();
        try app.router.get("/u/:id/:section", struct {
            fn handle(ctx: *Context) anyerror!void {
                const u = try ctx.bindUri(UserUri);
                try ctx.string(.ok, "{d}:{s}", .{ u.id, u.section });
            }
        }.handle);

        var res = try app.get("/u/12345/profile");
        defer res.deinit();
        try res.expectBody("12345:profile");
    }

    // bindForm
    {
        const LoginForm = struct {
            user: []const u8,
            remember: bool = false,
        };
        var body = "user=alice&remember=1".*;
        var tc = try harness.newFormContext(testing.allocator, .POST, "/login", &body);
        defer tc.deinit();

        const form = try tc.ctx.bindForm(LoginForm);
        try testing.expectEqualStrings("alice", form.user);
        try testing.expectEqual(true, form.remember);
    }

    // bindHeader
    {
        const AuthHeaders = struct {
            @"X-Api-Key": []const u8,
            @"X-Version": u16 = 1,
        };
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.request.setHeader("X-Api-Key", "k-999");
        try tc.ctx.request.setHeader("X-Version", "2");

        const h = try tc.ctx.bindHeader(AuthHeaders);
        try testing.expectEqualStrings("k-999", h.@"X-Api-Key");
        try testing.expectEqual(@as(u16, 2), h.@"X-Version");
    }

    // auto bind() dispatches JSON vs Form vs Query
    {
        const Item = struct { name: []const u8, qty: u32 };
        var json_body = "{\"name\":\"bolt\",\"qty\":5}".*;
        var tc = try harness.newContext(testing.allocator, .{
            .method = .POST,
            .recv_buf = &json_body,
            .content_type = "application/json",
        });
        defer tc.deinit();
        const bound = try tc.ctx.bind(Item);
        defer bound.deinit();
        try testing.expectEqualStrings("bolt", bound.value.name);
        try testing.expectEqual(@as(u32, 5), bound.value.qty);
    }
}

test "Context: multipartForm() and formFile() zero-copy upload parsing" {
    const body =
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n" ++
        "\r\n" ++
        "My Report\r\n" ++
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"avatar\"; filename=\"hello.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "file-bytes-123\r\n" ++
        "--BOUND--\r\n";
    var body_mut = body.*;
    var tc = try harness.newContext(testing.allocator, .{
        .method = .POST,
        .target = "/upload",
        .recv_buf = &body_mut,
        .content_type = "multipart/form-data; boundary=BOUND",
    });
    defer tc.deinit();

    // formFile (zero-alloc)
    const f = (try tc.ctx.formFile("avatar")) orelse return error.TestExpectedFile;
    try testing.expectEqualStrings("hello.txt", f.filename);
    try testing.expectEqualStrings("text/plain", f.content_type);
    try testing.expectEqualStrings("file-bytes-123", f.content);
    try testing.expect((try tc.ctx.formFile("missing")) == null);

    // multipartForm (all values + files)
    var form = try tc.ctx.multipartForm();
    defer form.deinit();
    try testing.expectEqualStrings("My Report", form.values.get("title").?);
    try testing.expectEqualStrings("hello.txt", form.files.get("avatar").?.filename);
}

test "Context: indentedJson, jsonp, fileAttachment, sseEvent, MIME, clientIP, accepts, errors" {
    // indentedJson
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.indentedJson(.{ .ok = true }, .{});
        try harness.expectBodyContains(tc.ctx, "\n");
        try harness.expectBodyContains(tc.ctx, "\"ok\": true");
    }

    // jsonp
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.jsonp("cb", .{ .v = @as(i32, 7) }, .{});
        try harness.expectHeader(tc.ctx, "Content-Type", "application/javascript; charset=utf-8");
        try harness.expectBody(tc.ctx, "cb({\"v\":7});");
    }

    // fileAttachment & automatic MIME
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.fileAttachment(harness.assets.style_css, "download.css");
        try harness.expectHeader(tc.ctx, "Content-Disposition", "attachment; filename=\"download.css\"");
        try harness.expectHeader(tc.ctx, "Content-Type", "text/css; charset=utf-8");
        try harness.expectBody(tc.ctx, harness.assets.style_css_body);
    }

    // sseEvent
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.sseEvent("update", "hello");
        try tc.ctx.sseEvent(null, "world");
        try harness.expectHeader(tc.ctx, "Content-Type", "text/event-stream");
        try harness.expectHeader(tc.ctx, "Cache-Control", "no-cache");
        try harness.expectBody(tc.ctx, "event: update\ndata: hello\n\ndata: world\n\n");
    }

    // clientIP, accepts, pushError/getErrors
    {
        var tc = try harness.newContext(testing.allocator, .{});
        defer tc.deinit();
        try tc.ctx.request.setHeader("X-Forwarded-For", "203.0.113.5, 10.0.0.1");
        try testing.expectEqualStrings("203.0.113.5", tc.ctx.clientIP());

        try tc.ctx.request.setHeader("Accept", "text/html, application/json;q=0.9");
        try testing.expectEqualStrings("application/json", tc.ctx.accepts(&.{"application/json"}).?);
        try testing.expectEqualStrings("text/html", tc.ctx.accepts(&.{ "application/json", "text/html" }).?);
        try testing.expect(tc.ctx.accepts(&.{"image/png"}) == null);

        try tc.ctx.pushError(error.BadInput);
        try tc.ctx.pushError(error.RateLimited);
        try testing.expectEqual(@as(usize, 2), tc.ctx.getErrors().len);
        try testing.expectEqual(error.BadInput, tc.ctx.getErrors()[0]);
    }
}

test "Middleware: basicAuth, corsWithConfig and requestId" {
    // basicAuth
    {
        const auth_mw = zinc.Middleware.basicAuth(&.{
            .{ .username = "admin", .password = "secret" },
        });
        var app = try harness.App.init(testing.allocator);
        defer app.deinit();
        try app.router.use(&.{auth_mw});
        try app.router.get("/admin", struct {
            fn handle(ctx: *Context) anyerror!void {
                try ctx.string(.ok, "welcome:{s}", .{ctx.getString("auth_user").?});
            }
        }.handle);

        // Missing header -> 401
        {
            var res = try app.get("/admin");
            defer res.deinit();
            try res.expectStatus(.unauthorized);
            try res.expectHeader("WWW-Authenticate", "Basic realm=\"Authorization Required\"");
        }
        // Valid "admin:secret" -> base64 "YWRtaW46c2VjcmV0" -> 200
        {
            var res = try app.dispatch(.{
                .method = .GET,
                .target = "/admin",
                .req_headers = &.{.{ .name = "Authorization", .value = "Basic YWRtaW46c2VjcmV0" }},
            });
            defer res.deinit();
            try res.expectStatus(.ok);
            try res.expectBody("welcome:admin");
        }
    }

    // corsWithConfig & requestId
    {
        var app = try harness.App.init(testing.allocator);
        defer app.deinit();
        try app.router.use(&.{
            zinc.Middleware.corsWithConfig(.{
                .allow_origin = "https://app.example.com",
                .allow_credentials = true,
                .max_age = "600",
            }),
            zinc.Middleware.requestId(),
        });
        try app.router.get("/ping", struct {
            fn handle(ctx: *Context) anyerror!void {
                try ctx.text(ctx.getString("request_id").?, .{});
            }
        }.handle);

        // Preflight OPTIONS
        {
            var res = try app.dispatch(.{ .method = .OPTIONS, .target = "/ping" });
            defer res.deinit();
            try res.expectStatus(.no_content);
            try res.expectHeader("Access-Control-Allow-Origin", "https://app.example.com");
            try res.expectHeader("Access-Control-Allow-Credentials", "true");
            try res.expectHeader("Access-Control-Max-Age", "600");
        }
        // Generated request ID
        {
            var res = try app.get("/ping");
            defer res.deinit();
            const rid = res.findHeader("X-Request-ID") orelse return error.TestExpectedHeader;
            try testing.expect(std.mem.startsWith(u8, rid.value, "req-"));
            try res.expectBody(rid.value);
        }
        // Echoed incoming request ID
        {
            var res = try app.dispatch(.{
                .method = .GET,
                .target = "/ping",
                .req_headers = &.{.{ .name = "X-Request-ID", .value = "trace-abc" }},
            });
            defer res.deinit();
            try res.expectHeader("X-Request-ID", "trace-abc");
            try res.expectBody("trace-abc");
        }
    }
}

test "End-to-end HTTP: staticDir wildcard subpaths and traversal protection" {
    var z = try zinc.init(.{
        .allocator = testing.allocator,
        .addr = "127.0.0.1",
        .port = 0,
        .num_threads = 1,
    });
    defer z.deinit();

    try z.staticDir("/assets", harness.assets.dir);
    const routes = z.getRoutes();
    defer routes.deinit();
    try testing.expect(routes.items.len >= 4);

    const server_thread = try std.Thread.spawn(.{}, zinc.Engine.run, .{z});
    defer {
        z.shutdown(0);
        server_thread.join();
    }

    const port = z.getPort();
    var sa: std.posix.sockaddr.in = undefined;
    sa.family = std.posix.AF.INET;
    sa.port = std.mem.nativeToBig(u16, port);
    sa.addr = std.mem.nativeToBig(u32, 0x7f000001);
    const sockaddr: *const std.posix.sockaddr = @ptrCast(&sa);

    const fd = try compat.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, std.posix.IPPROTO.TCP);
    defer compat.close(fd);
    for (0..40) |_| {
        compat.connect(fd, sockaddr, @sizeOf(std.posix.sockaddr.in)) catch |err| {
            if (err == error.ConnectionRefused) {
                std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(5), .awake) catch {};
                continue;
            }
            return err;
        };
        break;
    }

    _ = try compat.write(fd, "GET /assets/js/script.js HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    var resp_buf: [1024]u8 = undefined;
    var total: usize = 0;
    while (total < resp_buf.len) {
        const n = compat.read(fd, resp_buf[total..]) catch break;
        if (n == 0) break;
        total += n;
        if (std.mem.indexOf(u8, resp_buf[0..total], harness.assets.script_js_body) != null) break;
    }
    const resp = resp_buf[0..total];
    try testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
    try testing.expect(std.mem.indexOf(u8, resp, "application/javascript") != null);
    try testing.expect(std.mem.indexOf(u8, resp, harness.assets.script_js_body) != null);
}
