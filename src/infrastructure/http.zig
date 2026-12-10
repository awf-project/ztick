pub const json = @import("http/json.zig");

const std = @import("std");
const http = std.http;
const domain = @import("../domain.zig");
const Channel = @import("channel.zig").Channel;
const tcp_server = @import("tcp_server.zig");
const version_info = @import("../version.zig");

const query = domain.query;
const instruction = domain.instruction;
const runner_mod = domain.runner;

const ResponseRouter = tcp_server.ResponseRouter;

const json_content_type: http.Header = .{ .name = "content-type", .value = "application/json" };

pub const HttpServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    address: []const u8,
    running: *std.atomic.Value(bool),
    request_ch: *Channel(query.Request),
    response_router: *ResponseRouter,
    next_client_id: std.atomic.Value(u128),
    bearer_token: ?[]const u8,
    active_connections: std.atomic.Value(usize),
    /// Listen socket fd, set by start() and cleared before defer server.deinit()
    /// runs. deinit() closes it to interrupt a blocked accept() during shutdown.
    listen_fd: ?std.posix.socket_t,
    signal_listen_fd: ?*std.atomic.Value(std.posix.socket_t),

    // Comptime substitution: replace the `__VERSION__` placeholder embedded
    // inside `openapi.json` with the canonical version from `build.zig.zon`,
    // so the served spec stays in sync without duplicating the version string.
    const openapi_spec: []const u8 = blk: {
        @setEvalBranchQuota(200_000);
        const template = @embedFile("openapi.json");
        const placeholder = "__VERSION__";
        const idx = std.mem.indexOf(u8, template, placeholder) orelse
            @compileError("openapi.json must contain a single \"__VERSION__\" placeholder");
        const ver = version_info.version;
        const new_len = template.len - placeholder.len + ver.len;
        var buf: [new_len]u8 = undefined;
        @memcpy(buf[0..idx], template[0..idx]);
        @memcpy(buf[idx .. idx + ver.len], ver);
        @memcpy(buf[idx + ver.len ..], template[idx + placeholder.len ..]);
        const final = buf;
        break :blk &final;
    };

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        address: []const u8,
        running: *std.atomic.Value(bool),
        request_ch: *Channel(query.Request),
        response_router: *ResponseRouter,
        bearer_token: ?[]const u8,
    ) HttpServer {
        return .{
            .allocator = allocator,
            .io = io,
            .address = address,
            .running = running,
            .request_ch = request_ch,
            .response_router = response_router,
            .next_client_id = std.atomic.Value(u128).init(1_000_000),
            .bearer_token = bearer_token,
            .active_connections = std.atomic.Value(usize).init(0),
            .listen_fd = null,
            .signal_listen_fd = null,
        };
    }

    pub fn deinit(self: *HttpServer) void {
        if (self.listen_fd) |fd| {
            std.posix.close(fd);
            self.listen_fd = null;
        }
    }

    pub fn start(self: *HttpServer, io: std.Io) !void {
        const listen_addr = parse_address(self.address) orelse return;
        var server = std.Io.net.IpAddress.listen(&listen_addr, io, .{ .reuse_address = true }) catch return;
        self.listen_fd = server.socket.handle;
        if (self.signal_listen_fd) |sig_fd| sig_fd.store(server.socket.handle, .release);

        while (self.running.load(.acquire)) {
            const stream = server.accept(io) catch |err| switch (err) {
                error.SocketNotListening => break,
                else => {
                    if (!self.running.load(.acquire)) break;
                    continue;
                },
            };
            _ = self.active_connections.fetchAdd(1, .release);
            const thread = std.Thread.spawn(.{}, http_connection_worker, .{ &self.active_connections, self, io, stream }) catch {
                _ = self.active_connections.fetchSub(1, .release);
                stream.close(io);
                continue;
            };
            thread.detach();
        }

        if (self.signal_listen_fd) |sig_fd| sig_fd.store(-1, .release);
        self.listen_fd = null;
        server.deinit(io);
    }

    pub fn join_all(self: *HttpServer) void {
        var iterations: usize = 0;
        while (self.active_connections.load(.acquire) > 0) {
            if (iterations >= 5000) break;
            std.Io.sleep(self.io, .{ .nanoseconds = 1_000_000 }, .awake) catch {};
            iterations += 1;
        }
    }

    fn handle_connection(self: *HttpServer, io: std.Io, stream: std.Io.net.Stream) void {
        defer stream.close(io);

        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var net_reader = stream.reader(io, &read_buf);
        var net_writer = stream.writer(io, &write_buf);
        var srv = http.Server.init(&net_reader.interface, &net_writer.interface);

        var request = srv.receiveHead() catch {
            self.send_error_response(&srv, .bad_request, "bad request");
            return;
        };

        const target = request.head.target;
        const q_idx = std.mem.indexOfScalar(u8, target, '?');
        const path = if (q_idx) |i| target[0..i] else target;
        const query_str: ?[]const u8 = if (q_idx) |i| target[i + 1 ..] else null;

        var authorization: ?[]const u8 = null;
        var header_it = request.iterateHeaders();
        while (header_it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                authorization = header.value;
            }
        }

        if (self.bearer_token) |expected_token| {
            if (!is_public_path(path)) {
                const authorized = if (authorization) |auth|
                    std.mem.startsWith(u8, auth, "Bearer ") and
                        domain.auth.constant_time_eql(auth["Bearer ".len..], expected_token)
                else
                    false;
                if (!authorized) {
                    self.respond_json(&request, .unauthorized, "unauthorized");
                    return;
                }
            }
        }

        var body_buf: [1024 * 1024]u8 = undefined;
        var body: []const u8 = "";

        if (request.head.method == .PUT) {
            const content_length = request.head.content_length orelse {
                self.respond_json(&request, .bad_request, "missing content-length");
                return;
            };
            if (content_length > body_buf.len) {
                self.respond_json(&request, .payload_too_large, "body too large");
                return;
            }
            var body_reader_buf: [4096]u8 = undefined;
            const body_reader = request.readerExpectNone(&body_reader_buf);
            body_reader.readSliceAll(body_buf[0..content_length]) catch {
                self.respond_json(&request, .bad_request, "bad request");
                return;
            };
            body = body_buf[0..content_length];
        }

        self.route(&request, path, query_str, body);
    }

    fn route(self: *HttpServer, request: *http.Server.Request, path: []const u8, query_str: ?[]const u8, body: []const u8) void {
        if (std.mem.eql(u8, path, "/health")) {
            if (request.head.method != .GET) return self.respond_json(request, .method_not_allowed, "method not allowed");
            const resp = json.serialize_health(self.allocator) catch return;
            defer self.allocator.free(resp);
            request.respond(resp, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
            return;
        }

        if (std.mem.eql(u8, path, "/openapi.json")) {
            if (request.head.method != .GET) return self.respond_json(request, .method_not_allowed, "method not allowed");
            request.respond(openapi_spec, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
            return;
        }

        if (std.mem.startsWith(u8, path, "/jobs")) {
            self.route_jobs(request, path, query_str, body);
            return;
        }

        if (std.mem.startsWith(u8, path, "/rules")) {
            self.route_rules(request, path, query_str, body);
            return;
        }

        self.respond_json(request, .not_found, "not found");
    }

    fn route_jobs(self: *HttpServer, request: *http.Server.Request, path: []const u8, query_str: ?[]const u8, body: []const u8) void {
        if (std.mem.eql(u8, path, "/jobs")) {
            if (request.head.method != .GET) return self.respond_json(request, .method_not_allowed, "method not allowed");
            const prefix = if (query_str) |q| extract_query_param(q, "prefix") orelse "" else "";
            self.handle_list_jobs(request, prefix);
            return;
        }

        const id = extract_resource_id(path, "/jobs/") orelse {
            self.respond_json(request, .bad_request, "missing resource id");
            return;
        };

        switch (request.head.method) {
            .PUT => self.handle_put_job(request, id, body),
            .GET => self.handle_get_job(request, id),
            .DELETE => self.handle_delete_job(request, id),
            else => self.respond_json(request, .method_not_allowed, "method not allowed"),
        }
    }

    fn route_rules(self: *HttpServer, request: *http.Server.Request, path: []const u8, query_str: ?[]const u8, body: []const u8) void {
        if (std.mem.eql(u8, path, "/rules")) {
            if (request.head.method != .GET) return self.respond_json(request, .method_not_allowed, "method not allowed");
            const prefix = if (query_str) |q| extract_query_param(q, "prefix") orelse "" else "";
            self.handle_list_rules(request, prefix);
            return;
        }

        const id = extract_resource_id(path, "/rules/") orelse {
            self.respond_json(request, .bad_request, "missing resource id");
            return;
        };

        switch (request.head.method) {
            .PUT => self.handle_put_rule(request, id, body),
            .DELETE => self.handle_delete_rule(request, id),
            else => self.respond_json(request, .method_not_allowed, "method not allowed"),
        }
    }

    fn handle_put_job(self: *HttpServer, request: *http.Server.Request, id: []const u8, body: []const u8) void {
        const input = json.parse_job_body(self.allocator, body) catch {
            self.respond_json(request, .bad_request, "invalid json");
            return;
        };

        const owned_id = self.allocator.dupe(u8, id) catch return;
        const response = self.send_query(.{ .set = .{ .identifier = owned_id, .execution = input.execution } }) orelse {
            self.allocator.free(owned_id);
            return;
        };
        defer response.deinit(self.allocator);

        const resp_body = json.serialize_job(self.allocator, id, "planned", input.execution) catch return;
        defer self.allocator.free(resp_body);
        request.respond(resp_body, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
    }

    fn handle_get_job(self: *HttpServer, request: *http.Server.Request, id: []const u8) void {
        const owned_id = self.allocator.dupe(u8, id) catch return;
        const response = self.send_query(.{ .get = .{ .identifier = owned_id } }) orelse {
            self.allocator.free(owned_id);
            return;
        };
        defer response.deinit(self.allocator);
        self.allocator.free(owned_id);

        if (!response.success) {
            self.respond_json(request, .not_found, "not found");
            return;
        }

        if (response.body) |resp_body| {
            var parts = std.mem.splitScalar(u8, resp_body, ' ');
            const status = parts.next() orelse "unknown";
            const exec_str = parts.next() orelse "0";
            const exec_ns = std.fmt.parseInt(i64, exec_str, 10) catch 0;
            const body = json.serialize_job(self.allocator, id, status, exec_ns) catch return;
            defer self.allocator.free(body);
            request.respond(body, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
        } else {
            self.respond_json(request, .not_found, "not found");
        }
    }

    fn handle_delete_job(self: *HttpServer, request: *http.Server.Request, id: []const u8) void {
        const owned_id = self.allocator.dupe(u8, id) catch return;
        const response = self.send_query(.{ .remove = .{ .identifier = owned_id } }) orelse {
            self.allocator.free(owned_id);
            return;
        };
        defer response.deinit(self.allocator);
        self.allocator.free(owned_id);

        if (response.success) {
            request.respond("", .{ .status = .no_content, .keep_alive = false }) catch return;
        } else {
            self.respond_json(request, .not_found, "not found");
        }
    }

    fn handle_list_jobs(self: *HttpServer, request: *http.Server.Request, prefix: []const u8) void {
        const owned_prefix = self.allocator.dupe(u8, prefix) catch return;
        const response = self.send_query(.{ .query = .{ .pattern = owned_prefix } }) orelse {
            self.allocator.free(owned_prefix);
            return;
        };
        defer response.deinit(self.allocator);
        self.allocator.free(owned_prefix);

        if (response.body) |resp_body| {
            var jobs: std.ArrayListUnmanaged(json.JobEntry) = .empty;
            defer jobs.deinit(self.allocator);

            var lines = std.mem.splitScalar(u8, resp_body, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                var parts = std.mem.splitScalar(u8, line, ' ');
                const id = parts.next() orelse continue;
                const status = parts.next() orelse continue;
                const exec_str = parts.next() orelse continue;
                const exec_ns = std.fmt.parseInt(i64, exec_str, 10) catch continue;
                jobs.append(self.allocator, .{ .id = id, .status = status, .execution = exec_ns }) catch continue;
            }

            const body = json.serialize_jobs_array(self.allocator, jobs.items) catch return;
            defer self.allocator.free(body);
            request.respond(body, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
        } else {
            request.respond("[]", .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
        }
    }

    fn handle_put_rule(self: *HttpServer, request: *http.Server.Request, id: []const u8, body: []const u8) void {
        const input = json.parse_rule_body(self.allocator, body) catch {
            self.respond_json(request, .bad_request, "invalid json");
            return;
        };

        const is_shell = std.mem.eql(u8, input.runner, "shell");
        const is_direct = std.mem.eql(u8, input.runner, "direct");
        const is_awf = std.mem.eql(u8, input.runner, "awf");
        const is_http = std.mem.eql(u8, input.runner, "http");

        if (!is_shell and !is_direct and !is_awf and !is_http) {
            free_rule_input(self.allocator, input);
            self.respond_json(request, .bad_request, "unsupported runner type");
            return;
        }

        const owned_id = self.allocator.dupe(u8, id) catch {
            free_rule_input(self.allocator, input);
            return;
        };

        const runner_type: runner_mod.Runner = if (is_shell)
            .{ .shell = .{ .command = if (input.args.len > 0) input.args[0] else "" } }
        else if (is_direct)
            .{ .direct = .{ .executable = if (input.args.len > 0) input.args[0] else "", .args = if (input.args.len > 1) input.args[1..] else &.{} } }
        else if (is_awf)
            build_awf_runner(self.allocator, input.args) orelse {
                self.allocator.free(owned_id);
                free_rule_input(self.allocator, input);
                self.respond_json(request, .bad_request, "missing workflow argument");
                return;
            }
        else
            build_http_runner(input.args) orelse {
                self.allocator.free(owned_id);
                free_rule_input(self.allocator, input);
                self.respond_json(request, .bad_request, "invalid http runner arguments");
                return;
            };

        const resp_body = json.serialize_rule(self.allocator, id, input.pattern, input.runner) catch {
            self.allocator.free(owned_id);
            free_rule_input(self.allocator, input);
            return;
        };
        defer self.allocator.free(resp_body);

        const response = self.send_query(.{ .rule_set = .{
            .identifier = owned_id,
            .pattern = input.pattern,
            .runner = runner_type,
        } }) orelse {
            self.allocator.free(owned_id);
            free_rule_input(self.allocator, input);
            return;
        };
        defer response.deinit(self.allocator);

        if (is_awf) {
            // args layout repeats ["--input", value] after the workflow.
            // args[0] (workflow) and even indices > 0 (values) consumed by runner
            // odd indices ("--input" flags) must be freed
            var i: usize = 1;
            while (i < input.args.len) : (i += 2) {
                self.allocator.free(input.args[i]);
            }
        } else if (is_http) {
            for (input.args, 0..) |arg, i| {
                if (i >= 2) self.allocator.free(arg);
            }
        }
        self.allocator.free(input.runner);
        self.allocator.free(input.args);

        request.respond(resp_body, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
    }

    fn handle_delete_rule(self: *HttpServer, request: *http.Server.Request, id: []const u8) void {
        const owned_id = self.allocator.dupe(u8, id) catch return;
        const response = self.send_query(.{ .remove_rule = .{ .identifier = owned_id } }) orelse {
            self.allocator.free(owned_id);
            return;
        };
        defer response.deinit(self.allocator);
        self.allocator.free(owned_id);

        if (response.success) {
            request.respond("", .{ .status = .no_content, .keep_alive = false }) catch return;
        } else {
            self.respond_json(request, .not_found, "not found");
        }
    }

    fn handle_list_rules(self: *HttpServer, request: *http.Server.Request, prefix: []const u8) void {
        const response = self.send_query(.{ .list_rules = .{} }) orelse return;
        defer response.deinit(self.allocator);

        if (response.body) |resp_body| {
            var rules: std.ArrayListUnmanaged(json.RuleEntry) = .empty;
            defer rules.deinit(self.allocator);

            var lines = std.mem.splitScalar(u8, resp_body, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                var parts = std.mem.splitScalar(u8, line, ' ');
                const id = parts.next() orelse continue;
                const pattern = parts.next() orelse continue;
                const runner_type = parts.next() orelse continue;
                if (prefix.len > 0 and !std.mem.startsWith(u8, id, prefix)) continue;
                rules.append(self.allocator, .{ .id = id, .pattern = pattern, .runner = runner_type }) catch continue;
            }

            const body = json.serialize_rules_array(self.allocator, rules.items) catch return;
            defer self.allocator.free(body);
            request.respond(body, .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
        } else {
            request.respond("[]", .{ .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
        }
    }

    fn respond_json(self: *HttpServer, request: *http.Server.Request, status: http.Status, message: []const u8) void {
        const body = json.serialize_error(self.allocator, message) catch return;
        defer self.allocator.free(body);
        request.respond(body, .{ .status = status, .extra_headers = &.{json_content_type}, .keep_alive = false }) catch return;
    }

    fn send_error_response(self: *HttpServer, srv: *http.Server, status: http.Status, message: []const u8) void {
        const body = json.serialize_error(self.allocator, message) catch return;
        defer self.allocator.free(body);
        const phrase = status.phrase() orelse "";
        srv.out.print("{s} {d} {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{
            @tagName(http.Version.@"HTTP/1.1"), @backingInt(status), phrase, body.len,
        }) catch return;
        srv.out.writeAll(body) catch return;
        srv.out.flush() catch return;
    }

    fn send_query(self: *HttpServer, instr: instruction.Instruction) ?query.Response {
        const client_id = self.next_client_id.fetchAdd(1, .monotonic);

        var resp_ch = Channel(query.Response).init(self.allocator, self.io, 1) catch return null;
        defer resp_ch.deinit();

        self.response_router.register(client_id, &resp_ch) catch return null;
        defer self.response_router.deregister(client_id);

        self.request_ch.send(.{
            .client = client_id,
            .identifier = "http",
            .instruction = instr,
        }) catch return null;

        return resp_ch.receive();
    }
};

fn http_connection_worker(active_connections: *std.atomic.Value(usize), self: *HttpServer, io: std.Io, stream: std.Io.net.Stream) void {
    defer _ = active_connections.fetchSub(1, .release);
    self.handle_connection(io, stream);
}

fn extract_resource_id(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    const id = path[prefix.len..];
    if (id.len == 0) return null;
    return id;
}

fn extract_query_param(query_str: []const u8, key: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query_str, '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) {
            return pair[eq + 1 ..];
        }
    }
    return null;
}

fn is_public_path(path: []const u8) bool {
    return std.mem.eql(u8, path, "/health") or std.mem.eql(u8, path, "/openapi.json");
}

fn parse_address(address: []const u8) ?std.Io.net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse return null;
    const host = address[0..colon];
    const port = std.fmt.parseUnsigned(u16, address[colon + 1 ..], 10) catch return null;
    return std.Io.net.IpAddress.parse(host, port) catch return null;
}

fn build_awf_runner(allocator: std.mem.Allocator, args: []const []const u8) ?runner_mod.Runner {
    if (args.len == 0) return null;
    const workflow = args[0];
    const remaining = args[1..];
    // Remaining args must be pairs of "--input" + value
    if (remaining.len % 2 != 0) return null;
    var k: usize = 0;
    while (k < remaining.len) : (k += 2) {
        if (!std.mem.eql(u8, remaining[k], "--input")) return null;
    }
    const input_count = remaining.len / 2;
    const inputs = allocator.alloc([]const u8, input_count) catch return null;
    var j: usize = 0;
    while (j < input_count) : (j += 1) {
        inputs[j] = remaining[j * 2 + 1];
    }
    return .{ .awf = .{ .workflow = workflow, .inputs = inputs } };
}

fn free_rule_input(allocator: std.mem.Allocator, input: json.RuleInput) void {
    allocator.free(input.pattern);
    allocator.free(input.runner);
    for (input.args) |arg| allocator.free(arg);
    allocator.free(input.args);
}

fn build_http_runner(args: []const []const u8) ?runner_mod.Runner {
    if (args.len < 2) return null;
    const method = args[0];
    const url = args[1];
    const valid_method = std.mem.eql(u8, method, "GET") or
        std.mem.eql(u8, method, "POST") or
        std.mem.eql(u8, method, "PUT") or
        std.mem.eql(u8, method, "DELETE");
    if (!valid_method) return null;
    const valid_scheme = std.mem.startsWith(u8, url, "http://") or
        std.mem.startsWith(u8, url, "https://");
    if (!valid_scheme) return null;
    return .{ .http = .{ .method = method, .url = url } };
}

test "json namespace exposes serialize_health returning correct response" {
    const allocator = std.testing.allocator;
    const result = try json.serialize_health(allocator);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("{\"status\":\"ok\"}", result);
}

test "json namespace exposes serialize_error returning correct response" {
    const allocator = std.testing.allocator;
    const result = try json.serialize_error(allocator, "not found");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("{\"error\":\"not found\"}", result);
}

test "extract_resource_id returns id after prefix" {
    try std.testing.expectEqualStrings("deploy.v1", extract_resource_id("/jobs/deploy.v1", "/jobs/").?);
}

test "extract_resource_id returns null for path without id" {
    try std.testing.expectEqual(@as(?[]const u8, null), extract_resource_id("/jobs/", "/jobs/"));
}

test "extract_resource_id returns null for non-matching prefix" {
    try std.testing.expectEqual(@as(?[]const u8, null), extract_resource_id("/rules/foo", "/jobs/"));
}

test "extract_query_param returns value for matching key" {
    try std.testing.expectEqualStrings("deploy.", extract_query_param("prefix=deploy.", "prefix").?);
}

test "extract_query_param returns null for missing key" {
    try std.testing.expectEqual(@as(?[]const u8, null), extract_query_param("other=value", "prefix"));
}

test "is_public_path returns true for health" {
    try std.testing.expect(is_public_path("/health"));
}

test "is_public_path returns true for openapi" {
    try std.testing.expect(is_public_path("/openapi.json"));
}

test "is_public_path returns false for jobs" {
    try std.testing.expect(!is_public_path("/jobs"));
}

test "parse_address parses ip and port" {
    const addr = parse_address("127.0.0.1:5680");
    try std.testing.expect(addr != null);
    try std.testing.expectEqual(@as(u16, 5680), addr.?.getPort());
}

test "parse_address returns null for invalid input" {
    try std.testing.expect(parse_address("invalid") == null);
}

test "build_awf_runner returns runner with workflow and no inputs from single arg" {
    const args = [_][]const u8{"code-review"};
    const runner = build_awf_runner(std.testing.allocator, &args);
    try std.testing.expect(runner != null);
    defer std.testing.allocator.free(runner.?.awf.inputs);
    try std.testing.expectEqualStrings("code-review", runner.?.awf.workflow);
    try std.testing.expectEqual(@as(usize, 0), runner.?.awf.inputs.len);
}

test "build_awf_runner extracts input values from multiple --input flags" {
    const args = [_][]const u8{ "generate-report", "--input", "format=pdf", "--input", "target=main" };
    const runner = build_awf_runner(std.testing.allocator, &args);
    try std.testing.expect(runner != null);
    defer std.testing.allocator.free(runner.?.awf.inputs);
    try std.testing.expectEqualStrings("generate-report", runner.?.awf.workflow);
    try std.testing.expectEqual(@as(usize, 2), runner.?.awf.inputs.len);
    try std.testing.expectEqualStrings("format=pdf", runner.?.awf.inputs[0]);
    try std.testing.expectEqualStrings("target=main", runner.?.awf.inputs[1]);
}

test "build_awf_runner returns null when args is empty" {
    const args = [_][]const u8{};
    const runner = build_awf_runner(std.testing.allocator, &args);
    try std.testing.expectEqual(@as(?runner_mod.Runner, null), runner);
}

test "build_http_runner returns runner with method and url for POST https" {
    const args = [_][]const u8{ "POST", "https://hooks.example.com/webhook" };
    const runner = build_http_runner(&args);
    try std.testing.expect(runner != null);
    try std.testing.expectEqualStrings("POST", runner.?.http.method);
    try std.testing.expectEqualStrings("https://hooks.example.com/webhook", runner.?.http.url);
}

test "build_http_runner returns runner with method and url for GET http" {
    const args = [_][]const u8{ "GET", "http://api.internal/trigger" };
    const runner = build_http_runner(&args);
    try std.testing.expect(runner != null);
    try std.testing.expectEqualStrings("GET", runner.?.http.method);
    try std.testing.expectEqualStrings("http://api.internal/trigger", runner.?.http.url);
}

test "build_http_runner returns null when url is missing" {
    const args = [_][]const u8{"POST"};
    const runner = build_http_runner(&args);
    try std.testing.expectEqual(@as(?runner_mod.Runner, null), runner);
}

test "build_http_runner returns null for unsupported method" {
    const args = [_][]const u8{ "PATCH", "https://hooks.example.com/webhook" };
    const runner = build_http_runner(&args);
    try std.testing.expectEqual(@as(?runner_mod.Runner, null), runner);
}

test "build_http_runner returns null for invalid url scheme" {
    const args = [_][]const u8{ "POST", "ftp://hooks.example.com/webhook" };
    const runner = build_http_runner(&args);
    try std.testing.expectEqual(@as(?runner_mod.Runner, null), runner);
}

test "join_all returns immediately when no active connections" {
    const allocator = std.testing.allocator;
    var running = std.atomic.Value(bool).init(false);
    var request_ch = try Channel(query.Request).init(allocator, std.testing.io, 1);
    defer request_ch.deinit();
    var response_router = ResponseRouter.init(allocator, std.testing.io);
    defer response_router.deinit();

    var server = HttpServer.init(allocator, std.testing.io, "127.0.0.1:0", &running, &request_ch, &response_router, null);
    server.join_all();
    try std.testing.expectEqual(@as(usize, 0), server.active_connections.load(.acquire));
}

const SocketPair = struct {
    read_fd: std.posix.socket_t,
    write_stream: std.Io.net.Stream,
};

fn make_socket_pair() !SocketPair {
    var fds: [2]i32 = undefined;
    const rc = std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(@as(usize, 0), rc);
    const read_fd: std.posix.socket_t = @intCast(fds[0]);
    const write_fd: std.posix.socket_t = @intCast(fds[1]);
    const dummy_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
    return .{
        .read_fd = read_fd,
        .write_stream = std.Io.net.Stream{ .socket = .{ .handle = write_fd, .address = dummy_addr } },
    };
}

const DecrementArgs = struct {
    counter: *std.atomic.Value(usize),
    io: std.Io,
};

fn decrement_after_delay(args: DecrementArgs) void {
    std.Io.sleep(args.io, .{ .nanoseconds = 10_000_000 }, .awake) catch {};
    _ = args.counter.fetchSub(1, .release);
}

test "join_all waits for active connections to drain" {
    const allocator = std.testing.allocator;
    var running = std.atomic.Value(bool).init(false);
    var request_ch = try Channel(query.Request).init(allocator, std.testing.io, 1);
    defer request_ch.deinit();
    var response_router = ResponseRouter.init(allocator, std.testing.io);
    defer response_router.deinit();

    var server = HttpServer.init(allocator, std.testing.io, "127.0.0.1:0", &running, &request_ch, &response_router, null);
    _ = server.active_connections.fetchAdd(1, .release);

    const t = try std.Thread.spawn(.{}, decrement_after_delay, .{DecrementArgs{ .counter = &server.active_connections, .io = std.testing.io }});
    defer t.join();

    server.join_all();
    try std.testing.expectEqual(@as(usize, 0), server.active_connections.load(.acquire));
}

test "http_connection_worker decrements active_connections on exit" {
    const allocator = std.testing.allocator;
    var running = std.atomic.Value(bool).init(false);
    var request_ch = try Channel(query.Request).init(allocator, std.testing.io, 1);
    defer request_ch.deinit();
    var response_router = ResponseRouter.init(allocator, std.testing.io);
    defer response_router.deinit();

    var server = HttpServer.init(allocator, std.testing.io, "127.0.0.1:0", &running, &request_ch, &response_router, null);
    _ = server.active_connections.store(1, .release);

    const pair = try make_socket_pair();
    pair.write_stream.close(std.testing.io);

    const dummy_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
    const read_stream = std.Io.net.Stream{ .socket = .{ .handle = pair.read_fd, .address = dummy_addr } };
    http_connection_worker(&server.active_connections, &server, std.testing.io, read_stream);

    try std.testing.expectEqual(@as(usize, 0), server.active_connections.load(.acquire));
}

test "http server tracks active connections across worker lifecycle" {
    const allocator = std.testing.allocator;
    var running = std.atomic.Value(bool).init(false);
    var request_ch = try Channel(query.Request).init(allocator, std.testing.io, 1);
    defer request_ch.deinit();
    var response_router = ResponseRouter.init(allocator, std.testing.io);
    defer response_router.deinit();

    var server = HttpServer.init(allocator, std.testing.io, "127.0.0.1:0", &running, &request_ch, &response_router, null);
    try std.testing.expectEqual(@as(usize, 0), server.active_connections.load(.acquire));

    _ = server.active_connections.fetchAdd(1, .release);
    try std.testing.expectEqual(@as(usize, 1), server.active_connections.load(.acquire));

    const pair = try make_socket_pair();
    pair.write_stream.close(std.testing.io);

    const dummy_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
    const read_stream = std.Io.net.Stream{ .socket = .{ .handle = pair.read_fd, .address = dummy_addr } };
    http_connection_worker(&server.active_connections, &server, std.testing.io, read_stream);

    try std.testing.expectEqual(@as(usize, 0), server.active_connections.load(.acquire));
}

const OwnedResponseScheduler = struct {
    allocator: std.mem.Allocator,
    request_ch: *Channel(query.Request),
    router: *ResponseRouter,
    count: usize,

    fn run(self: OwnedResponseScheduler) void {
        var handled: usize = 0;
        while (handled < self.count) : (handled += 1) {
            const req = self.request_ch.receive() orelse return;
            const outcome: struct { success: bool, body: []const u8 } = switch (req.instruction) {
                .get => |args| if (std.mem.eql(u8, args.identifier, "missing"))
                    .{ .success = false, .body = "failed get body" }
                else
                    .{ .success = true, .body = "planned 1" },
                .query => .{ .success = true, .body = "job.owned planned 1\n" },
                .remove => |args| if (std.mem.eql(u8, args.identifier, "missing"))
                    .{ .success = false, .body = "failed delete body" }
                else
                    .{ .success = true, .body = "ignored body" },
                .list_rules => .{ .success = true, .body = "rule.owned deploy.* shell\n" },
                else => .{ .success = true, .body = "ignored body" },
            };
            const body = self.allocator.dupe(u8, outcome.body) catch return;
            const message = self.allocator.dupe(u8, "owned diagnostic") catch {
                self.allocator.free(body);
                return;
            };
            self.router.route(.{
                .request = req,
                .success = outcome.success,
                .body = body,
                .error_message = message,
            });

            switch (req.instruction) {
                .set => |args| self.allocator.free(args.identifier),
                .rule_set => |args| {
                    self.allocator.free(args.identifier);
                    self.allocator.free(args.pattern);
                    self.allocator.free(args.runner.shell.command);
                },
                else => {},
            }
        }
    }
};

fn expect_http_response(response: []const u8, expected_status: []const u8, expected_body: []const u8) !void {
    const status_end = std.mem.indexOf(u8, response, "\r\n") orelse return error.TestUnexpectedResult;
    const body_start = (std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4;
    try std.testing.expectEqualStrings(expected_status, response[0..status_end]);
    try std.testing.expectEqualStrings(expected_body, response[body_start..]);
}

test "HTTP consumers release all response payloads and preserve wire responses" {
    const allocator = std.testing.allocator;
    var running = std.atomic.Value(bool).init(false);
    var request_ch = try Channel(query.Request).init(allocator, std.testing.io, 9);
    defer request_ch.deinit();
    var response_router = ResponseRouter.init(allocator, std.testing.io);
    defer response_router.deinit();
    var server = HttpServer.init(allocator, std.testing.io, "127.0.0.1:0", &running, &request_ch, &response_router, null);

    const scheduler = OwnedResponseScheduler{
        .allocator = allocator,
        .request_ch = &request_ch,
        .router = &response_router,
        .count = 9,
    };
    const scheduler_thread = try std.Thread.spawn(.{}, OwnedResponseScheduler.run, .{scheduler});
    defer scheduler_thread.join();
    defer request_ch.close();

    const cases = [_]struct { request: []const u8, status: []const u8, body: []const u8 }{
        .{ .request = "PUT /jobs/job.owned HTTP/1.1\r\ncontent-type: application/json\r\ncontent-length: 37\r\n\r\n{\"execution\": \"2099-12-31T23:59:59Z\"}", .status = "HTTP/1.1 200 OK", .body = "{\"id\":\"job.owned\",\"status\":\"planned\",\"execution\":4102444799000000000}" },
        .{ .request = "GET /jobs/job.owned HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "{\"id\":\"job.owned\",\"status\":\"planned\",\"execution\":1}" },
        .{ .request = "DELETE /jobs/job.owned HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 204 No Content", .body = "" },
        .{ .request = "GET /jobs?prefix=job HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "[{\"id\":\"job.owned\",\"status\":\"planned\",\"execution\":1}]" },
        .{ .request = "PUT /rules/rule.owned HTTP/1.1\r\ncontent-type: application/json\r\ncontent-length: 60\r\n\r\n{\"pattern\":\"deploy.*\",\"runner\":\"shell\",\"args\":[\"/bin/true\"]}", .status = "HTTP/1.1 200 OK", .body = "{\"id\":\"rule.owned\",\"pattern\":\"deploy.*\",\"runner\":\"shell\"}" },
        .{ .request = "GET /rules HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 200 OK", .body = "[{\"id\":\"rule.owned\",\"pattern\":\"deploy.*\",\"runner\":\"shell\"}]" },
        .{ .request = "DELETE /rules/rule.owned HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 204 No Content", .body = "" },
        .{ .request = "GET /jobs/missing HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 404 Not Found", .body = "{\"error\":\"not found\"}" },
        .{ .request = "DELETE /jobs/missing HTTP/1.1\r\nhost: localhost\r\n\r\n", .status = "HTTP/1.1 404 Not Found", .body = "{\"error\":\"not found\"}" },
    };

    for (cases) |case| {
        const pair = try make_socket_pair();
        defer pair.write_stream.close(std.testing.io);
        const written = std.os.linux.write(pair.write_stream.socket.handle, case.request.ptr, case.request.len);
        try std.testing.expectEqual(case.request.len, written);

        const dummy_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
        const read_stream = std.Io.net.Stream{ .socket = .{ .handle = pair.read_fd, .address = dummy_addr } };
        server.handle_connection(std.testing.io, read_stream);

        var response_buf: [1024]u8 = undefined;
        const response_len = try std.posix.read(pair.write_stream.socket.handle, &response_buf);
        try expect_http_response(response_buf[0..response_len], case.status, case.body);
    }
}
