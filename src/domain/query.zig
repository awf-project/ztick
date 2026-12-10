const std = @import("std");
const instruction = @import("instruction.zig");

pub const Client = u128;

pub const Request = struct {
    client: Client,
    identifier: []const u8,
    instruction: instruction.Instruction,
};

pub const ResponseError = enum {
    not_found,
    auth_required,
    auth_failed,
    auth_denied,
    invalid_args,
    internal,
};

pub const Response = struct {
    request: Request,
    success: bool,
    body: ?[]const u8 = null,
    error_code: ?ResponseError = null,
    error_message: ?[]const u8 = null,

    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        if (self.body) |body| allocator.free(body);
        if (self.error_message) |message| allocator.free(message);
    }
};

test "query request stores client identifier and instruction" {
    const req = Request{
        .client = 42,
        .identifier = "req-1",
        .instruction = .{ .set = .{ .identifier = "job.1", .execution = 1595586600_000000000 } },
    };
    try std.testing.expectEqual(@as(Client, 42), req.client);
    try std.testing.expectEqualStrings("req-1", req.identifier);
    try std.testing.expectEqualStrings("job.1", req.instruction.set.identifier);
}

test "query response links request and reports success" {
    const req = Request{
        .client = 1,
        .identifier = "req-1",
        .instruction = .{ .set = .{ .identifier = "job.1", .execution = 0 } },
    };
    const resp = Response{ .request = req, .success = true };
    try std.testing.expect(resp.success);
    try std.testing.expectEqual(@as(Client, 1), resp.request.client);
}

test "query response body defaults to null" {
    const req = Request{
        .client = 2,
        .identifier = "req-2",
        .instruction = .{ .set = .{ .identifier = "job.2", .execution = 0 } },
    };
    const resp = Response{ .request = req, .success = true };
    try std.testing.expectEqual(@as(?[]const u8, null), resp.body);
}

test "error code tag names match wire protocol" {
    try std.testing.expectEqualStrings("not_found", @tagName(ResponseError.not_found));
    try std.testing.expectEqualStrings("auth_required", @tagName(ResponseError.auth_required));
    try std.testing.expectEqualStrings("auth_failed", @tagName(ResponseError.auth_failed));
    try std.testing.expectEqualStrings("auth_denied", @tagName(ResponseError.auth_denied));
    try std.testing.expectEqualStrings("invalid_args", @tagName(ResponseError.invalid_args));
    try std.testing.expectEqualStrings("internal", @tagName(ResponseError.internal));
}

test "response error fields default to null" {
    const req = Request{
        .client = 10,
        .identifier = "req-10",
        .instruction = .{ .set = .{ .identifier = "job.10", .execution = 0 } },
    };
    const resp = Response{ .request = req, .success = false };
    try std.testing.expectEqual(@as(?ResponseError, null), resp.error_code);
    try std.testing.expectEqual(@as(?[]const u8, null), resp.error_message);
}

test "response carries error code and message" {
    const req = Request{
        .client = 11,
        .identifier = "req-11",
        .instruction = .{ .set = .{ .identifier = "job.11", .execution = 0 } },
    };
    const resp = Response{
        .request = req,
        .success = false,
        .error_code = .not_found,
        .error_message = "job \"x\" does not exist",
    };
    try std.testing.expectEqual(ResponseError.not_found, resp.error_code.?);
    try std.testing.expectEqualStrings("job \"x\" does not exist", resp.error_message.?);
}

test "query response body carries job data for get responses" {
    const req = Request{
        .client = 3,
        .identifier = "req-3",
        .instruction = .{ .get = .{ .identifier = "job.3" } },
    };
    const resp = Response{ .request = req, .success = true, .body = "planned 1595586600000000000" };
    try std.testing.expect(resp.success);
    try std.testing.expectEqualStrings("planned 1595586600000000000", resp.body.?);
}

test "response cleanup releases body and error message payloads" {
    const allocator = std.testing.allocator;
    const resp = Response{
        .request = .{
            .client = 4,
            .identifier = "req-4",
            .instruction = .{ .get = .{ .identifier = "job.4" } },
        },
        .success = false,
        .body = try allocator.dupe(u8, "body"),
        .error_message = try allocator.dupe(u8, "error"),
    };
    resp.deinit(allocator);
}
