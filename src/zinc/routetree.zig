const std = @import("std");
const zinc = @import("../zinc.zig");
const HandlerFn = zinc.HandlerFn;
const Route = zinc.Route;
const URL = @import("url");

// Define the structure of a Route Tree node
pub const RouteTree = struct {
    allocator: std.mem.Allocator,

    value: []const u8, // The value of the node

    full_path: []const u8, // The full path of the node

    children: ?std.StringHashMap(*RouteTree) = null,

    routes: ?std.array_list.Managed(*Route) = null,

    is_wildcard: bool = false, // To mark if this node is a wildcard (like `*`)
    param_name: ?[]const u8 = null, // To store the parameter name (like `:name`)
    /// Non-owning fast-path pointers to the parameter (`:name`) and wildcard (`*`)
    /// children of this node. The nodes are still owned by `children` so `destroy()`
    /// frees each child exactly once.
    param_child: ?*RouteTree = null,
    wildcard_child: ?*RouteTree = null,
    /// True when more than one distinct `:param` name exists under this node
    /// (e.g. `/users/:id` and `/users/:userId/posts/:postId`).
    has_multiple_params: bool = false,

    pub const MatchedParam = struct {
        name: []const u8,
        value: []const u8,
    };

    pub const max_params = 16;

    pub const ParamList = struct {
        items: [max_params]MatchedParam = undefined,
        len: usize = 0,

        pub inline fn slice(self: *const ParamList) []const MatchedParam {
            return self.items[0..self.len];
        }

        pub inline fn push(self: *ParamList, name: []const u8, value: []const u8) void {
            if (self.len < max_params) {
                self.items[self.len] = .{ .name = name, .value = value };
                self.len += 1;
            }
        }
    };

    pub fn init(self: RouteTree) anyerror!*RouteTree {
        const allocator = self.allocator;
        const node = try allocator.create(RouteTree);

        errdefer allocator.destroy(node);

        node.* = RouteTree{
            .value = self.value,
            .full_path = self.full_path,
            .allocator = allocator,
            .children = std.StringHashMap(*RouteTree).init(allocator),
            .routes = std.array_list.Managed(*Route).init(allocator),
        };

        return node;
    }

    /// Destroy the RouteTree and free memory
    pub fn destroy(self: *RouteTree) void {
        // First recursively destroy all child nodes (depth-first, bottom-up approach)
        if (self.children != null) {
            var iter = self.children.?.valueIterator();
            while (iter.next()) |child| {
                child.*.destroy();
            }
            self.children.?.deinit();
        }

        // Then clean up routes in current node (from end to beginning)
        if (self.routes) |*routes| {
            // Release routes in reverse order (from end to beginning)
            for (routes.items) |route| {
                route.deinit();
            }
            routes.deinit();
        }

        // self.allocator.free(self.full_path);

        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn destroyTrieTree(self: *RouteTree) void {
        // Simply call destroy() which now handles recursive cleanup properly
        self.destroy();
    }

    pub fn isRouteExist(self: *RouteTree, route: *Route) bool {
        if (self.routes != null) {
            for (self.routes.?.items) |r| {
                if (r.method == route.method and std.mem.eql(u8, r.path, route.path)) {
                    return true;
                }
            }
        }
        return false;
    }

    /// Insert a value into the Route Tree.
    /// Return the last node of the inserted value
    pub fn insert(self: *RouteTree, path: []const u8) anyerror!*RouteTree {
        var current = self;
        var start: usize = 0;
        if (std.mem.eql(u8, "/", path)) {
            return current;
        }

        // Indices below run over `value`, the path without its leading slash. `offset`
        // converts them back into indices of `path`, so a path registered without a
        // leading slash does not slice one byte past the end.
        const offset: usize = if (path[0] == '/') 1 else 0;
        const value = path[offset..];

        // ignore / at the beginning
        for (value, 0..) |c, i| {
            if (c == '/') {
                if (i == start) {
                    continue;
                }

                const segment = value[start..i];
                const full_path = path[0 .. i + offset];
                current = try current.handleSegment(segment, full_path);
                start = i + 1;
            }
        }

        // Handle the last segment after the loop
        if (start < value.len) {
            const last_segment = value[start..]; // Get the last segment
            const full_path = path[0 .. start + last_segment.len + offset]; // Get the full path
            current = try current.handleSegment(last_segment, full_path); // Insert the last segment
        }

        return current; // Return the last node of the inserted value
    }

    /// Handle the insertion of an individual path segment
    fn handleSegment(self: *RouteTree, segment: []const u8, full_path: []const u8) !*RouteTree {
        var next_node: ?*RouteTree = null;

        switch (segment[0]) {
            '*' => {
                // Wildcard segment (e.g., "*" or "*filepath")
                const wildcard_name: ?[]const u8 = if (segment.len > 1) segment[1..] else null;
                next_node = self.children.?.get("*");
                if (next_node == null) {
                    next_node = try self.createChild(segment, full_path, true, wildcard_name);
                }
            },
            ':' => {
                // Named parameter segment (e.g., ":param")
                const param_name = segment[1..];
                next_node = self.children.?.get(param_name);
                if (next_node == null) {
                    next_node = try self.createChild(segment, full_path, false, param_name);
                }
            },
            else => {
                // Regular path segment
                next_node = self.children.?.get(segment);
                if (next_node == null) {
                    next_node = try self.createChild(segment, full_path, false, null);
                }
            },
        }

        return next_node.?;
    }

    /// Create a child node in the RouteTree
    fn createChild(self: *RouteTree, segment: []const u8, full_path: []const u8, is_wildcard: bool, param_name: ?[]const u8) anyerror!*RouteTree {
        const allocator = self.allocator;

        const new_node = try allocator.create(RouteTree);
        new_node.* = RouteTree{
            .value = segment,
            .full_path = full_path,
            .allocator = allocator,
            .children = std.StringHashMap(*RouteTree).init(allocator),
            .routes = std.array_list.Managed(*Route).init(allocator),
            .is_wildcard = is_wildcard,
            .param_name = param_name orelse null,
        };

        // Insert the new node into the current node's children
        if (is_wildcard) {
            try self.children.?.put("*", new_node);
            self.wildcard_child = new_node;
        } else if (param_name) |name| {
            try self.children.?.put(name, new_node);
            if (self.param_child == null) {
                self.param_child = new_node;
            } else {
                self.has_multiple_params = true;
            }
        } else {
            try self.children.?.put(segment, new_node);
        }

        return new_node;
    }

    fn chooseNextChild(self: *RouteTree, segment: []const u8) ?*RouteTree {
        // Check for exact match
        if (self.children.?.get(segment)) |child| {
            return child;
        }

        // Check for named parameter (i.e., ":param")
        var it = self.children.?.iterator();
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, ":")) {
                return entry.value_ptr.*;
            }
        }

        // Check for wildcard match
        if (self.children.?.get("*")) |wildcard_child| {
            return wildcard_child;
        }

        // No match found
        return null;
    }

    //     return current; // Return the found node
    // }

    // Matches wildcards
    fn matchWildcard(self: *RouteTree) ?*RouteTree {
        var result = std.ArrayList(*RouteTree).init(self.allocator);
        defer result.deinit();

        var stack = std.ArrayList(*RouteTree).init(self.allocator);
        defer stack.deinit();

        stack.append(self) catch unreachable;

        while (stack.items.len > 0) {
            const node: *RouteTree = stack.pop().?;

            // 如果当前节点是路由的结尾，添加到结果
            if (node.routes != null and node.routes.?.items.len > 0) {
                result.append(node) catch continue;
            } // 将所有子节点添加到栈中
            if (node.children != null) {
                var iter = node.children.?.valueIterator();
                while (iter.next()) |child| {
                    stack.append(child.*) catch unreachable;
                }
            }
        }

        // 返回找到的所有节点（可以根据需求返回特定的节点）
        // if (result.items.len > 0) return result.items[0] orelse return null;
        return result.items[0];
    }

    pub fn allNode(self: *RouteTree) std.ArrayList(*RouteTree) {
        var stack = std.ArrayList(*RouteTree).init(self.allocator);
        stack.append(self) catch unreachable;

        while (stack.items.len > 0) {
            const node: *RouteTree = stack.pop().?;
            var iter = node.children.valueIterator();
            while (iter.next()) |child| {
                stack.append(child.*) catch unreachable;
            }
        }

        return stack;
    }

    // use middleware for this route and all its children
    pub fn use(self: *RouteTree, handlers: []const HandlerFn) anyerror!void {
        var stack = std.array_list.Managed(*RouteTree).init(self.allocator);
        defer stack.deinit();

        stack.append(self) catch unreachable;

        while (stack.items.len > 0) {
            const node: *RouteTree = stack.pop().?;

            if (node.routes != null) {
                for (node.routes.?.items) |route| {
                    route.use(handlers) catch {};
                }
            }

            if (node.children == null) {
                continue;
            }

            if (node.children.?.count() == 0) {
                continue;
            }

            var iter = node.children.?.valueIterator();
            while (iter.next()) |child| {
                stack.append(child.*) catch {};
            }
        }
    }

    // Get a child node by segment
    pub fn getChild(self: *RouteTree, segment: []const u8) ?*RouteTree {
        if (self.children) |children| return children.get(segment);
    }

    // Find a node by path
    pub fn find(self: *RouteTree, path: []const u8) ?*RouteTree {
        var segments = std.mem.splitSequence(u8, path, "/"); // Example: split by slash, adjust as needed

        var current = self;

        while (segments.next()) |segment| {
            if (segment.len == 0) {
                continue;
            }
            // Check if the child node exists
            if (current.children) |children| {
                if (children.get(segment)) |child| {
                    current = child;
                } else {
                    return null; // Node not found
                }
            } else {
                return null; // Node not found
            }
        }
        return current; // Return the found node
    }

    /// Match a request path against the trie with priority:
    ///   1. exact static segment
    ///   2. named parameter (`:name`)
    ///   3. wildcard (`*` or `*name`)
    ///
    /// Fast path: pure static routes walk iteratively with zero recursion and
    /// zero stack copies. Dynamic routes fall back to `matchSegments` with
    /// backtracking and write captured params into `out_params` (if provided).
    pub fn matchPath(self: *RouteTree, path: []const u8, out_params: ?*ParamList) ?*RouteTree {
        if (out_params) |p| p.len = 0;

        // Iterative fast path for static routes (the common benchmark & API path)
        var current = self;
        var pos: usize = 0;
        while (pos < path.len and path[pos] == '/') : (pos += 1) {}
        if (pos == path.len) {
            return current;
        }

        var has_dynamic_ancestor = (current.param_child != null or current.wildcard_child != null);
        var fast_ok = true;
        var cur_pos = pos;

        while (cur_pos < path.len) {
            const seg_end = std.mem.indexOfScalarPos(u8, path, cur_pos, '/') orelse path.len;
            const segment = path[cur_pos..seg_end];
            cur_pos = seg_end;
            while (cur_pos < path.len and path[cur_pos] == '/') : (cur_pos += 1) {}

            if (current.children) |children| {
                if (children.get(segment)) |child| {
                    if (!child.is_wildcard and child.param_name == null) {
                        current = child;
                        if (current.param_child != null or current.wildcard_child != null) {
                            has_dynamic_ancestor = true;
                        }
                        continue;
                    }
                }
            }
            fast_ok = false;
            break;
        }

        if (fast_ok and hasRoutes(current)) {
            return current;
        }

        // Only run backtracking search if there are dynamic nodes along the trie.
        if (!fast_ok or has_dynamic_ancestor or current.wildcard_child != null) {
            if (out_params) |p| p.len = 0;
            return matchSegments(self, path[pos..], out_params);
        }

        return null;
    }

    fn trimLeadingSlashes(path: []const u8) []const u8 {
        var i: usize = 0;
        while (i < path.len and path[i] == '/') : (i += 1) {}
        return path[i..];
    }

    inline fn hasRoutes(node: *const RouteTree) bool {
        if (node.routes) |routes| {
            return routes.items.len > 0;
        }
        return false;
    }

    fn matchSegments(node: *RouteTree, rest: []const u8, out_params: ?*ParamList) ?*RouteTree {
        if (rest.len == 0) {
            if (hasRoutes(node)) {
                return node;
            }
            // Allow trailing wildcard like `/files/*filepath` to match `/files/` with empty value
            if (node.wildcard_child) |wc| {
                if (hasRoutes(wc)) {
                    if (out_params) |p| {
                        if (wc.param_name) |pname| p.push(pname, "");
                    }
                    return wc;
                }
            }
            return null;
        }

        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const segment = if (slash) |idx| rest[0..idx] else rest;
        const next_rest = if (slash) |idx| trimLeadingSlashes(rest[idx + 1 ..]) else "";

        // 1. Exact static child (ignore param/wildcard entries stored under their name/star)
        if (node.children) |children| {
            if (children.get(segment)) |child| {
                if (!child.is_wildcard and child.param_name == null) {
                    if (matchSegments(child, next_rest, out_params)) |found| {
                        return found;
                    }
                }
            }
        }

        // 2. Named parameter child (`:name`)
        if (node.has_multiple_params) {
            if (node.children) |children| {
                var it = children.valueIterator();
                while (it.next()) |child_ptr| {
                    const pchild = child_ptr.*;
                    if (pchild.is_wildcard or pchild.param_name == null) continue;
                    const saved_len = if (out_params) |p| p.len else 0;
                    if (out_params) |p| {
                        p.push(pchild.param_name.?, segment);
                    }
                    if (matchSegments(pchild, next_rest, out_params)) |found| {
                        return found;
                    }
                    if (out_params) |p| p.len = saved_len;
                }
            }
        } else if (node.param_child) |pchild| {
            const saved_len = if (out_params) |p| p.len else 0;
            if (out_params) |p| {
                if (pchild.param_name) |pname| p.push(pname, segment);
            }
            if (matchSegments(pchild, next_rest, out_params)) |found| {
                return found;
            }
            if (out_params) |p| p.len = saved_len;
        }

        // 3. Wildcard child (`*` or `*name`)
        if (node.wildcard_child) |wc| {
            const saved_len = if (out_params) |p| p.len else 0;
            // If wildcard has deeper children (e.g. `/orders/*/details`), try matching one segment first.
            if (next_rest.len > 0 and wc.children != null and wc.children.?.count() > 0) {
                if (out_params) |p| {
                    if (wc.param_name) |pname| p.push(pname, segment);
                }
                if (matchSegments(wc, next_rest, out_params)) |found| {
                    return found;
                }
                if (out_params) |p| p.len = saved_len;
            }

            // Catch-all wildcard captures the entire remaining path.
            if (hasRoutes(wc)) {
                if (out_params) |p| {
                    if (wc.param_name) |pname| p.push(pname, rest);
                }
                return wc;
            }
        }

        return null;
    }

    pub fn findWithWildcard(self: *RouteTree, path: []const u8) ?*RouteTree {
        var current = self;

        if (std.mem.eql(u8, "/", path)) {
            return current; // Root path
        }

        var start: usize = 0;
        while (start < path.len) {
            const slash_index = std.mem.indexOf(u8, path[start..], "/") orelse path.len;
            const next_slash = slash_index + start;

            var segment: []const u8 = undefined;
            // handler the last segment
            if ((slash_index == 0 and start > 0) or next_slash > path.len) {
                segment = path[start..];
            } else {
                segment = path[start..next_slash];
            }

            if (segment.len == 0) {
                start += 1; // Skip multiple slashes
                continue;
            }

            // const count = current.children.?.count();

            // Traverse the Trie based on wildcard, parameter, or exact match
            if (current.is_wildcard or (current.param_name != null)) {
                // Match wildcard segment
                var cit = current.children.?.valueIterator();
                const cit_value = cit.next() orelse return null; // Move to next child
                current = cit_value.*;
            } else if (current.children.?.get(segment)) |next_node| {
                current = next_node; // Move to the matching child
            }

            start = next_slash + 1; // Move to the next segment
        }

        if (std.mem.eql(u8, current.value, self.value)) {
            return null;
        }

        // return if (current.is_end) current else null; // Return found node or null if not a complete path
        return current; // Return found node or null if not a complete path
    }

    /// Get all routes in the current tree and its children
    /// Return a list of routes
    /// Make sure to deinit the list after use.
    /// routes.deinit();
    pub fn getCurrentTreeRoutes(self: *RouteTree) std.array_list.Managed(*Route) {
        var routes = std.array_list.Managed(*Route).init(self.allocator);

        var childStack = std.array_list.Managed(*RouteTree).init(self.allocator);
        defer {
            childStack.deinit();
        }

        childStack.append(self) catch unreachable;

        while (childStack.items.len > 0) {
            const node: *RouteTree = childStack.pop().?;

            // append children routes to the routes
            if (node.routes != null) {
                const node_routes = node.routes.?.items;
                routes.appendSlice(node_routes) catch continue;
            }

            // Process children regardless of whether current node has routes
            if (node.children != null) {
                var iter = node.children.?.valueIterator();

                while (iter.next()) |child| {
                    const c: *RouteTree = child.*;
                    childStack.append(c) catch unreachable;
                }
            }
        }
        return routes;
    }

    /// Print the RouteTree
    /// This is a helper function for debugging
    /// | /  [GET]        (path: /)
    /// |   /test  [GET]  (path: /test)
    /// |     /1  [GET]   (path: /test/1)
    /// |     /2  [GET]   (path: /test/2)
    /// |       /3  [GET] (path: /test/2/3)
    /// |         /4  [GET] (path: /test/2/3/4)
    pub fn print(self: *RouteTree, indentLevel: usize) void {
        const indentSize: usize = indentLevel * 2;
        var indentBuffer = std.array_list.Managed(u8).init(self.allocator);
        defer indentBuffer.deinit();

        for (0..indentSize) |_| {
            indentBuffer.append(' ') catch {};
        }

        // Convert the buffer to a string
        const indentString = indentBuffer.items;

        var methods = std.array_list.Managed([]const u8).init(self.allocator);
        if (self.routes != null) {
            for (self.routes.?.items) |route| {
                const m: []const u8 = @tagName(route.method);
                methods.append(m) catch {};
            }
        }

        if (self.value.len == 0 or std.mem.eql(u8, self.value, "/")) {
            // Root node
            std.debug.print("\n----------------\n", .{});
            std.debug.print("|{s}{s} \n", .{ indentString, self.value });
        } else if (methods.items.len == 0) {
            std.debug.print("|{s}{s}  | {s} \n", .{ indentString, self.value, self.full_path });
        } else {
            const methods_str = std.mem.join(self.allocator, ",", methods.items) catch "unknown";
            defer self.allocator.free(methods_str);
            std.debug.print("|{s}{s} | {s} |methods:{s}\n", .{ indentString, self.value, self.full_path, methods_str });
        }

        if (self.children != null) {
            // Recursively print each child
            var iter = self.children.?.valueIterator();
            while (iter.next()) |child| {
                child.*.print(indentLevel + 1);
            }
        }
    }
};
