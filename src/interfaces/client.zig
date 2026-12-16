const std = @import("std");
const domain = @import("../domain.zig");

pub const ClientDecodeError = error{
    MalformedJob,
    InvalidJobStatus,
    InvalidTimestamp,
    MalformedRule,
    UnknownRunner,
    MalformedStats,
    InvalidStatValue,
    MissingStatField,
    DuplicateStatField,
};

pub const RuleListRow = struct {
    identifier: []const u8,
    pattern: []const u8,
    runner: []const u8,
    arguments: []const u8,
};

pub const DecodedResult = union(enum) {
    mutation,
    health,
    job: domain.job.Job,
    jobs: std.ArrayListUnmanaged(domain.job.Job),
    rules: std.ArrayListUnmanaged(RuleListRow),
    status: domain.server_stats.ServerStats,

    pub fn deinit(self: *DecodedResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .mutation, .health => {},
            .job => |job| allocator.free(job.identifier),
            .jobs => |*jobs| {
                for (jobs.items) |job| allocator.free(job.identifier);
                jobs.deinit(allocator);
            },
            .rules => |*rules| {
                for (rules.items) |rule| deinit_rule(allocator, rule);
                rules.deinit(allocator);
            },
            .status => |stats| {
                allocator.free(stats.persistence);
                allocator.free(stats.compression);
            },
        }
    }
};

pub fn decode_job(
    allocator: std.mem.Allocator,
    row: []const u8,
    requested_id: ?[]const u8,
) (ClientDecodeError || std.mem.Allocator.Error)!domain.job.Job {
    const timestamp_separator = std.mem.lastIndexOfScalar(u8, row, ' ') orelse return error.MalformedJob;
    const prefix = row[0..timestamp_separator];
    const timestamp_text = row[timestamp_separator + 1 ..];
    const identifier_separator = std.mem.lastIndexOfScalar(u8, prefix, ' ');
    const identifier = if (requested_id) |id| blk: {
        if (identifier_separator != null) return error.MalformedJob;
        break :blk id;
    } else prefix[0 .. identifier_separator orelse return error.MalformedJob];
    const status_text = if (identifier_separator) |separator| prefix[separator + 1 ..] else prefix;
    if (identifier.len == 0 or status_text.len == 0 or timestamp_text.len == 0) return error.MalformedJob;

    const status: domain.job.JobStatus = if (std.mem.eql(u8, status_text, "planned"))
        .planned
    else if (std.mem.eql(u8, status_text, "triggered"))
        .triggered
    else if (std.mem.eql(u8, status_text, "executed"))
        .executed
    else if (std.mem.eql(u8, status_text, "failed"))
        .failed
    else
        return error.InvalidJobStatus;
    const execution = std.fmt.parseInt(i64, timestamp_text, 10) catch return error.InvalidTimestamp;
    return .{
        .identifier = try allocator.dupe(u8, identifier),
        .execution = execution,
        .status = status,
    };
}

pub fn decode_rule(
    allocator: std.mem.Allocator,
    row: []const u8,
) (ClientDecodeError || std.mem.Allocator.Error)!RuleListRow {
    const identifier_end = std.mem.indexOfScalar(u8, row, ' ') orelse return error.MalformedRule;
    const pattern_start = identifier_end + 1;
    const pattern_end = std.mem.indexOfScalarPos(u8, row, pattern_start, ' ') orelse return error.MalformedRule;
    const runner_start = pattern_end + 1;
    const runner_end = std.mem.indexOfScalarPos(u8, row, runner_start, ' ') orelse row.len;
    if (identifier_end == 0 or pattern_start == pattern_end or runner_start == runner_end) return error.MalformedRule;

    const runner = row[runner_start..runner_end];
    const known = [_][]const u8{ "shell", "amqp", "redis", "direct", "awf", "http" };
    for (known) |tag| {
        if (std.mem.eql(u8, runner, tag)) break;
    } else return error.UnknownRunner;

    const identifier = try allocator.dupe(u8, row[0..identifier_end]);
    errdefer allocator.free(identifier);
    const pattern = try allocator.dupe(u8, row[pattern_start..pattern_end]);
    errdefer allocator.free(pattern);
    const owned_runner = try allocator.dupe(u8, runner);
    errdefer allocator.free(owned_runner);
    const arguments = try allocator.dupe(u8, if (runner_end < row.len) row[runner_end + 1 ..] else "");
    return .{ .identifier = identifier, .pattern = pattern, .runner = owned_runner, .arguments = arguments };
}

pub fn decode_server_stats(
    allocator: std.mem.Allocator,
    rows: []const []const u8,
) (ClientDecodeError || std.mem.Allocator.Error)!domain.server_stats.ServerStats {
    var stats: domain.server_stats.ServerStats = undefined;
    var seen: u16 = 0;
    var persistence: ?[]const u8 = null;
    errdefer if (persistence) |value| allocator.free(value);
    var compression: ?[]const u8 = null;
    errdefer if (compression) |value| allocator.free(value);

    for (rows) |row| {
        const separator = std.mem.indexOfScalar(u8, row, ' ') orelse return error.MalformedStats;
        if (separator == 0 or separator + 1 >= row.len) return error.MalformedStats;
        const name = row[0..separator];
        const value = row[separator + 1 ..];
        const field: u4 = field_index(name) orelse return error.MalformedStats;
        const mask = @as(u16, 1) << field;
        if (seen & mask != 0) return error.DuplicateStatField;
        seen |= mask;
        switch (field) {
            0 => stats.uptime_ns = try parse_stat_int(i128, value),
            1 => stats.connections = try parse_stat_int(usize, value),
            2 => stats.jobs_total = try parse_stat_int(usize, value),
            3 => stats.jobs_planned = try parse_stat_int(usize, value),
            4 => stats.jobs_triggered = try parse_stat_int(usize, value),
            5 => stats.jobs_executed = try parse_stat_int(usize, value),
            6 => stats.jobs_failed = try parse_stat_int(usize, value),
            7 => stats.rules_total = try parse_stat_int(usize, value),
            8 => stats.executions_pending = try parse_stat_int(usize, value),
            9 => stats.executions_inflight = try parse_stat_int(usize, value),
            10 => {
                persistence = try allocator.dupe(u8, value);
                stats.persistence = persistence.?;
            },
            11 => {
                compression = try allocator.dupe(u8, value);
                stats.compression = compression.?;
            },
            12 => stats.auth_enabled = try parse_stat_bool(value),
            13 => stats.tls_enabled = try parse_stat_bool(value),
            14 => stats.framerate = try parse_stat_int(u16, value),
            else => return error.MalformedStats,
        }
    }
    if (seen != 0x7fff) return error.MissingStatField;
    return stats;
}

pub fn filter_rules_prefix(
    allocator: std.mem.Allocator,
    rules: *std.ArrayListUnmanaged(RuleListRow),
    prefix: ?[]const u8,
) void {
    const wanted = prefix orelse return;
    if (wanted.len == 0) return;
    var retained: usize = 0;
    for (rules.items) |rule| {
        if (std.mem.startsWith(u8, rule.identifier, wanted)) {
            rules.items[retained] = rule;
            retained += 1;
        } else {
            deinit_rule(allocator, rule);
        }
    }
    rules.items.len = retained;
}

pub fn render_text(writer: *std.Io.Writer, result: *const DecodedResult) std.Io.Writer.Error!void {
    switch (result.*) {
        .mutation => try writer.writeAll("RESULT\nOK\n"),
        .health => try writer.writeAll("RESULT\nHEALTHY\n"),
        .job => |job| {
            try writer.writeAll("ID STATUS TIMESTAMP_NS\n");
            try writer.print("{s} {s} {d}\n", .{ job.identifier, @tagName(job.status), job.execution });
        },
        .jobs => |jobs| {
            try writer.writeAll("ID STATUS TIMESTAMP_NS\n");
            for (jobs.items) |job| try writer.print("{s} {s} {d}\n", .{ job.identifier, @tagName(job.status), job.execution });
        },
        .rules => |rules| {
            try writer.writeAll("ID PATTERN RUNNER ARGUMENTS\n");
            for (rules.items) |rule| try writer.print("{s} {s} {s} {s}\n", .{ rule.identifier, rule.pattern, rule.runner, rule.arguments });
        },
        .status => |stats| try render_stats_text(writer, stats),
    }
}

pub fn render_json(writer: *std.Io.Writer, result: *const DecodedResult) std.Io.Writer.Error!void {
    var stringify: std.json.Stringify = .{ .writer = writer };
    switch (result.*) {
        .mutation => try stringify.write(.{ .result = "ok" }),
        .health => try stringify.write(.{ .result = "healthy" }),
        .job => |job| try stringify.write(json_job(job)),
        .jobs => |jobs| {
            try stringify.beginArray();
            for (jobs.items) |job| try stringify.write(json_job(job));
            try stringify.endArray();
        },
        .rules => |rules| {
            try stringify.beginArray();
            for (rules.items) |rule| try stringify.write(.{
                .id = rule.identifier,
                .pattern = rule.pattern,
                .runner = rule.runner,
                .arguments = rule.arguments,
            });
            try stringify.endArray();
        },
        .status => |stats| try stringify.write(stats),
    }
    try writer.writeByte('\n');
}

fn deinit_rule(allocator: std.mem.Allocator, rule: RuleListRow) void {
    allocator.free(rule.identifier);
    allocator.free(rule.pattern);
    allocator.free(rule.runner);
    allocator.free(rule.arguments);
}

fn field_index(name: []const u8) ?u4 {
    const names = [_][]const u8{ "uptime_ns", "connections", "jobs_total", "jobs_planned", "jobs_triggered", "jobs_executed", "jobs_failed", "rules_total", "executions_pending", "executions_inflight", "persistence", "compression", "auth_enabled", "tls_enabled", "framerate" };
    for (names, 0..) |candidate, index| if (std.mem.eql(u8, name, candidate)) return @intCast(index);
    return null;
}

fn parse_stat_int(comptime T: type, value: []const u8) ClientDecodeError!T {
    return std.fmt.parseInt(T, value, 10) catch error.InvalidStatValue;
}

fn parse_stat_bool(value: []const u8) ClientDecodeError!bool {
    if (std.mem.eql(u8, value, "0")) return false;
    if (std.mem.eql(u8, value, "1")) return true;
    return error.InvalidStatValue;
}

fn render_stats_text(writer: *std.Io.Writer, stats: domain.server_stats.ServerStats) std.Io.Writer.Error!void {
    try writer.writeAll("METRIC VALUE\n");
    try writer.print("uptime_ns {d}\nconnections {d}\njobs_total {d}\njobs_planned {d}\njobs_triggered {d}\njobs_executed {d}\njobs_failed {d}\nrules_total {d}\nexecutions_pending {d}\nexecutions_inflight {d}\npersistence {s}\ncompression {s}\nauth_enabled {d}\ntls_enabled {d}\nframerate {d}\n", .{ stats.uptime_ns, stats.connections, stats.jobs_total, stats.jobs_planned, stats.jobs_triggered, stats.jobs_executed, stats.jobs_failed, stats.rules_total, stats.executions_pending, stats.executions_inflight, stats.persistence, stats.compression, @intFromBool(stats.auth_enabled), @intFromBool(stats.tls_enabled), stats.framerate });
}

fn json_job(job: domain.job.Job) struct { id: []const u8, status: []const u8, timestamp_ns: i64 } {
    return .{ .id = job.identifier, .status = @tagName(job.status), .timestamp_ns = job.execution };
}

fn expect_client_decode_error(
    comptime decoder: []const u8,
    fixture: []const u8,
    expected: ClientDecodeError,
    result: anytype,
) !void {
    if (result) |value| {
        _ = value;
        std.debug.print("{s} {s}: expected {s}, got success\n", .{ decoder, fixture, @errorName(expected) });
        return error.TestUnexpectedResult;
    } else |actual| {
        if (actual != expected) {
            std.debug.print("{s} {s}: expected {s}, got {s}\n", .{ decoder, fixture, @errorName(expected), @errorName(actual) });
            return error.TestExpectedEqual;
        }
    }
}

fn valid_stats_rows() [15][]const u8 {
    return .{
        "uptime_ns 170141183460469231731687303715884105727",
        "connections 2",
        "jobs_total 10",
        "jobs_planned 3",
        "jobs_triggered 2",
        "jobs_executed 4",
        "jobs_failed 1",
        "rules_total 6",
        "executions_pending 7",
        "executions_inflight 8",
        "persistence append only",
        "compression idle",
        "auth_enabled 1",
        "tls_enabled 0",
        "framerate 65535",
    };
}

test "client decodes job rule and status response rows" {
    const allocator = std.testing.allocator;

    const status_cases = [_]struct { text: []const u8, expected: domain.job.JobStatus }{
        .{ .text = "planned", .expected = .planned },
        .{ .text = "triggered", .expected = .triggered },
        .{ .text = "executed", .expected = .executed },
        .{ .text = "failed", .expected = .failed },
    };
    for (status_cases) |case| {
        const row = try std.fmt.allocPrint(allocator, "job.alpha {s} -42", .{case.text});
        defer allocator.free(row);
        const job = try decode_job(allocator, row, null);
        defer allocator.free(job.identifier);
        try std.testing.expectEqualStrings("job.alpha", job.identifier);
        try std.testing.expectEqual(case.expected, job.status);
        try std.testing.expectEqual(@as(i64, -42), job.execution);
    }

    const requested_id = try allocator.dupe(u8, "job.requested");
    defer allocator.free(requested_id);
    const requested = try decode_job(allocator, "executed 9223372036854775807", requested_id);
    defer allocator.free(requested.identifier);
    try std.testing.expectEqualStrings("job.requested", requested.identifier);
    try std.testing.expectEqual(domain.job.JobStatus.executed, requested.status);
    try std.testing.expectEqual(@as(i64, 9223372036854775807), requested.execution);
    requested_id[0] = 'X';
    try std.testing.expectEqualStrings("job.requested", requested.identifier);

    try expect_client_decode_error("decode_job", "list token count", error.MalformedJob, decode_job(allocator, "job planned", null));
    try expect_client_decode_error("decode_job", "GET token count", error.MalformedJob, decode_job(allocator, "job planned 1", "job"));
    try expect_client_decode_error("decode_job", "invalid status", error.InvalidJobStatus, decode_job(allocator, "job unknown 1", null));
    try expect_client_decode_error("decode_job", "nonnumeric timestamp", error.InvalidTimestamp, decode_job(allocator, "job planned tomorrow", null));
    try expect_client_decode_error("decode_job", "positive timestamp overflow", error.InvalidTimestamp, decode_job(allocator, "job planned 9223372036854775808", null));
    try expect_client_decode_error("decode_job", "negative timestamp overflow", error.InvalidTimestamp, decode_job(allocator, "job planned -9223372036854775809", null));

    const runner_tags = [_][]const u8{ "shell", "amqp", "redis", "direct", "awf", "http" };
    for (runner_tags) |tag| {
        const row = try std.fmt.allocPrint(allocator, "rule.alpha jobs. {s} first \"two words\" path\\tail", .{tag});
        defer allocator.free(row);
        const rule = try decode_rule(allocator, row);
        defer {
            allocator.free(rule.identifier);
            allocator.free(rule.pattern);
            allocator.free(rule.runner);
            allocator.free(rule.arguments);
        }
        try std.testing.expectEqualStrings("rule.alpha", rule.identifier);
        try std.testing.expectEqualStrings("jobs.", rule.pattern);
        try std.testing.expectEqualStrings(tag, rule.runner);
        try std.testing.expectEqualStrings("first \"two words\" path\\tail", rule.arguments);
    }
    try expect_client_decode_error("decode_rule", "missing identifier", error.MalformedRule, decode_rule(allocator, ""));
    try expect_client_decode_error("decode_rule", "missing pattern", error.MalformedRule, decode_rule(allocator, "rule"));
    try expect_client_decode_error("decode_rule", "missing runner", error.MalformedRule, decode_rule(allocator, "rule pattern"));
    try expect_client_decode_error("decode_rule", "unknown runner", error.UnknownRunner, decode_rule(allocator, "rule pattern custom args"));

    const rows = valid_stats_rows();
    const stats = try decode_server_stats(allocator, &rows);
    defer {
        allocator.free(stats.persistence);
        allocator.free(stats.compression);
    }
    try std.testing.expectEqual(@as(i128, 170141183460469231731687303715884105727), stats.uptime_ns);
    try std.testing.expectEqual(@as(usize, 2), stats.connections);
    try std.testing.expectEqual(@as(usize, 10), stats.jobs_total);
    try std.testing.expectEqual(@as(usize, 3), stats.jobs_planned);
    try std.testing.expectEqual(@as(usize, 2), stats.jobs_triggered);
    try std.testing.expectEqual(@as(usize, 4), stats.jobs_executed);
    try std.testing.expectEqual(@as(usize, 1), stats.jobs_failed);
    try std.testing.expectEqual(@as(usize, 6), stats.rules_total);
    try std.testing.expectEqual(@as(usize, 7), stats.executions_pending);
    try std.testing.expectEqual(@as(usize, 8), stats.executions_inflight);
    try std.testing.expectEqualStrings("append only", stats.persistence);
    try std.testing.expectEqualStrings("idle", stats.compression);
    try std.testing.expect(stats.auth_enabled);
    try std.testing.expect(!stats.tls_enabled);
    try std.testing.expectEqual(@as(u16, 65535), stats.framerate);

    var malformed = rows;
    malformed[14] = "framerate";
    try expect_client_decode_error("decode_server_stats", "malformed row", error.MalformedStats, decode_server_stats(allocator, &malformed));
    var unknown = rows;
    unknown[14] = "mystery 1";
    try expect_client_decode_error("decode_server_stats", "unknown field", error.MalformedStats, decode_server_stats(allocator, &unknown));
    try expect_client_decode_error("decode_server_stats", "missing field", error.MissingStatField, decode_server_stats(allocator, rows[0..14]));
    var duplicate = rows;
    duplicate[14] = "connections 9";
    try expect_client_decode_error("decode_server_stats", "duplicate field", error.DuplicateStatField, decode_server_stats(allocator, &duplicate));

    const invalid_rows = [_]struct { fixture: []const u8, index: usize, row: []const u8 }{
        .{ .fixture = "nonnumeric integer", .index = 1, .row = "connections many" },
        .{ .fixture = "invalid boolean", .index = 12, .row = "auth_enabled 2" },
        .{ .fixture = "positive i128 overflow", .index = 0, .row = "uptime_ns 170141183460469231731687303715884105728" },
        .{ .fixture = "negative i128 overflow", .index = 0, .row = "uptime_ns -170141183460469231731687303715884105729" },
        .{ .fixture = "positive usize overflow", .index = 1, .row = "connections 18446744073709551616" },
        .{ .fixture = "negative usize overflow", .index = 1, .row = "connections -1" },
        .{ .fixture = "positive u16 overflow", .index = 14, .row = "framerate 65536" },
        .{ .fixture = "negative u16 overflow", .index = 14, .row = "framerate -1" },
    };
    for (invalid_rows) |case| {
        var invalid = rows;
        invalid[case.index] = case.row;
        try expect_client_decode_error("decode_server_stats", case.fixture, error.InvalidStatValue, decode_server_stats(allocator, &invalid));
    }

    var partial_failure = rows;
    partial_failure[11] = "compression busy";
    partial_failure[14] = "framerate invalid";
    try expect_client_decode_error("decode_server_stats", "partial allocation rollback", error.InvalidStatValue, decode_server_stats(allocator, &partial_failure));
}

test "rule listing filters identifiers and preserves empty success" {
    const allocator = std.testing.allocator;
    var result = DecodedResult{ .rules = .empty };
    defer result.deinit(allocator);

    const fixtures = [_]struct { id: []const u8, pattern: []const u8 }{
        .{ .id = "deploy.alpha", .pattern = "alpha." },
        .{ .id = "retain.beta", .pattern = "beta." },
        .{ .id = "deploy.gamma", .pattern = "gamma." },
    };
    for (fixtures) |fixture| {
        const rule = RuleListRow{
            .identifier = try allocator.dupe(u8, fixture.id),
            .pattern = try allocator.dupe(u8, fixture.pattern),
            .runner = try allocator.dupe(u8, "shell"),
            .arguments = try allocator.dupe(u8, "echo owned"),
        };
        try result.rules.append(allocator, rule);
    }

    filter_rules_prefix(allocator, &result.rules, "deploy.");
    try std.testing.expectEqual(@as(usize, 2), result.rules.items.len);
    try std.testing.expectEqualStrings("deploy.alpha", result.rules.items[0].identifier);
    try std.testing.expectEqualStrings("deploy.gamma", result.rules.items[1].identifier);

    filter_rules_prefix(allocator, &result.rules, null);
    filter_rules_prefix(allocator, &result.rules, "");
    try std.testing.expectEqual(@as(usize, 2), result.rules.items.len);

    var empty: std.ArrayListUnmanaged(RuleListRow) = .empty;
    filter_rules_prefix(allocator, &empty, "anything");
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
}

test "client renders equivalent table and JSON results" {
    const allocator = std.testing.allocator;
    const job = try decode_job(allocator, "job.\\\"one executed 42", null);
    var job_result = DecodedResult{ .job = job };
    defer job_result.deinit(allocator);

    var text_buf: [4096]u8 = undefined;
    var text_writer = std.Io.Writer.fixed(&text_buf);
    try render_text(&text_writer, &job_result);
    try std.testing.expectEqualStrings("ID STATUS TIMESTAMP_NS\njob.\\\"one executed 42\n", text_writer.buffered());

    var json_buf: [4096]u8 = undefined;
    var json_writer = std.Io.Writer.fixed(&json_buf);
    try render_json(&json_writer, &job_result);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_writer.buffered(), .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("job.\\\"one", object.get("id").?.string);
    try std.testing.expectEqualStrings("executed", object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 42), object.get("timestamp_ns").?.integer);

    const empty_cases = [_]struct { result: DecodedResult, text: []const u8, json: []const u8 }{
        .{ .result = .{ .jobs = .empty }, .text = "ID STATUS TIMESTAMP_NS\n", .json = "[]\n" },
        .{ .result = .{ .rules = .empty }, .text = "ID PATTERN RUNNER ARGUMENTS\n", .json = "[]\n" },
        .{ .result = .mutation, .text = "RESULT\nOK\n", .json = "{\"result\":\"ok\"}\n" },
        .{ .result = .health, .text = "RESULT\nHEALTHY\n", .json = "{\"result\":\"healthy\"}\n" },
    };
    for (empty_cases) |case| {
        var rendered_text: [256]u8 = undefined;
        var tw = std.Io.Writer.fixed(&rendered_text);
        try render_text(&tw, &case.result);
        try std.testing.expectEqualStrings(case.text, tw.buffered());

        var rendered_json: [256]u8 = undefined;
        var jw = std.Io.Writer.fixed(&rendered_json);
        try render_json(&jw, &case.result);
        try std.testing.expectEqualStrings(case.json, jw.buffered());
    }

    var rules: std.ArrayListUnmanaged(RuleListRow) = .empty;
    try rules.append(allocator, try decode_rule(allocator, "rule.1 jobs. shell echo \\\"quoted\\\" C:\\\\tmp"));
    var rules_result = DecodedResult{ .rules = rules };
    defer rules_result.deinit(allocator);
    var rules_text_buf: [4096]u8 = undefined;
    var rules_text_writer = std.Io.Writer.fixed(&rules_text_buf);
    try render_text(&rules_text_writer, &rules_result);
    try std.testing.expectEqualStrings(
        "ID PATTERN RUNNER ARGUMENTS\n" ++
            "rule.1 jobs. shell echo \\\"quoted\\\" C:\\\\tmp\n",
        rules_text_writer.buffered(),
    );
    var rules_json_buf: [4096]u8 = undefined;
    var rules_json_writer = std.Io.Writer.fixed(&rules_json_buf);
    try render_json(&rules_json_writer, &rules_result);
    var parsed_rules = try std.json.parseFromSlice(std.json.Value, allocator, rules_json_writer.buffered(), .{});
    defer parsed_rules.deinit();
    const rendered_rule = parsed_rules.value.array.items[0].object;
    try std.testing.expectEqual(@as(usize, 4), rendered_rule.count());
    try std.testing.expectEqualStrings("rule.1", rendered_rule.get("id").?.string);
    try std.testing.expectEqualStrings("jobs.", rendered_rule.get("pattern").?.string);
    try std.testing.expectEqualStrings("shell", rendered_rule.get("runner").?.string);
    try std.testing.expectEqualStrings("echo \\\"quoted\\\" C:\\\\tmp", rendered_rule.get("arguments").?.string);

    const stats_rows = valid_stats_rows();
    const stats = try decode_server_stats(allocator, &stats_rows);
    var stats_result = DecodedResult{ .status = stats };
    defer stats_result.deinit(allocator);
    var stats_text_buf: [4096]u8 = undefined;
    var stats_text_writer = std.Io.Writer.fixed(&stats_text_buf);
    try render_text(&stats_text_writer, &stats_result);
    try std.testing.expectEqualStrings(
        "METRIC VALUE\n" ++
            "uptime_ns 170141183460469231731687303715884105727\n" ++
            "connections 2\n" ++
            "jobs_total 10\n" ++
            "jobs_planned 3\n" ++
            "jobs_triggered 2\n" ++
            "jobs_executed 4\n" ++
            "jobs_failed 1\n" ++
            "rules_total 6\n" ++
            "executions_pending 7\n" ++
            "executions_inflight 8\n" ++
            "persistence append only\n" ++
            "compression idle\n" ++
            "auth_enabled 1\n" ++
            "tls_enabled 0\n" ++
            "framerate 65535\n",
        stats_text_writer.buffered(),
    );

    var stats_json_buf: [4096]u8 = undefined;
    var stats_json_writer = std.Io.Writer.fixed(&stats_json_buf);
    try render_json(&stats_json_writer, &stats_result);
    var parsed_stats = try std.json.parseFromSlice(std.json.Value, allocator, stats_json_writer.buffered(), .{});
    defer parsed_stats.deinit();
    const rendered_stats = parsed_stats.value.object;
    try std.testing.expectEqual(@as(usize, 15), rendered_stats.count());
    try std.testing.expectEqual(@as(i64, 2), rendered_stats.get("connections").?.integer);
    try std.testing.expectEqual(@as(i64, 10), rendered_stats.get("jobs_total").?.integer);
    try std.testing.expectEqual(@as(i64, 3), rendered_stats.get("jobs_planned").?.integer);
    try std.testing.expectEqual(@as(i64, 2), rendered_stats.get("jobs_triggered").?.integer);
    try std.testing.expectEqual(@as(i64, 4), rendered_stats.get("jobs_executed").?.integer);
    try std.testing.expectEqual(@as(i64, 1), rendered_stats.get("jobs_failed").?.integer);
    try std.testing.expectEqual(@as(i64, 6), rendered_stats.get("rules_total").?.integer);
    try std.testing.expectEqual(@as(i64, 7), rendered_stats.get("executions_pending").?.integer);
    try std.testing.expectEqual(@as(i64, 8), rendered_stats.get("executions_inflight").?.integer);
    try std.testing.expectEqualStrings("append only", rendered_stats.get("persistence").?.string);
    try std.testing.expectEqualStrings("idle", rendered_stats.get("compression").?.string);
    try std.testing.expect(rendered_stats.get("auth_enabled").?.bool);
    try std.testing.expect(!rendered_stats.get("tls_enabled").?.bool);
    try std.testing.expectEqual(@as(i64, 65535), rendered_stats.get("framerate").?.integer);

    var parsed_stats_values = try std.json.parseFromSlice(struct {
        uptime_ns: i128,
        connections: usize,
        jobs_total: usize,
        jobs_planned: usize,
        jobs_triggered: usize,
        jobs_executed: usize,
        jobs_failed: usize,
        rules_total: usize,
        executions_pending: usize,
        executions_inflight: usize,
        persistence: []const u8,
        compression: []const u8,
        auth_enabled: bool,
        tls_enabled: bool,
        framerate: u16,
    }, allocator, stats_json_writer.buffered(), .{});
    defer parsed_stats_values.deinit();
    try std.testing.expectEqual(@as(i128, 170141183460469231731687303715884105727), parsed_stats_values.value.uptime_ns);
    try std.testing.expectEqual(@as(usize, 2), parsed_stats_values.value.connections);
    try std.testing.expectEqual(@as(usize, 10), parsed_stats_values.value.jobs_total);
    try std.testing.expectEqual(@as(usize, 3), parsed_stats_values.value.jobs_planned);
    try std.testing.expectEqual(@as(usize, 2), parsed_stats_values.value.jobs_triggered);
    try std.testing.expectEqual(@as(usize, 4), parsed_stats_values.value.jobs_executed);
    try std.testing.expectEqual(@as(usize, 1), parsed_stats_values.value.jobs_failed);
    try std.testing.expectEqual(@as(usize, 6), parsed_stats_values.value.rules_total);
    try std.testing.expectEqual(@as(usize, 7), parsed_stats_values.value.executions_pending);
    try std.testing.expectEqual(@as(usize, 8), parsed_stats_values.value.executions_inflight);
    try std.testing.expectEqualStrings("append only", parsed_stats_values.value.persistence);
    try std.testing.expectEqualStrings("idle", parsed_stats_values.value.compression);
    try std.testing.expect(parsed_stats_values.value.auth_enabled);
    try std.testing.expect(!parsed_stats_values.value.tls_enabled);
    try std.testing.expectEqual(@as(u16, 65535), parsed_stats_values.value.framerate);

    var jobs: std.ArrayListUnmanaged(domain.job.Job) = .empty;
    try jobs.append(allocator, .{
        .identifier = try allocator.dupe(u8, "job.nested"),
        .status = .planned,
        .execution = -7,
    });
    var jobs_result = DecodedResult{ .jobs = jobs };
    defer jobs_result.deinit(allocator);
    var jobs_text_buf: [4096]u8 = undefined;
    var jobs_text_writer = std.Io.Writer.fixed(&jobs_text_buf);
    try render_text(&jobs_text_writer, &jobs_result);
    try std.testing.expectEqualStrings("ID STATUS TIMESTAMP_NS\njob.nested planned -7\n", jobs_text_writer.buffered());
    var jobs_json_buf: [4096]u8 = undefined;
    var jobs_json_writer = std.Io.Writer.fixed(&jobs_json_buf);
    try render_json(&jobs_json_writer, &jobs_result);
    var parsed_jobs = try std.json.parseFromSlice(std.json.Value, allocator, jobs_json_writer.buffered(), .{});
    defer parsed_jobs.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed_jobs.value.array.items.len);
    const rendered_job = parsed_jobs.value.array.items[0].object;
    try std.testing.expectEqual(@as(usize, 3), rendered_job.count());
    try std.testing.expectEqualStrings("job.nested", rendered_job.get("id").?.string);
    try std.testing.expectEqualStrings("planned", rendered_job.get("status").?.string);
    try std.testing.expectEqual(@as(i64, -7), rendered_job.get("timestamp_ns").?.integer);
}

const cli = @import("client_cli.zig");
const tcp = @import("../infrastructure.zig").tcp_client;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;

pub const ClientError = error{ ConnectionFailed, AuthenticationFailed, TransportFailed, ProtocolFailed, DecodeFailed, OutputFailed, OutOfMemory };
pub const ClientOutcome = enum(u8) {
    success = 0,
    invalid_input = 2,
    connection_failure = 3,
    authentication_failure = 4,
    protocol_failure = 5,
    server_failure = 6,
    decode_failure = 7,
    output_failure = 8,
};

fn report(stderr: *Writer, outcome: ClientOutcome, comptime fmt: []const u8, args: anytype) ClientError!ClientOutcome {
    stderr.print(fmt ++ "\n", args) catch return error.OutputFailed;
    stderr.flush() catch return error.OutputFailed;
    return outcome;
}

fn failure(stderr: *Writer, err: (tcp.TcpClientError || ClientDecodeError || Allocator.Error)) ClientError!ClientOutcome {
    const name = @errorName(err);
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ConnectionFailed => report(stderr, .connection_failure, "connection: could not connect to server", .{}),
        error.AuthenticationFailed => report(stderr, .authentication_failure, "authentication: check the access token", .{}),
        error.WriteFailed, error.ReadFailed, error.Timeout, error.MalformedResponse, error.MismatchedRequestId, error.IncompleteResponse => report(stderr, .protocol_failure, "protocol: {s}", .{name}),
        error.MalformedJob, error.InvalidJobStatus, error.InvalidTimestamp, error.MalformedRule, error.UnknownRunner, error.MalformedStats, error.InvalidStatValue, error.MissingStatField, error.DuplicateStatField => report(stderr, .decode_failure, "decode: {s}", .{name}),
    };
}

fn server_failure(stderr: *Writer, problem: tcp.ServerError, token: ?[]const u8) ClientError!ClientOutcome {
    const message = problem.message orelse "request rejected";
    const unsafe = std.mem.indexOfAny(u8, message, "\r\n") != null or
        std.mem.indexOf(u8, message, "AUTH ") != null or
        (token != null and token.?.len > 0 and std.mem.indexOf(u8, message, token.?) != null);
    return report(stderr, .server_failure, "server {s}: {s}", .{ @tagName(problem.code), if (unsafe) "request rejected" else message });
}

fn decode(allocator: Allocator, parsed: *const cli.ParseResult, rows: []const []const u8, skipped_rules: *usize) (ClientDecodeError || Allocator.Error || error{MalformedResponse})!DecodedResult {
    const instruction = switch (parsed.command) {
        .health => return .health,
        .instruction => |value| value,
    };
    switch (instruction) {
        .set, .remove, .rule_set, .remove_rule => return if (rows.len == 0) .mutation else error.MalformedResponse,
        .get => |get| {
            if (rows.len != 1) return error.MalformedJob;
            return .{ .job = try decode_job(allocator, rows[0], get.identifier) };
        },
        .stat => return .{ .status = try decode_server_stats(allocator, rows) },
        .query => {
            var result = DecodedResult{ .jobs = .empty };
            errdefer result.deinit(allocator);
            try result.jobs.ensureTotalCapacity(allocator, rows.len);
            for (rows) |row| result.jobs.appendAssumeCapacity(try decode_job(allocator, row, null));
            return result;
        },
        .list_rules => {
            var result = DecodedResult{ .rules = .empty };
            errdefer result.deinit(allocator);
            try result.rules.ensureTotalCapacity(allocator, rows.len);
            for (rows) |row| {
                const rule = decode_rule(allocator, row) catch |err| switch (err) {
                    error.MalformedRule, error.UnknownRunner => {
                        skipped_rules.* += 1;
                        continue;
                    },
                    else => return err,
                };
                result.rules.appendAssumeCapacity(rule);
            }
            filter_rules_prefix(allocator, &result.rules, parsed.rule_prefix);
            return result;
        },
    }
}

fn present(allocator: Allocator, parsed: *const cli.ParseResult, rows: []const []const u8, stdout: *Writer, stderr: *Writer) ClientError!ClientOutcome {
    var skipped_rules: usize = 0;
    var result = decode(allocator, parsed, rows, &skipped_rules) catch |err| return failure(stderr, err);
    defer result.deinit(allocator);
    const render = switch (parsed.format) {
        .text => render_text(stdout, &result),
        .json => render_json(stdout, &result),
    };
    render catch return report(stderr, .output_failure, "output: could not write result", .{});
    stdout.flush() catch return report(stderr, .output_failure, "output: could not flush result", .{});
    if (skipped_rules != 0)
        return report(stderr, .decode_failure, "decode: incomplete rule list (unreadable rows: {d})", .{skipped_rules});
    return .success;
}

pub fn run(allocator: Allocator, io: std.Io, parsed: *const cli.ParseResult, stdout: *Writer, stderr: *Writer) ClientError!ClientOutcome {
    const conn = parsed.connection;
    var client = tcp.TcpClient.connect(allocator, io, conn.host, conn.port) catch |err| return failure(stderr, err);
    defer client.deinit();
    client.authenticate(conn.token) catch |err| return failure(stderr, err);
    const instruction = switch (parsed.command) {
        .health => return present(allocator, parsed, &.{}, stdout, stderr),
        .instruction => |value| value,
    };
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const id = std.fmt.bytesToHex(bytes, .lower);
    var response = client.execute(&id, instruction) catch |err| return failure(stderr, err);
    defer response.deinit(allocator);
    return switch (response) {
        .server_error => |problem| server_failure(stderr, problem, conn.token),
        .success => |ok| present(allocator, parsed, ok.rows.items, stdout, stderr),
    };
}

test "client maps failures to stable diagnostics and outcomes" {
    const testing = std.testing;
    var buffer: [256]u8 = undefined;
    var stderr = Writer.fixed(&buffer);
    const cases = [_]struct { err: tcp.TcpClientError, code: u8, prefix: []const u8 }{
        .{ .err = error.ConnectionFailed, .code = 3, .prefix = "connection:" },
        .{ .err = error.AuthenticationFailed, .code = 4, .prefix = "authentication:" },
        .{ .err = error.WriteFailed, .code = 5, .prefix = "protocol:" },
        .{ .err = error.ReadFailed, .code = 5, .prefix = "protocol:" },
        .{ .err = error.Timeout, .code = 5, .prefix = "protocol:" },
        .{ .err = error.MalformedResponse, .code = 5, .prefix = "protocol:" },
        .{ .err = error.MismatchedRequestId, .code = 5, .prefix = "protocol:" },
        .{ .err = error.IncompleteResponse, .code = 5, .prefix = "protocol:" },
    };
    for (cases) |case| {
        stderr.end = 0;
        errdefer std.debug.print("mapping {s} to {d} {s}\n", .{ @errorName(case.err), case.code, case.prefix });
        try testing.expectEqual(case.code, @backingInt(try failure(&stderr, case.err)));
        try testing.expect(std.mem.startsWith(u8, stderr.buffered(), case.prefix));
    }
    inline for (@typeInfo(ClientDecodeError).error_set.error_names.?) |field| {
        stderr.end = 0;
        try testing.expectEqual(7, @backingInt(try failure(&stderr, @field(ClientDecodeError, field))));
        try testing.expectEqualStrings("decode: " ++ field ++ "\n", stderr.buffered());
    }
    inline for (comptime std.meta.tags(domain.query.ResponseError)) |code| {
        stderr.end = 0;
        const problem = tcp.ServerError{ .code = code, .message = @constCast("AUTH synthetic-secret") };
        try testing.expectEqual(6, @backingInt(try server_failure(&stderr, problem, "synthetic-secret")));
        try testing.expectEqualStrings("server " ++ @tagName(code) ++ ": request rejected\n", stderr.buffered());
    }
    var broken = Writer.fixed(&.{});
    try testing.expectError(error.OutputFailed, failure(&broken, error.Timeout));
    try testing.expectError(error.OutOfMemory, failure(&stderr, error.OutOfMemory));
    const allocator = testing.allocator;
    var parsed = try cli.parse_with_environment(allocator, &.{"list"}, .{ .host = null, .port = null, .token = "synthetic-secret" });
    defer parsed.deinit(allocator);
    const row = "a planned 1";
    stderr.end = 0;
    try testing.expectEqual(8, @backingInt(try present(allocator, &parsed, &.{row}, &broken, &stderr)));
    try testing.expect(std.mem.startsWith(u8, stderr.buffered(), "output:"));
    var out_buf: [64]u8 = undefined;
    var stdout = Writer.fixed(&out_buf);
    stderr.end = 0;
    try testing.expectEqual(ClientOutcome.decode_failure, try present(allocator, &parsed, &.{ row, "AUTH synthetic-secret" }, &stdout, &stderr));
    try testing.expectEqualStrings("", stdout.buffered());
    try testing.expectEqualStrings("decode: MalformedJob\n", stderr.buffered());
}

test "client orchestrates health mutations queries and status" {
    const stats = valid_stats_rows();
    const cases = [_]struct { argv: []const []const u8, rows: []const []const u8, expected: []const u8 }{
        .{ .argv = &.{"health"}, .rows = &.{}, .expected = "RESULT\nHEALTHY\n" },
        .{ .argv = &.{ "--json", "delete", "a" }, .rows = &.{}, .expected = "{\"result\":\"ok\"}\n" },
        .{ .argv = &.{ "get", "a" }, .rows = &.{"planned 1"}, .expected = "ID STATUS TIMESTAMP_NS\na planned 1\n" },
        .{ .argv = &.{ "--json", "list" }, .rows = &.{}, .expected = "[]\n" },
        .{ .argv = &.{ "rule", "list", "--prefix=a" }, .rows = &.{ "a x shell echo hi", "b x shell true" }, .expected = "ID PATTERN RUNNER ARGUMENTS\na x shell echo hi\n" },
        .{ .argv = &.{"status"}, .rows = &stats, .expected = "METRIC VALUE\nuptime_ns " },
    };
    const allocator = std.testing.allocator;
    for (cases) |case| {
        var parsed = try cli.parse_with_environment(allocator, case.argv, .{ .host = null, .port = null, .token = "synthetic-secret" });
        defer parsed.deinit(allocator);
        var buffer: [1024]u8 = undefined;
        var stdout = Writer.fixed(&buffer);
        var stderr = Writer.fixed(&.{});
        try std.testing.expectEqual(ClientOutcome.success, try present(allocator, &parsed, case.rows, &stdout, &stderr));
        try std.testing.expect(std.mem.startsWith(u8, stdout.buffered(), case.expected));
        try std.testing.expect(std.mem.indexOf(u8, stdout.buffered(), "synthetic-secret") == null);
        try std.testing.expectEqualStrings("", stderr.buffered());
    }
}
