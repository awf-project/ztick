const std = @import("std");
const domain = @import("../domain.zig");
const protocol = @import("protocol.zig");

pub const ServerError = struct {
    code: domain.query.ResponseError,
    message: ?[]u8,
};

pub const SuccessResponse = struct {
    rows: std.ArrayListUnmanaged([]u8),
};

pub const Response = union(enum) {
    success: SuccessResponse,
    server_error: ServerError,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .success => |*response| {
                for (response.rows.items) |row| allocator.free(row);
                response.rows.deinit(allocator);
            },
            .server_error => |*response| {
                if (response.message) |message| allocator.free(message);
            },
        }
    }
};

pub const TcpClientError = error{
    ConnectionFailed,
    AuthenticationFailed,
    WriteFailed,
    ReadFailed,
    Timeout,
    MalformedResponse,
    MismatchedRequestId,
    IncompleteResponse,
};

const Io = std.Io;
const Stream = Io.net.Stream;
const Allocator = std.mem.Allocator;
const Instruction = domain.instruction.Instruction;
const ClientError = TcpClientError || Allocator.Error;

pub const TcpClient = struct {
    allocator: Allocator,
    io: Io,
    stream: ?Stream,
    authenticated: bool = false,
    read_buffer: [read_buffer_size]u8 = undefined,
    write_buffer: [write_buffer_size]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub const read_buffer_size = 8 * 1024;
    pub const write_buffer_size = 8 * 1024;
    pub const deadline_ns = 5 * std.time.ns_per_s;
    pub const max_frame = 64 * 1024;
    pub const max_response = 16 * 1024 * 1024;
    // handle_connection buffers one complete incoming command.
    const max_request = 4096;

    fn deadline(io: Io) Io.Timeout {
        return .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromNanoseconds(deadline_ns) }) };
    }

    fn expired(io: Io, limit: Io.Timeout) bool {
        return limit.deadline.compare(.lte, .now(io, .awake));
    }

    fn dial(io: Io, host: []const u8, port: u16) error{ConnectionFailed}!Stream {
        const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
        const addr = Io.net.IpAddress.parse(host, port) catch {
            const name = Io.net.HostName.init(host) catch return error.ConnectionFailed;
            return name.connect(io, port, options) catch return error.ConnectionFailed;
        };
        return addr.connect(io, options) catch return error.ConnectionFailed;
    }

    pub fn connect(allocator: Allocator, io: Io, host: []const u8, port: u16) ClientError!TcpClient {
        // Threaded does not implement ConnectOptions.timeout. Include DNS in
        // the race and close a late successful connection on cancellation.
        const limit = deadline(io);
        const Result = union(enum) { connected: error{ConnectionFailed}!Stream, timer: Io.Cancelable!void };
        var results: [2]Result = undefined;
        var race = Io.Select(Result).init(io, &results);
        defer while (race.cancel()) |result| {
            if (result == .connected) {
                if (result.connected) |stream| stream.close(io) else |_| {}
            }
        };
        race.concurrent(.timer, Io.Timeout.sleep, .{ limit, io }) catch return error.ConnectionFailed;
        race.concurrent(.connected, dial, .{ io, host, port }) catch return error.ConnectionFailed;
        const result = race.await() catch return error.ConnectionFailed;
        if (result == .timer) return error.ConnectionFailed;
        const stream = try result.connected;
        errdefer stream.close(io);
        if (expired(io, limit)) return error.ConnectionFailed;
        return .{ .allocator = allocator, .io = io, .stream = stream };
    }

    pub fn deinit(self: *TcpClient) void {
        if (self.stream) |stream| stream.close(self.io);
        self.stream = null;
        self.authenticated = false;
    }

    fn write(self: *TcpClient, bytes: []const u8, limit: Io.Timeout) TcpClientError!void {
        const stream = self.stream orelse return error.WriteFailed;
        var remaining = bytes;
        while (remaining.len != 0) {
            if (expired(self.io, limit)) return error.Timeout;
            const result = self.io.operateTimeout(.{ .net_write = .{
                .socket_handle = stream.socket.handle,
                .data = &.{remaining},
            } }, limit) catch |err| return if (err == error.Timeout) error.Timeout else error.WriteFailed;
            const n = result.net_write catch return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            remaining = remaining[n..];
        }
    }

    // Includes LF in the frame and aggregate limits. Keep unread bytes for
    // the next line, including when several rows arrive in one syscall.
    fn read_line(self: *TcpClient, frame: []u8, budget: *usize, limit: Io.Timeout) TcpClientError![]const u8 {
        const stream = self.stream orelse return error.ReadFailed;
        var used: usize = 0;
        while (true) {
            if (expired(self.io, limit)) return error.Timeout;
            if (self.start == self.end) {
                var buffers = [_][]u8{&self.read_buffer};
                const result = self.io.operateTimeout(.{ .net_read = .{
                    .socket_handle = stream.socket.handle,
                    .data = &buffers,
                } }, limit) catch |err| return if (err == error.Timeout) error.Timeout else error.ReadFailed;
                self.end = (result.net_read catch return error.ReadFailed).data_len;
                self.start = 0;
                if (self.end == 0) return error.IncompleteResponse;
                if (expired(self.io, limit)) return error.Timeout;
            }
            const data = self.read_buffer[self.start..self.end];
            const lf = std.mem.indexOfScalar(u8, data, '\n');
            const n = if (lf) |i| i + 1 else data.len;
            if (n > frame.len - used or n > budget.*) return error.MalformedResponse;
            @memcpy(frame[used..][0..n], data[0..n]);
            self.start += n;
            used += n;
            budget.* -= n;
            if (lf != null) return frame[0..used];
            if (used == frame.len or budget.* == 0) return error.MalformedResponse;
        }
    }

    pub fn authenticate(self: *TcpClient, token: ?[]const u8) TcpClientError!void {
        if (self.stream == null) return error.AuthenticationFailed;
        errdefer self.deinit();
        if (token) |secret| {
            const limit = deadline(self.io);
            defer std.crypto.secureZero(u8, &self.write_buffer);
            defer std.crypto.secureZero(u8, &self.read_buffer);
            var line: std.ArrayListUnmanaged(u8) = .initBuffer(self.write_buffer[0..max_request]);
            line.appendSlice(Allocator.failing, "AUTH") catch return error.AuthenticationFailed;
            append_token(&line, Allocator.failing, secret) catch return error.AuthenticationFailed;
            line.append(Allocator.failing, '\n') catch return error.AuthenticationFailed;
            self.write(line.items, limit) catch return error.AuthenticationFailed;
            var reply: [3]u8 = undefined;
            var budget: usize = reply.len;
            const response = self.read_line(&reply, &budget, limit) catch return error.AuthenticationFailed;
            if (!std.mem.eql(u8, response, "OK\n") or self.start != self.end) return error.AuthenticationFailed;
        }
        self.authenticated = true;
    }

    pub fn execute(self: *TcpClient, request_id: []const u8, instruction: Instruction) ClientError!Response {
        if (!self.authenticated) return error.AuthenticationFailed;
        if (request_id.len == 0) return error.MalformedResponse;
        const request = encode_request(self.allocator, request_id, instruction) catch |err| switch (err) {
            error.InvalidToken => return error.MalformedResponse,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.allocator.free(request);
        if (request.len > max_request) return error.MalformedResponse;
        const limit = deadline(self.io);
        errdefer self.deinit();
        try self.write(request, limit);
        const multiline = switch (instruction) {
            .query, .list_rules, .stat => true,
            else => false,
        };
        var response = Response{ .success = .{ .rows = .empty } };
        errdefer response.deinit(self.allocator);
        var frame: [max_frame]u8 = undefined;
        var budget: usize = max_response;
        while (true) {
            const line = try self.read_line(&frame, &budget, limit);
            if (std.mem.eql(u8, line, "ERROR auth_required\n")) return error.AuthenticationFailed;
            // The server echoes the decoded ID verbatim, without quoting it.
            if (line.len <= 1 or line[0] == ' ' or std.mem.indexOfScalar(u8, line, '\r') != null) return error.MalformedResponse;
            if (!std.mem.startsWith(u8, line, request_id) or line[request_id.len] != ' ') {
                if (std.mem.indexOfScalar(u8, line, ' ') == null) return error.MalformedResponse;
                return error.MismatchedRequestId;
            }
            const payload = line[request_id.len + 1 .. line.len - 1];
            if (payload.len == 0 or payload[0] == ' ') return error.MalformedResponse;
            if (std.mem.eql(u8, payload, "ERROR")) return error.MalformedResponse;
            if (std.mem.startsWith(u8, payload, "ERROR ")) {
                const failure = try parse_failure(self.allocator, line[request_id.len + 1 + "ERROR ".len ..]);
                response.deinit(self.allocator);
                return .{ .server_error = failure };
            }
            if (std.mem.eql(u8, payload, "OK")) return response;
            const body = if (multiline) payload else blk: {
                if (!std.mem.startsWith(u8, payload, "OK ") or payload.len == 3) return error.MalformedResponse;
                break :blk payload[3..];
            };
            const rows = &response.success.rows;
            try rows.ensureUnusedCapacity(self.allocator, 1);
            rows.appendAssumeCapacity(try self.allocator.dupe(u8, body));
            if (!multiline) return response;
            if (budget == 0) return error.MalformedResponse;
        }
    }
};

fn parse_failure(allocator: Allocator, line: []const u8) ClientError!ServerError {
    const text = line[0 .. line.len - 1];
    const split = std.mem.indexOfScalar(u8, text, ' ') orelse text.len;
    const code = std.meta.stringToEnum(domain.query.ResponseError, text[0..split]) orelse return error.MalformedResponse;
    if (split == text.len) return .{ .code = code, .message = null };
    const message = text[split + 1 ..];
    if (message.len == 0) return error.MalformedResponse;
    // Native messages may contain embedded quotes, e.g. job "x" does not exist.
    if (message[0] == '"') {
        const parsed = protocol.parser.parse(allocator, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MalformedResponse,
        };
        defer parsed.deinit(allocator);
        if (parsed.args.len != 1) return error.MalformedResponse;
        return .{ .code = code, .message = try allocator.dupe(u8, parsed.args[0]) };
    }
    return .{ .code = code, .message = try allocator.dupe(u8, message) };
}

pub const EncodeRequestError = std.mem.Allocator.Error || error{InvalidToken};

pub fn encode_request(
    allocator: std.mem.Allocator,
    request_id: []const u8,
    instruction: domain.instruction.Instruction,
) EncodeRequestError![]u8 {
    var encoded: std.ArrayListUnmanaged(u8) = .empty;
    errdefer encoded.deinit(allocator);

    try append_token(&encoded, allocator, request_id);
    switch (instruction) {
        .set => |set| {
            try append_literal(&encoded, allocator, "SET");
            try append_token(&encoded, allocator, set.identifier);
            const execution = try std.fmt.allocPrint(allocator, "{d}", .{set.execution});
            defer allocator.free(execution);
            try append_token(&encoded, allocator, execution);
        },
        .get => |get| {
            try append_literal(&encoded, allocator, "GET");
            try append_token(&encoded, allocator, get.identifier);
        },
        .remove => |remove| {
            try append_literal(&encoded, allocator, "REMOVE");
            try append_token(&encoded, allocator, remove.identifier);
        },
        .query => |query| {
            try append_literal(&encoded, allocator, "QUERY");
            try append_token(&encoded, allocator, query.pattern);
        },
        .remove_rule => |remove_rule| {
            try append_literal(&encoded, allocator, "REMOVERULE");
            try append_token(&encoded, allocator, remove_rule.identifier);
        },
        .list_rules => try append_literal(&encoded, allocator, "LISTRULES"),
        .stat => try append_literal(&encoded, allocator, "STAT"),
        .rule_set => |rule| {
            try append_literal(&encoded, allocator, "RULE");
            try append_literal(&encoded, allocator, "SET");
            try append_token(&encoded, allocator, rule.identifier);
            try append_token(&encoded, allocator, rule.pattern);
            switch (rule.runner) {
                .shell => |shell| {
                    try append_literal(&encoded, allocator, "shell");
                    try append_token(&encoded, allocator, shell.command);
                },
                .amqp => |amqp| {
                    try append_literal(&encoded, allocator, "amqp");
                    try append_token(&encoded, allocator, amqp.dsn);
                    try append_token(&encoded, allocator, amqp.exchange);
                    try append_token(&encoded, allocator, amqp.routing_key);
                },
                .redis => |redis| {
                    try append_literal(&encoded, allocator, "redis");
                    try append_token(&encoded, allocator, redis.url);
                    try append_token(&encoded, allocator, redis.command);
                    try append_token(&encoded, allocator, redis.key);
                },
                .direct => |direct| {
                    try append_literal(&encoded, allocator, "direct");
                    try append_token(&encoded, allocator, direct.executable);
                    for (direct.args) |arg| try append_token(&encoded, allocator, arg);
                },
                .awf => |awf| {
                    try append_literal(&encoded, allocator, "awf");
                    try append_token(&encoded, allocator, awf.workflow);
                    for (awf.inputs) |input| {
                        try append_literal(&encoded, allocator, "--input");
                        try append_token(&encoded, allocator, input);
                    }
                },
                .http => |http| {
                    try append_literal(&encoded, allocator, "http");
                    try append_token(&encoded, allocator, http.method);
                    try append_token(&encoded, allocator, http.url);
                },
            }
        },
    }
    try encoded.append(allocator, '\n');
    return encoded.toOwnedSlice(allocator);
}

fn append_literal(encoded: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, literal: []const u8) std.mem.Allocator.Error!void {
    try encoded.append(allocator, ' ');
    try encoded.appendSlice(allocator, literal);
}

fn append_token(encoded: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, token: []const u8) EncodeRequestError!void {
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidToken;
    if (encoded.items.len != 0) try encoded.append(allocator, ' ');

    const quoted = token.len == 0 or std.mem.indexOfAny(u8, token, " \\\"") != null;
    if (!quoted) {
        try encoded.appendSlice(allocator, token);
        return;
    }

    try encoded.append(allocator, '"');
    for (token) |byte| {
        if (byte == '"' or byte == '\\') try encoded.append(allocator, '\\');
        try encoded.append(allocator, byte);
    }
    try encoded.append(allocator, '"');
}

fn expect_encoded_request(
    expected: []const u8,
    instruction: domain.instruction.Instruction,
    expected_args: []const []const u8,
) !void {
    const allocator = std.testing.allocator;
    const encoded = try encode_request(allocator, "request id", instruction);
    defer allocator.free(encoded);

    try std.testing.expectEqualStrings(expected, encoded);

    const parsed = try protocol.parser.parse(allocator, encoded);
    defer parsed.deinit(allocator);
    try std.testing.expectEqualStrings("request id", parsed.command);
    try std.testing.expectEqual(expected_args.len, parsed.args.len);
    for (expected_args, parsed.args) |expected_arg, actual_arg| {
        try std.testing.expectEqualStrings(expected_arg, actual_arg);
    }
}

fn encode_request_with_allocation_failures(allocator: std.mem.Allocator) !void {
    const args = [_][]const u8{ "argument with spaces", "quoted\"argument", "slash\\argument" };
    const encoded = try encode_request(allocator, "allocation-check", .{ .rule_set = .{
        .identifier = "rule id",
        .pattern = "",
        .runner = .{ .direct = .{ .executable = "/bin/example", .args = &args } },
    } });
    defer allocator.free(encoded);
}

fn make_owned_response_rows(allocator: std.mem.Allocator) !std.ArrayListUnmanaged([]u8) {
    var rows: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
    }
    const first = try allocator.dupe(u8, "first row");
    rows.append(allocator, first) catch |err| {
        allocator.free(first);
        return err;
    };
    const second = try allocator.dupe(u8, "second row");
    rows.append(allocator, second) catch |err| {
        allocator.free(second);
        return err;
    };
    return rows;
}

test "request encoder quotes and escapes protocol arguments" {
    try expect_encoded_request(
        "\"request id\" SET job.1 42\n",
        .{ .set = .{ .identifier = "job.1", .execution = 42 } },
        &.{ "SET", "job.1", "42" },
    );
    try expect_encoded_request("\"request id\" GET job.1\n", .{ .get = .{ .identifier = "job.1" } }, &.{ "GET", "job.1" });
    try expect_encoded_request("\"request id\" REMOVE \"job \\\"quoted\\\"\\\\path\"\n", .{ .remove = .{ .identifier = "job \"quoted\"\\path" } }, &.{ "REMOVE", "job \"quoted\"\\path" });
    try expect_encoded_request("\"request id\" QUERY \"\"\n", .{ .query = .{ .pattern = "" } }, &.{ "QUERY", "" });
    try expect_encoded_request("\"request id\" REMOVERULE old-rule\n", .{ .remove_rule = .{ .identifier = "old-rule" } }, &.{ "REMOVERULE", "old-rule" });
    try expect_encoded_request("\"request id\" LISTRULES\n", .{ .list_rules = .{} }, &.{"LISTRULES"});
    try expect_encoded_request("\"request id\" STAT\n", .{ .stat = .{} }, &.{"STAT"});

    try expect_encoded_request("\"request id\" RULE SET shell-rule backup.* shell \"echo ready\"\n", .{ .rule_set = .{
        .identifier = "shell-rule",
        .pattern = "backup.*",
        .runner = .{ .shell = .{ .command = "echo ready" } },
    } }, &.{ "RULE", "SET", "shell-rule", "backup.*", "shell", "echo ready" });
    try expect_encoded_request("\"request id\" RULE SET amqp-rule events.* amqp amqp://guest@localhost exchange routing-key\n", .{ .rule_set = .{
        .identifier = "amqp-rule",
        .pattern = "events.*",
        .runner = .{ .amqp = .{ .dsn = "amqp://guest@localhost", .exchange = "exchange", .routing_key = "routing-key" } },
    } }, &.{ "RULE", "SET", "amqp-rule", "events.*", "amqp", "amqp://guest@localhost", "exchange", "routing-key" });
    try expect_encoded_request("\"request id\" RULE SET redis-rule cache.* redis redis://localhost PUBLISH events\n", .{ .rule_set = .{
        .identifier = "redis-rule",
        .pattern = "cache.*",
        .runner = .{ .redis = .{ .url = "redis://localhost", .command = "PUBLISH", .key = "events" } },
    } }, &.{ "RULE", "SET", "redis-rule", "cache.*", "redis", "redis://localhost", "PUBLISH", "events" });

    const direct_args = [_][]const u8{ "hello world", "quote\"and\\slash" };
    try expect_encoded_request("\"request id\" RULE SET direct-rule exec.* direct /bin/echo \"hello world\" \"quote\\\"and\\\\slash\"\n", .{ .rule_set = .{
        .identifier = "direct-rule",
        .pattern = "exec.*",
        .runner = .{ .direct = .{ .executable = "/bin/echo", .args = &direct_args } },
    } }, &.{ "RULE", "SET", "direct-rule", "exec.*", "direct", "/bin/echo", "hello world", "quote\"and\\slash" });

    const awf_inputs = [_][]const u8{ "target=main branch", "force=true" };
    try expect_encoded_request("\"request id\" RULE SET awf-rule workflow.* awf deploy --input \"target=main branch\" --input force=true\n", .{ .rule_set = .{
        .identifier = "awf-rule",
        .pattern = "workflow.*",
        .runner = .{ .awf = .{ .workflow = "deploy", .inputs = &awf_inputs } },
    } }, &.{ "RULE", "SET", "awf-rule", "workflow.*", "awf", "deploy", "--input", "target=main branch", "--input", "force=true" });
    try expect_encoded_request("\"request id\" RULE SET http-rule web.* http POST https://example.test/hook\n", .{ .rule_set = .{
        .identifier = "http-rule",
        .pattern = "web.*",
        .runner = .{ .http = .{ .method = "POST", .url = "https://example.test/hook" } },
    } }, &.{ "RULE", "SET", "http-rule", "web.*", "http", "POST", "https://example.test/hook" });

    const allocator = std.testing.allocator;
    const get = try encode_request(allocator, "r1", .{ .get = .{ .identifier = "job.1" } });
    defer allocator.free(get);
    try std.testing.expectEqualStrings("r1 GET job.1\n", get);
    const query = try encode_request(allocator, "r2", .{ .query = .{ .pattern = "" } });
    defer allocator.free(query);
    try std.testing.expectEqualStrings("r2 QUERY \"\"\n", query);

    try std.testing.checkAllAllocationFailures(allocator, encode_request_with_allocation_failures, .{});
}

test "request encoder rejects line breaks in protocol tokens" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(
        error.InvalidToken,
        encode_request(allocator, "r1", .{ .get = .{ .identifier = "victim\nx STAT" } }),
    );
    try std.testing.expectError(
        error.InvalidToken,
        encode_request(allocator, "r1\rforged", .{ .stat = .{} }),
    );
}

test "owned client responses release rows and server diagnostics" {
    const allocator = std.testing.allocator;

    var success = Response{ .success = .{ .rows = try make_owned_response_rows(allocator) } };
    success.deinit(allocator);

    const codes = [_]domain.query.ResponseError{
        .not_found,
        .auth_required,
        .auth_failed,
        .auth_denied,
        .invalid_args,
        .internal,
    };
    for (codes) |code| {
        var response = Response{ .server_error = .{
            .code = code,
            .message = try allocator.dupe(u8, @tagName(code)),
        } };
        try std.testing.expectEqual(code, response.server_error.code);
        response.deinit(allocator);
    }

    var without_message = Response{ .server_error = .{ .code = .internal, .message = null } };
    without_message.deinit(allocator);

    const transport_error: TcpClientError = error.MalformedResponse;
    try std.testing.expectEqual(error.MalformedResponse, transport_error);
}

const testing = std.testing;

test "client maps connection setup failures and closes partial streams" {
    const Fail = struct {
        var clock_calls: usize = 0;
        var closes: usize = 0;

        fn late_clock(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            clock_calls += 1;
            return clock.now(testing.io).addDuration(.fromNanoseconds(if (clock_calls == 1) 0 else TcpClient.deadline_ns));
        }
        fn close(ctx: ?*anyopaque, sockets: []const Io.net.Socket) void {
            closes += sockets.len;
            testing.io.vtable.netClose(ctx, sockets);
        }

        fn lookup(_: ?*anyopaque, _: Io.net.HostName, queue: *Io.Queue(Io.net.HostName.LookupResult), _: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
            queue.close(testing.io);
            return error.UnknownHostName;
        }
        fn socket(_: ?*anyopaque, _: *const Io.net.IpAddress, _: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
            return error.ProcessFdQuotaExceeded;
        }
        fn refused(_: ?*anyopaque, _: *const Io.net.IpAddress, _: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
            return error.ConnectionRefused;
        }
    };
    var io = testing.io;
    var table = io.vtable.*;
    io.vtable = &table;
    table.netLookup = Fail.lookup;
    try testing.expectError(error.ConnectionFailed, TcpClient.connect(testing.allocator, io, "missing.test", 5678));
    table.netConnectIp = Fail.socket;
    try testing.expectError(error.ConnectionFailed, TcpClient.connect(testing.allocator, io, "127.0.0.1", 5678));
    table.netConnectIp = Fail.refused;
    try testing.expectError(error.ConnectionFailed, TcpClient.connect(testing.allocator, io, "127.0.0.1", 5678));
    // A real socket acquired just as the connection deadline expires.
    const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{});
    defer server.deinit(testing.io);
    table.netConnectIp = testing.io.vtable.netConnectIp;
    table.now = Fail.late_clock;
    table.netClose = Fail.close;
    Fail.clock_calls = 0;
    Fail.closes = 0;
    try testing.expectError(error.ConnectionFailed, TcpClient.connect(testing.allocator, io, "127.0.0.1", server.socket.address.getPort()));
    try testing.expectEqual(1, Fail.closes);

    var fixture: SocketFixture = .{};
    var client = try fixture.open();
    defer fixture.peer.close(testing.io);
    defer client.deinit();
    fixture.fail_read = true;
    try testing.expectError(error.AuthenticationFailed, client.authenticate("example"));
    client.deinit();
    try testing.expectEqual(1, fixture.closes);
}

// A real loopback stream with controllable short reads and fault injection
// at the std.Io operation boundary. The peer always uses the unmodified I/O.
const SocketFixture = struct {
    table: Io.VTable = undefined,
    peer: Stream = undefined,
    counter: testing.FailingAllocator = .init(testing.allocator, .{}),
    fragment: usize = TcpClient.read_buffer_size,
    reads: usize = 0,
    writes: usize = 0,
    closes: usize = 0,
    syscall_allocations: usize = 0,
    fail_read: bool = false,
    fail_write: bool = false,
    timeout: bool = false,
    elapsed: i96 = 0,
    tick: i96 = 0,

    fn open(self: *SocketFixture) !TcpClient {
        const io = testing.io;
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        var client = try TcpClient.connect(self.counter.allocator(), io, "127.0.0.1", server.socket.address.getPort());
        errdefer client.deinit();
        self.peer = try server.accept(io);
        self.table = io.vtable.*;
        self.table.batchAwaitConcurrent = operate;
        self.table.netClose = close;
        self.table.now = now;
        client.io = .{ .vtable = &self.table, .userdata = self };
        return client;
    }

    fn send(self: *SocketFixture, bytes: []const u8) !void {
        var writer = self.peer.writer(testing.io, &.{});
        try writer.interface.writeAll(bytes);
    }

    fn send_full_response(self: *SocketFixture, extra: usize) !void {
        var row: [TcpClient.max_frame]u8 = @splat('x');
        @memcpy(row[0..2], "r ");
        row[row.len - 1] = '\n';
        for (0..TcpClient.max_response / row.len - 1) |_| try self.send(&row);
        const terminal = "r OK\n";
        const last_len = row.len - terminal.len + extra;
        row[last_len - 1] = '\n';
        try self.send(row[0..last_len]);
        try self.send(terminal);
    }

    fn receive(self: *SocketFixture, expected: []const u8) !void {
        var buf: [128]u8 = undefined;
        var reader = self.peer.reader(testing.io, &buf);
        try testing.expect(std.mem.eql(u8, expected, try reader.interface.take(expected.len)));
    }

    fn now(ctx: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        const self: *SocketFixture = @ptrCast(@alignCast(ctx));
        return clock.now(testing.io).addDuration(.fromNanoseconds(self.elapsed));
    }

    fn close(ctx: ?*anyopaque, sockets: []const Io.net.Socket) void {
        const self: *SocketFixture = @ptrCast(@alignCast(ctx));
        self.closes += sockets.len;
        testing.io.vtable.netClose(testing.io.userdata, sockets);
    }

    fn operate(ctx: ?*anyopaque, batch: *Io.Batch, limit: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
        const self: *SocketFixture = @ptrCast(@alignCast(ctx));
        const before = self.counter.allocations;
        defer self.syscall_allocations += self.counter.allocations - before;
        switch (batch.storage[0].submission.operation) {
            .net_read => |read| {
                self.reads += 1;
                if (self.fail_read) return error.Canceled;
                if (self.timeout) return error.Timeout;
                self.elapsed += self.tick;
                read.data[0] = read.data[0][0..@min(read.data[0].len, self.fragment)];
            },
            .net_write => {
                self.writes += 1;
                if (self.fail_write) return error.Canceled;
            },
            else => unreachable,
        }
        try testing.io.vtable.batchAwaitConcurrent(testing.io.userdata, batch, limit);
    }
};

const get_job: Instruction = .{ .get = .{ .identifier = "job" } };
const query_jobs: Instruction = .{ .query = .{ .pattern = "" } };

test "client authenticates before sending a command" {
    for ([_]?[]const u8{ null, "example" }) |token| {
        var fixture: SocketFixture = .{ .fragment = 1 };
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try testing.expectError(error.AuthenticationFailed, client.execute("r", get_job));
        try testing.expectEqual(0, fixture.writes);
        if (token != null) try fixture.send("OK\n");
        try client.authenticate(token);
        if (token != null) try fixture.receive("AUTH example\n") else try testing.expectEqual(0, fixture.writes);
        try fixture.send("r OK job planned 42\n");
        var result = try client.execute("r", get_job);
        defer result.deinit(client.allocator);
        try fixture.receive("r GET job\n");
        try testing.expectEqualStrings("job planned 42", result.success.rows.items[0]);
    }
    for ([_][]const u8{ "ERROR auth_failed\n", "OK extra\n", "OK\r\n", "O", "" }) |reply| {
        var fixture: SocketFixture = .{};
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try fixture.send(reply);
        if (reply.len == 1) try fixture.peer.shutdown(testing.io, .send);
        fixture.timeout = reply.len == 0;
        try testing.expectError(error.AuthenticationFailed, client.authenticate("example"));
        try testing.expectError(error.AuthenticationFailed, client.execute("r", get_job));
        try testing.expectEqual(1, fixture.writes);
        try testing.expectEqual(1, fixture.closes);
    }
}

test "client redacts authentication material from diagnostics" {
    const secret = "sample-secret";
    var fixture: SocketFixture = .{};
    var client = try fixture.open();
    defer fixture.peer.close(testing.io);
    defer client.deinit();
    try fixture.send("ERROR " ++ secret ++ "\n");
    const result = client.authenticate(secret);
    try testing.expectError(error.AuthenticationFailed, result);
    try testing.expect(std.mem.allEqual(u8, &client.write_buffer, 0));
    try testing.expect(std.mem.allEqual(u8, &client.read_buffer, 0));
    var buf: [64]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    result catch |err| try writer.print("{t}", .{err});
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), secret) == null);
}

test "client authentication reuses fixed buffers across repeated handshakes" {
    var fixture: SocketFixture = .{};
    var client = try fixture.open();
    defer fixture.peer.close(testing.io);
    defer client.deinit();
    const count = 100;
    errdefer std.debug.print("handshakes={d}\n", .{count});
    fixture.counter.allocations = 0;
    for (0..count) |_| {
        try fixture.send("OK\n");
        try client.authenticate("example");
        try fixture.receive("AUTH example\n");
    }
    try testing.expect(fixture.reads >= count and fixture.writes >= count);
    try testing.expectEqual(0, fixture.syscall_allocations);
    try testing.expectEqual(0, fixture.counter.allocations);
}

test "client collects correlated multiline responses across partial reads" {
    const reply = "r one planned 1\nr two planned 2\nr OK\n";
    for (1..reply.len + 1) |size| {
        var fixture: SocketFixture = .{ .fragment = size };
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        try fixture.send(reply);
        var response = try client.execute("r", query_jobs);
        defer response.deinit(client.allocator);
        try fixture.receive("r QUERY \"\"\n");
        client.deinit();
        const rows = response.success.rows.items;
        try testing.expectEqual(2, rows.len);
        try testing.expectEqualStrings("one planned 1", rows[0]);
        try testing.expectEqualStrings("two planned 2", rows[1]);
    }
    var fixture: SocketFixture = .{};
    var client = try fixture.open();
    defer fixture.peer.close(testing.io);
    defer client.deinit();
    try client.authenticate(null);
    for ([_]Instruction{ query_jobs, .{ .list_rules = .{} }, .{ .stat = .{} }, .{ .remove = .{ .identifier = "job" } } }) |instruction| {
        try fixture.send("r OK\n");
        var response = try client.execute("r", instruction);
        defer response.deinit(client.allocator);
        try testing.expectEqual(0, response.success.rows.items.len);
    }
}

test "client rejects malformed incomplete and mismatched responses" {
    for ([_]struct { bytes: []const u8, expected: TcpClientError, instruction: Instruction = query_jobs }{
        .{ .bytes = "r row\nother row\nr OK\n", .expected = error.MismatchedRequestId },
        .{ .bytes = "r row\nr2 OK\n", .expected = error.MismatchedRequestId },
        .{ .bytes = "z ERROR internal\n", .expected = error.MismatchedRequestId },
        .{ .bytes = "r row\nr OK", .expected = error.IncompleteResponse },
        .{ .bytes = "r row\n", .expected = error.IncompleteResponse },
        .{ .bytes = "r ERROR other\n", .expected = error.MalformedResponse },
        .{ .bytes = "r ERROR\n", .expected = error.MalformedResponse },
        .{ .bytes = "r ERROR internal \"unfinished\n", .expected = error.MalformedResponse },
        .{ .bytes = "r \n", .expected = error.MalformedResponse },
        .{ .bytes = "OK\n", .expected = error.MalformedResponse },
        .{ .bytes = "r WHAT\n", .expected = error.MalformedResponse, .instruction = get_job },
    }) |case| {
        var fixture: SocketFixture = .{};
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        try fixture.send(case.bytes);
        try fixture.peer.shutdown(testing.io, .send);
        try testing.expectError(case.expected, client.execute("r", case.instruction));
        try testing.expectEqual(1, fixture.closes);
    }
    for ([_]TcpClientError{ error.ReadFailed, error.WriteFailed, error.Timeout }) |expected| {
        var fixture: SocketFixture = .{
            .fail_read = expected == error.ReadFailed,
            .fail_write = expected == error.WriteFailed,
            .fragment = 6,
            .tick = 2 * std.time.ns_per_s,
        };
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        try fixture.send("r row\nr row\nr OK\n");
        try testing.expectError(expected, client.execute("r", query_jobs));
        try testing.expectEqual(1, fixture.closes);
    }
}

test "client preserves server error code and message" {
    inline for (comptime std.meta.tags(domain.query.ResponseError).*) |code| {
        var fixture: SocketFixture = .{ .fragment = 3 };
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        try fixture.send("r partial\nr ERROR " ++ @tagName(code) ++ "\n");
        var bare = try client.execute("r", query_jobs);
        defer bare.deinit(client.allocator);
        try testing.expectEqual(code, bare.server_error.code);
        try testing.expect(bare.server_error.message == null);
        try fixture.send("r ERROR " ++ @tagName(code) ++ " \"quoted message\"\n");
        var quoted = try client.execute("r", get_job);
        defer quoted.deinit(client.allocator);
        try fixture.send("r ERROR " ++ @tagName(code) ++ " job \"x\" does not exist\n");
        var native = try client.execute("r", get_job);
        defer native.deinit(client.allocator);
        client.deinit();
        try testing.expectEqual(code, native.server_error.code);
        try testing.expectEqualStrings("quoted message", quoted.server_error.message.?);
        try testing.expectEqualStrings("job \"x\" does not exist", native.server_error.message.?);
    }
}

test "client response collection bounds buffering across large fragmented results" {
    const row_count = 10_000;
    const row = "r item\n";
    try testing.expectEqual(64 * 1024, TcpClient.max_frame);
    try testing.expectEqual(16 * 1024 * 1024, TcpClient.max_response);
    for ([_]usize{ 37, 1024 }) |fragment| {
        var fixture: SocketFixture = .{ .fragment = fragment };
        errdefer std.debug.print("rows={d} fragment={d} reads={d}\n", .{ row_count, fragment, fixture.reads });
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        const rows: [row_count][row.len]u8 = @splat(row.*);
        try fixture.send(std.mem.asBytes(&rows));
        try fixture.send("r OK\n");
        var response = try client.execute("r", query_jobs);
        defer response.deinit(client.allocator);
        try testing.expectEqual(row_count, response.success.rows.items.len);
        for (response.success.rows.items) |item| try testing.expectEqualStrings("item", item);
        try testing.expect(fixture.reads >= row_count * row.len / fragment);
        try testing.expectEqual(0, fixture.syscall_allocations);
    }
    for (0..2) |extra| {
        var fixture: SocketFixture = .{};
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        var bytes: [TcpClient.max_frame + 1]u8 = @splat('x');
        @memcpy(bytes[0..5], "r OK ");
        bytes[TcpClient.max_frame - 1 + extra] = '\n';
        try fixture.send(bytes[0 .. TcpClient.max_frame + extra]);
        if (extra == 1) {
            try testing.expectError(error.MalformedResponse, client.execute("r", get_job));
        } else {
            var result = try client.execute("r", get_job);
            defer result.deinit(client.allocator);
            try testing.expectEqual(TcpClient.max_frame - 6, result.success.rows.items[0].len);
        }
    }
    for (0..2) |extra| {
        var fixture: SocketFixture = .{};
        var client = try fixture.open();
        defer fixture.peer.close(testing.io);
        defer client.deinit();
        try client.authenticate(null);
        var sender = try testing.io.concurrent(SocketFixture.send_full_response, .{ &fixture, extra });
        defer sender.cancel(testing.io) catch {};
        if (extra == 1) {
            try testing.expectError(error.MalformedResponse, client.execute("r", query_jobs));
        } else {
            var result = try client.execute("r", query_jobs);
            defer result.deinit(client.allocator);
            try testing.expectEqual(TcpClient.max_response / TcpClient.max_frame, result.success.rows.items.len);
        }
        try sender.await(testing.io);
    }
}

fn collect_with_allocation_failures(allocator: Allocator) !void {
    var fixture: SocketFixture = .{};
    var client = try fixture.open();
    defer fixture.peer.close(testing.io);
    defer client.deinit();
    client.allocator = allocator;
    try client.authenticate(null);
    try fixture.send("r first\nr second\nr ERROR internal \"example message\"\n");
    var response = try client.execute("r", query_jobs);
    defer response.deinit(allocator);
    try testing.expectEqualStrings("example message", response.server_error.message.?);
}

test "client releases partial rows and diagnostics on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, collect_with_allocation_failures, .{});
}
