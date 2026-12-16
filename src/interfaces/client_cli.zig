const std = @import("std");
const domain = @import("../domain.zig");

pub const GetenvFn = *const fn (name: []const u8) ?[]const u8;

pub const ClientCommand = union(enum) {
    instruction: domain.instruction.Instruction,
    health,
};

pub const ConnectionOptions = struct {
    host: []u8,
    port: u16,
    token: ?[]u8,
};

pub const OutputFormat = enum {
    text,
    json,
};

pub const ParseResult = struct {
    command: ClientCommand,
    connection: ConnectionOptions,
    format: OutputFormat,
    rule_prefix: ?[]u8,

    pub fn deinit(self: *ParseResult, allocator: std.mem.Allocator) void {
        allocator.free(self.connection.host);
        if (self.connection.token) |token| allocator.free(token);
        if (self.rule_prefix) |prefix| allocator.free(prefix);

        switch (self.command) {
            .health => {},
            .instruction => |instruction| switch (instruction) {
                .set => |set| allocator.free(set.identifier),
                .get => |get| allocator.free(get.identifier),
                .remove => |remove| allocator.free(remove.identifier),
                .query => |query| allocator.free(query.pattern),
                .remove_rule => |remove_rule| allocator.free(remove_rule.identifier),
                .list_rules, .stat => {},
                .rule_set => |rule_set| {
                    allocator.free(rule_set.identifier);
                    allocator.free(rule_set.pattern);
                    switch (rule_set.runner) {
                        .shell => |shell| allocator.free(shell.command),
                        .amqp => |amqp| {
                            allocator.free(amqp.dsn);
                            allocator.free(amqp.exchange);
                            allocator.free(amqp.routing_key);
                        },
                        .redis => |redis| {
                            allocator.free(redis.url);
                            allocator.free(redis.command);
                            allocator.free(redis.key);
                        },
                        .direct => |direct| {
                            allocator.free(direct.executable);
                            for (direct.args) |arg| allocator.free(arg);
                            allocator.free(direct.args);
                        },
                        .awf => |awf| {
                            allocator.free(awf.workflow);
                            for (awf.inputs) |input| allocator.free(input);
                            allocator.free(awf.inputs);
                        },
                        .http => |http| {
                            allocator.free(http.method);
                            allocator.free(http.url);
                        },
                    }
                },
            },
        }
        self.* = undefined;
    }
};

pub const ClientParseError = error{
    UnknownSyntax,
    MissingOperand,
    InvalidPort,
    InvalidTimestamp,
    MissingRunnerArgument,
    InvalidConnectionValue,
    InvalidRuleIdentifierOrPattern,
};

pub fn parse(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    getenv: GetenvFn,
) (ClientParseError || std.mem.Allocator.Error)!ParseResult {
    return parse_with_environment(allocator, argv, .{
        .host = getenv("ZTICK_HOST"),
        .port = getenv("ZTICK_PORT"),
        .token = getenv("ZTICK_TOKEN"),
    });
}

pub const Environment = struct {
    host: ?[]const u8,
    port: ?[]const u8,
    token: ?[]const u8,
};

pub fn parse_with_environment(allocator: std.mem.Allocator, argv: []const []const u8, env: Environment) (ClientParseError || std.mem.Allocator.Error)!ParseResult {
    var index: usize = 0;
    var host_value: ?[]const u8 = null;
    var port_value: ?[]const u8 = null;
    var token_value: ?[]const u8 = null;
    var format: OutputFormat = .text;

    while (index < argv.len and std.mem.startsWith(u8, argv[index], "--")) {
        const option = argv[index];
        if (std.mem.eql(u8, option, "--json")) {
            format = .json;
            index += 1;
            continue;
        }
        const parsed = try parse_value_option(argv, &index);
        if (std.mem.eql(u8, parsed.name, "host")) {
            if (parsed.value.len == 0) return error.InvalidConnectionValue;
            host_value = parsed.value;
        } else if (std.mem.eql(u8, parsed.name, "port")) {
            _ = parse_port(parsed.value, error.InvalidPort) catch return error.InvalidPort;
            port_value = parsed.value;
        } else if (std.mem.eql(u8, parsed.name, "token")) {
            token_value = parsed.value;
        } else {
            return error.UnknownSyntax;
        }
    }
    if (index == argv.len) return error.MissingOperand;

    const selected_host = host_value orelse env.host orelse "127.0.0.1";
    if (selected_host.len == 0) return error.InvalidConnectionValue;
    const selected_port = if (port_value) |value|
        try parse_port(value, error.InvalidPort)
    else if (env.port) |value|
        parse_port(value, error.InvalidConnectionValue) catch return error.InvalidConnectionValue
    else
        5678;
    const selected_token = token_value orelse env.token;

    const host = try allocator.dupe(u8, selected_host);
    errdefer allocator.free(host);
    const token = if (selected_token) |value| try allocator.dupe(u8, value) else null;
    errdefer if (token) |value| allocator.free(value);

    var command_result = try parse_command(allocator, argv[index..]);
    errdefer command_result.deinit(allocator);
    return .{
        .command = command_result.command,
        .connection = .{ .host = host, .port = selected_port, .token = token },
        .format = format,
        .rule_prefix = command_result.rule_prefix,
    };
}

const ParsedOption = struct { name: []const u8, value: []const u8 };

fn parse_value_option(argv: []const []const u8, index: *usize) ClientParseError!ParsedOption {
    if (!std.mem.startsWith(u8, argv[index.*], "--")) return error.UnknownSyntax;
    const option = argv[index.*][2..];
    if (std.mem.indexOfScalar(u8, option, '=')) |separator| {
        index.* += 1;
        return .{ .name = option[0..separator], .value = option[separator + 1 ..] };
    }
    if (index.* + 1 >= argv.len) return error.MissingOperand;
    index.* += 2;
    return .{ .name = option, .value = argv[index.* - 1] };
}

fn parse_port(value: []const u8, comptime invalid: ClientParseError) ClientParseError!u16 {
    const port = std.fmt.parseInt(u16, value, 10) catch return invalid;
    if (port == 0) return invalid;
    return port;
}

const CommandResult = struct {
    command: ClientCommand,
    rule_prefix: ?[]u8 = null,

    fn deinit(self: *CommandResult, allocator: std.mem.Allocator) void {
        if (self.rule_prefix) |prefix| allocator.free(prefix);
        switch (self.command) {
            .health => {},
            .instruction => |instruction| free_instruction(allocator, instruction),
        }
    }
};

fn free_instruction(allocator: std.mem.Allocator, instruction: domain.instruction.Instruction) void {
    switch (instruction) {
        .set => |value| allocator.free(value.identifier),
        .get => |value| allocator.free(value.identifier),
        .remove => |value| allocator.free(value.identifier),
        .query => |value| allocator.free(value.pattern),
        .remove_rule => |value| allocator.free(value.identifier),
        .list_rules, .stat => {},
        .rule_set => |value| {
            allocator.free(value.identifier);
            allocator.free(value.pattern);
            free_runner(allocator, value.runner);
        },
    }
}

fn free_runner(allocator: std.mem.Allocator, runner: domain.runner.Runner) void {
    switch (runner) {
        .shell => |value| allocator.free(value.command),
        .amqp => |value| {
            allocator.free(value.dsn);
            allocator.free(value.exchange);
            allocator.free(value.routing_key);
        },
        .redis => |value| {
            allocator.free(value.url);
            allocator.free(value.command);
            allocator.free(value.key);
        },
        .direct => |value| {
            allocator.free(value.executable);
            for (value.args) |arg| allocator.free(arg);
            allocator.free(value.args);
        },
        .awf => |value| {
            allocator.free(value.workflow);
            for (value.inputs) |input| allocator.free(input);
            allocator.free(value.inputs);
        },
        .http => |value| {
            allocator.free(value.method);
            allocator.free(value.url);
        },
    }
}

fn parse_command(allocator: std.mem.Allocator, args: []const []const u8) (ClientParseError || std.mem.Allocator.Error)!CommandResult {
    const name = args[0];
    if (std.mem.eql(u8, name, "health")) {
        if (args.len != 1) return error.UnknownSyntax;
        return .{ .command = .health };
    }
    if (std.mem.eql(u8, name, "status")) {
        if (args.len != 1) return error.UnknownSyntax;
        return .{ .command = .{ .instruction = .{ .stat = .{} } } };
    }
    if (std.mem.eql(u8, name, "set")) {
        if (args.len < 3) return error.MissingOperand;
        if (args.len != 3) return error.UnknownSyntax;
        const execution = try parse_timestamp(args[2]);
        return .{ .command = .{ .instruction = .{ .set = .{
            .identifier = try allocator.dupe(u8, args[1]),
            .execution = execution,
        } } } };
    }
    if (std.mem.eql(u8, name, "get") or std.mem.eql(u8, name, "delete")) {
        if (args.len < 2) return error.MissingOperand;
        if (args.len != 2) return error.UnknownSyntax;
        const identifier = try allocator.dupe(u8, args[1]);
        return .{ .command = .{ .instruction = if (name[0] == 'g') .{ .get = .{ .identifier = identifier } } else .{ .remove = .{ .identifier = identifier } } } };
    }
    if (std.mem.eql(u8, name, "list")) return parse_list(allocator, args[1..], false);
    if (std.mem.eql(u8, name, "rule")) return parse_rule(allocator, args[1..]);
    return error.UnknownSyntax;
}

fn parse_list(allocator: std.mem.Allocator, args: []const []const u8, rules: bool) (ClientParseError || std.mem.Allocator.Error)!CommandResult {
    var prefix: []const u8 = "";
    if (args.len != 0) {
        var index: usize = 0;
        const parsed = try parse_value_option(args, &index);
        if (!std.mem.eql(u8, parsed.name, "prefix") or index != args.len) return error.UnknownSyntax;
        prefix = parsed.value;
    }
    if (rules) {
        const owned_prefix = if (args.len == 0) null else try allocator.dupe(u8, prefix);
        return .{ .command = .{ .instruction = .{ .list_rules = .{} } }, .rule_prefix = owned_prefix };
    }
    return .{ .command = .{ .instruction = .{ .query = .{ .pattern = try allocator.dupe(u8, prefix) } } } };
}

fn parse_rule(allocator: std.mem.Allocator, args: []const []const u8) (ClientParseError || std.mem.Allocator.Error)!CommandResult {
    if (args.len == 0) return error.MissingOperand;
    if (std.mem.eql(u8, args[0], "delete")) {
        if (args.len < 2) return error.MissingOperand;
        if (args.len != 2) return error.UnknownSyntax;
        return .{ .command = .{ .instruction = .{ .remove_rule = .{ .identifier = try allocator.dupe(u8, args[1]) } } } };
    }
    if (std.mem.eql(u8, args[0], "list")) return parse_list(allocator, args[1..], true);
    if (!std.mem.eql(u8, args[0], "set")) return error.UnknownSyntax;
    if (args.len < 4) return error.MissingOperand;
    if (args.len < 5 and !is_runner_tag(args[3])) return error.UnknownSyntax;
    if (args.len < 5) return error.MissingRunnerArgument;
    for (args[1..3]) |value| {
        if (value.len == 0 or std.mem.indexOfAny(u8, value, " \t\r\n") != null)
            return error.InvalidRuleIdentifierOrPattern;
    }
    const identifier = try allocator.dupe(u8, args[1]);
    errdefer allocator.free(identifier);
    const pattern = try allocator.dupe(u8, args[2]);
    errdefer allocator.free(pattern);
    const runner = try parse_runner(allocator, args[3], args[4..]);
    return .{ .command = .{ .instruction = .{ .rule_set = .{ .identifier = identifier, .pattern = pattern, .runner = runner } } } };
}

fn is_runner_tag(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "shell") or
        std.mem.eql(u8, tag, "amqp") or
        std.mem.eql(u8, tag, "redis") or
        std.mem.eql(u8, tag, "direct") or
        std.mem.eql(u8, tag, "awf") or
        std.mem.eql(u8, tag, "http");
}

fn parse_runner(allocator: std.mem.Allocator, tag: []const u8, args: []const []const u8) (ClientParseError || std.mem.Allocator.Error)!domain.runner.Runner {
    if (std.mem.eql(u8, tag, "shell")) {
        if (args.len == 0) return error.MissingRunnerArgument;
        if (args.len != 1) return error.UnknownSyntax;
        return .{ .shell = .{ .command = try allocator.dupe(u8, args[0]) } };
    }
    if (std.mem.eql(u8, tag, "amqp") or std.mem.eql(u8, tag, "redis")) {
        if (args.len < 3) return error.MissingRunnerArgument;
        if (args.len != 3) return error.UnknownSyntax;
        const first = try allocator.dupe(u8, args[0]);
        errdefer allocator.free(first);
        const second = try allocator.dupe(u8, args[1]);
        errdefer allocator.free(second);
        const third = try allocator.dupe(u8, args[2]);
        return if (tag[0] == 'a') .{ .amqp = .{ .dsn = first, .exchange = second, .routing_key = third } } else .{ .redis = .{ .url = first, .command = second, .key = third } };
    }
    if (std.mem.eql(u8, tag, "http")) {
        if (args.len < 2) return error.MissingRunnerArgument;
        if (args.len != 2) return error.UnknownSyntax;
        const method = try allocator.dupe(u8, args[0]);
        errdefer allocator.free(method);
        return .{ .http = .{ .method = method, .url = try allocator.dupe(u8, args[1]) } };
    }
    if (std.mem.eql(u8, tag, "direct")) {
        if (args.len == 0) return error.MissingRunnerArgument;
        const executable = try allocator.dupe(u8, args[0]);
        errdefer allocator.free(executable);
        return .{ .direct = .{ .executable = executable, .args = try dupe_strings(allocator, args[1..]) } };
    }
    if (std.mem.eql(u8, tag, "awf")) {
        if (args.len == 0) return error.MissingRunnerArgument;
        const workflow = try allocator.dupe(u8, args[0]);
        errdefer allocator.free(workflow);
        var values: std.ArrayListUnmanaged([]const u8) = .empty;
        defer values.deinit(allocator);
        var index: usize = 1;
        while (index < args.len) {
            const parsed = try parse_value_option(args, &index);
            if (!std.mem.eql(u8, parsed.name, "input")) return error.UnknownSyntax;
            try values.append(allocator, parsed.value);
        }
        const inputs = try dupe_strings(allocator, values.items);
        return .{ .awf = .{ .workflow = workflow, .inputs = inputs } };
    }
    return error.UnknownSyntax;
}

fn dupe_strings(allocator: std.mem.Allocator, values: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    var owned: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (owned.items) |value| allocator.free(value);
        owned.deinit(allocator);
    }
    for (values) |value| {
        const duplicate = try allocator.dupe(u8, value);
        errdefer allocator.free(duplicate);
        try owned.append(allocator, duplicate);
    }
    return owned.toOwnedSlice(allocator);
}

fn parse_timestamp(value: []const u8) ClientParseError!i64 {
    if (std.mem.indexOfScalar(u8, value, ' ') == null)
        return std.fmt.parseInt(i64, value, 10) catch error.InvalidTimestamp;
    if (value.len != 19 or value[4] != '-' or value[7] != '-' or value[10] != ' ' or value[13] != ':' or value[16] != ':') return error.InvalidTimestamp;
    const year = std.fmt.parseInt(u16, value[0..4], 10) catch return error.InvalidTimestamp;
    const month = std.fmt.parseInt(u8, value[5..7], 10) catch return error.InvalidTimestamp;
    const day = std.fmt.parseInt(u8, value[8..10], 10) catch return error.InvalidTimestamp;
    const hour = std.fmt.parseInt(u8, value[11..13], 10) catch return error.InvalidTimestamp;
    const minute = std.fmt.parseInt(u8, value[14..16], 10) catch return error.InvalidTimestamp;
    const second = std.fmt.parseInt(u8, value[17..19], 10) catch return error.InvalidTimestamp;
    if (hour > 23 or minute > 59 or second > 59) return error.InvalidTimestamp;
    const epoch = domain.timestamp.to_epoch_seconds(year, month, day, hour, minute, second) catch return error.InvalidTimestamp;
    return std.math.mul(i64, epoch, std.time.ns_per_s) catch error.InvalidTimestamp;
}

fn no_environment(_: []const u8) ?[]const u8 {
    return null;
}

fn configured_environment(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "ZTICK_HOST")) return "env.example";
    if (std.mem.eql(u8, name, "ZTICK_PORT")) return "4321";
    if (std.mem.eql(u8, name, "ZTICK_TOKEN")) return "environment-secret";
    return null;
}

fn malformed_port_environment(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "ZTICK_PORT")) return "not-a-port";
    if (std.mem.eql(u8, name, "ZTICK_TOKEN")) return "diagnostic-secret";
    return null;
}

fn parse_owned_runner_with_allocation_failures(allocator: std.mem.Allocator) !void {
    var result = try parse(
        allocator,
        &.{ "--host=allocated.example", "--token=allocated-secret", "rule", "set", "direct", "*", "direct", "/bin/echo", "hello", "world" },
        no_environment,
    );
    defer result.deinit(allocator);
}

test "client commands map to native protocol instructions" {
    const allocator = std.testing.allocator;

    const cases = [_]struct {
        argv: []const []const u8,
        expected_tag: std.meta.Tag(ClientCommand),
        instruction_tag: ?std.meta.Tag(domain.instruction.Instruction),
    }{
        .{ .argv = &.{ "set", "backup.daily", "1700000000000000000" }, .expected_tag = .instruction, .instruction_tag = .set },
        .{ .argv = &.{ "set", "backup.daily", "2026-12-16 12:00:00" }, .expected_tag = .instruction, .instruction_tag = .set },
        .{ .argv = &.{ "get", "backup.daily" }, .expected_tag = .instruction, .instruction_tag = .get },
        .{ .argv = &.{ "delete", "backup.daily" }, .expected_tag = .instruction, .instruction_tag = .remove },
        .{ .argv = &.{ "list", "--prefix=backup." }, .expected_tag = .instruction, .instruction_tag = .query },
        .{ .argv = &.{ "rule", "set", "shell-rule", "backup.*", "shell", "echo ready" }, .expected_tag = .instruction, .instruction_tag = .rule_set },
        .{ .argv = &.{ "rule", "set", "amqp-rule", "events.*", "amqp", "amqp://guest@localhost", "jobs", "ready" }, .expected_tag = .instruction, .instruction_tag = .rule_set },
        .{ .argv = &.{ "rule", "set", "redis-rule", "cache.*", "redis", "redis://localhost", "PUBLISH", "jobs" }, .expected_tag = .instruction, .instruction_tag = .rule_set },
        .{ .argv = &.{ "rule", "set", "direct-rule", "exec.*", "direct", "/bin/echo", "hello", "world" }, .expected_tag = .instruction, .instruction_tag = .rule_set },
        .{ .argv = &.{ "rule", "set", "awf-rule", "workflow.*", "awf", "deploy", "--input", "target=main", "--input=force=true" }, .expected_tag = .instruction, .instruction_tag = .rule_set },
        .{ .argv = &.{ "rule", "set", "http-rule", "web.*", "http", "POST", "https://example.test/hook" }, .expected_tag = .instruction, .instruction_tag = .rule_set },
        .{ .argv = &.{ "rule", "delete", "shell-rule" }, .expected_tag = .instruction, .instruction_tag = .remove_rule },
        .{ .argv = &.{ "rule", "list", "--prefix=deploy." }, .expected_tag = .instruction, .instruction_tag = .list_rules },
        .{ .argv = &.{"health"}, .expected_tag = .health, .instruction_tag = null },
        .{ .argv = &.{"status"}, .expected_tag = .instruction, .instruction_tag = .stat },
    };

    for (cases) |case| {
        var result = try parse(allocator, case.argv, no_environment);
        defer result.deinit(allocator);
        try std.testing.expectEqual(case.expected_tag, std.meta.activeTag(result.command));
        if (case.instruction_tag) |expected| {
            try std.testing.expectEqual(expected, std.meta.activeTag(result.command.instruction));
        }
    }

    var listed = try parse(allocator, &.{ "list", "--prefix=backup." }, no_environment);
    defer listed.deinit(allocator);
    try std.testing.expectEqualStrings("backup.", listed.command.instruction.query.pattern);
    try std.testing.expect(listed.rule_prefix == null);

    var numeric_time = try parse(allocator, &.{ "set", "backup.daily", "1700000000000000000" }, no_environment);
    defer numeric_time.deinit(allocator);
    try std.testing.expectEqualStrings("backup.daily", numeric_time.command.instruction.set.identifier);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000_000_000), numeric_time.command.instruction.set.execution);

    var calendar_time = try parse(allocator, &.{ "set", "backup.daily", "2026-12-16 12:00:00" }, no_environment);
    defer calendar_time.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 1_797_422_400_000_000_000), calendar_time.command.instruction.set.execution);

    var rules = try parse(allocator, &.{ "rule", "list", "--prefix=deploy." }, no_environment);
    defer rules.deinit(allocator);
    try std.testing.expectEqualStrings("deploy.", rules.rule_prefix.?);

    var shell = try parse(allocator, &.{ "rule", "set", "shell-rule", "backup.*", "shell", "echo ready" }, no_environment);
    defer shell.deinit(allocator);
    try std.testing.expectEqualStrings("shell-rule", shell.command.instruction.rule_set.identifier);
    try std.testing.expectEqualStrings("backup.*", shell.command.instruction.rule_set.pattern);
    try std.testing.expectEqualStrings("echo ready", shell.command.instruction.rule_set.runner.shell.command);

    var amqp = try parse(allocator, &.{ "rule", "set", "amqp-rule", "*", "amqp", "amqp://guest@localhost", "jobs", "ready" }, no_environment);
    defer amqp.deinit(allocator);
    try std.testing.expectEqualStrings("amqp://guest@localhost", amqp.command.instruction.rule_set.runner.amqp.dsn);
    try std.testing.expectEqualStrings("jobs", amqp.command.instruction.rule_set.runner.amqp.exchange);
    try std.testing.expectEqualStrings("ready", amqp.command.instruction.rule_set.runner.amqp.routing_key);

    var redis = try parse(allocator, &.{ "rule", "set", "redis-rule", "*", "redis", "redis://localhost", "PUBLISH", "jobs" }, no_environment);
    defer redis.deinit(allocator);
    try std.testing.expectEqualStrings("redis://localhost", redis.command.instruction.rule_set.runner.redis.url);
    try std.testing.expectEqualStrings("PUBLISH", redis.command.instruction.rule_set.runner.redis.command);
    try std.testing.expectEqualStrings("jobs", redis.command.instruction.rule_set.runner.redis.key);

    var direct = try parse(allocator, &.{ "rule", "set", "direct", "*", "direct", "/bin/echo", "hello", "world" }, no_environment);
    defer direct.deinit(allocator);
    try std.testing.expectEqualStrings("/bin/echo", direct.command.instruction.rule_set.runner.direct.executable);
    try std.testing.expectEqual(@as(usize, 2), direct.command.instruction.rule_set.runner.direct.args.len);
    try std.testing.expectEqualStrings("hello", direct.command.instruction.rule_set.runner.direct.args[0]);
    try std.testing.expectEqualStrings("world", direct.command.instruction.rule_set.runner.direct.args[1]);

    var awf = try parse(allocator, &.{ "rule", "set", "awf", "*", "awf", "deploy", "--input", "target=main", "--input=force=true" }, no_environment);
    defer awf.deinit(allocator);
    try std.testing.expectEqualStrings("deploy", awf.command.instruction.rule_set.runner.awf.workflow);
    try std.testing.expectEqual(@as(usize, 2), awf.command.instruction.rule_set.runner.awf.inputs.len);
    try std.testing.expectEqualStrings("target=main", awf.command.instruction.rule_set.runner.awf.inputs[0]);
    try std.testing.expectEqualStrings("force=true", awf.command.instruction.rule_set.runner.awf.inputs[1]);

    var http = try parse(allocator, &.{ "rule", "set", "http", "*", "http", "POST", "https://example.test/hook" }, no_environment);
    defer http.deinit(allocator);
    try std.testing.expectEqualStrings("POST", http.command.instruction.rule_set.runner.http.method);
    try std.testing.expectEqualStrings("https://example.test/hook", http.command.instruction.rule_set.runner.http.url);

    var host = "owned.example".*;
    var token = "owned-secret".*;
    var identifier = "owned-direct".*;
    var pattern = "owned.*".*;
    var executable = "/bin/owned".*;
    var argument = "owned-arg".*;
    var direct_argv = [_][]const u8{
        "--host", host[0..], "--token", token[0..], "rule", "set", identifier[0..], pattern[0..], "direct", executable[0..], argument[0..],
    };
    var owned_direct = try parse(allocator, direct_argv[0..], no_environment);
    defer owned_direct.deinit(allocator);
    @memset(host[0..], 'x');
    @memset(token[0..], 'x');
    @memset(identifier[0..], 'x');
    @memset(pattern[0..], 'x');
    @memset(executable[0..], 'x');
    @memset(argument[0..], 'x');
    try std.testing.expectEqualStrings("owned.example", owned_direct.connection.host);
    try std.testing.expectEqualStrings("owned-secret", owned_direct.connection.token.?);
    try std.testing.expectEqualStrings("owned-direct", owned_direct.command.instruction.rule_set.identifier);
    try std.testing.expectEqualStrings("owned.*", owned_direct.command.instruction.rule_set.pattern);
    try std.testing.expectEqualStrings("/bin/owned", owned_direct.command.instruction.rule_set.runner.direct.executable);
    try std.testing.expectEqualStrings("owned-arg", owned_direct.command.instruction.rule_set.runner.direct.args[0]);

    var workflow = "owned-workflow".*;
    var input = "target=owned".*;
    var awf_argv = [_][]const u8{ "rule", "set", "owned-awf", "*", "awf", workflow[0..], "--input", input[0..] };
    var owned_awf = try parse(allocator, awf_argv[0..], no_environment);
    defer owned_awf.deinit(allocator);
    @memset(workflow[0..], 'x');
    @memset(input[0..], 'x');
    try std.testing.expectEqualStrings("owned-workflow", owned_awf.command.instruction.rule_set.runner.awf.workflow);
    try std.testing.expectEqualStrings("target=owned", owned_awf.command.instruction.rule_set.runner.awf.inputs[0]);

    var prefix = "owned-prefix".*;
    var prefix_argv = [_][]const u8{ "rule", "list", "--prefix", prefix[0..] };
    var owned_prefix = try parse(allocator, prefix_argv[0..], no_environment);
    defer owned_prefix.deinit(allocator);
    @memset(prefix[0..], 'x');
    try std.testing.expectEqualStrings("owned-prefix", owned_prefix.rule_prefix.?);
}

test "connection options prefer flags then environment then defaults" {
    const allocator = std.testing.allocator;

    var defaults = try parse(allocator, &.{"health"}, no_environment);
    defer defaults.deinit(allocator);
    try std.testing.expectEqualStrings("127.0.0.1", defaults.connection.host);
    try std.testing.expectEqual(@as(u16, 5678), defaults.connection.port);
    try std.testing.expect(defaults.connection.token == null);
    try std.testing.expectEqual(OutputFormat.text, defaults.format);

    var environment = try parse(allocator, &.{"health"}, configured_environment);
    defer environment.deinit(allocator);
    try std.testing.expectEqualStrings("env.example", environment.connection.host);
    try std.testing.expectEqual(@as(u16, 4321), environment.connection.port);
    try std.testing.expectEqualStrings("environment-secret", environment.connection.token.?);

    var flags = try parse(allocator, &.{ "--host", "first.example", "--host=flag.example", "--port=1", "--port", "65535", "--token=first", "--token", "flag-secret", "--json", "health" }, configured_environment);
    defer flags.deinit(allocator);
    try std.testing.expectEqualStrings("flag.example", flags.connection.host);
    try std.testing.expectEqual(@as(u16, 65535), flags.connection.port);
    try std.testing.expectEqualStrings("flag-secret", flags.connection.token.?);
    try std.testing.expectEqual(OutputFormat.json, flags.format);

    try std.testing.expect(flags.connection.host.ptr != "flag.example".ptr);
    try std.testing.expect(environment.connection.host.ptr != "env.example".ptr);
    try std.testing.expect(environment.connection.token.?.ptr != "environment-secret".ptr);

    try std.testing.checkAllAllocationFailures(allocator, parse_owned_runner_with_allocation_failures, .{});
}

test "client parser rejects invalid connection and command arguments" {
    const allocator = std.testing.allocator;
    const Case = struct {
        argv: []const []const u8,
        getenv: GetenvFn = no_environment,
        expected: ClientParseError,
    };
    const cases = [_]Case{
        .{ .argv = &.{}, .expected = error.MissingOperand },
        .{ .argv = &.{"get"}, .expected = error.MissingOperand },
        .{ .argv = &.{ "get", "job", "trailing" }, .expected = error.UnknownSyntax },
        .{ .argv = &.{"unknown"}, .expected = error.UnknownSyntax },
        .{ .argv = &.{ "--unknown", "health" }, .expected = error.UnknownSyntax },
        .{ .argv = &.{ "--port", "abc", "health" }, .expected = error.InvalidPort },
        .{ .argv = &.{ "--port", "0", "health" }, .expected = error.InvalidPort },
        .{ .argv = &.{ "--port", "65536", "health" }, .expected = error.InvalidPort },
        .{ .argv = &.{ "--host=", "health" }, .expected = error.InvalidConnectionValue },
        .{ .argv = &.{"health"}, .getenv = malformed_port_environment, .expected = error.InvalidConnectionValue },
        .{ .argv = &.{ "set", "job", "not-a-timestamp" }, .expected = error.InvalidTimestamp },
        .{ .argv = &.{ "set", "job", "9223372036854775808" }, .expected = error.InvalidTimestamp },
        .{ .argv = &.{ "set", "job", "1969-12-31 23:59:59" }, .expected = error.InvalidTimestamp },
        .{ .argv = &.{ "set", "job", "2026-12-16 24:00:00" }, .expected = error.InvalidTimestamp },
        .{ .argv = &.{ "set", "job", "2026-12-16 12:60:00" }, .expected = error.InvalidTimestamp },
        .{ .argv = &.{ "set", "job", "2026-12-16 12:00:60" }, .expected = error.InvalidTimestamp },
        .{ .argv = &.{ "rule", "set", "id", "*", "shell" }, .expected = error.MissingRunnerArgument },
        .{ .argv = &.{ "rule", "set", "id", "*", "amqp", "dsn", "exchange" }, .expected = error.MissingRunnerArgument },
        .{ .argv = &.{ "rule", "set", "id", "*", "redis", "url", "command" }, .expected = error.MissingRunnerArgument },
        .{ .argv = &.{ "rule", "set", "id", "*", "direct" }, .expected = error.MissingRunnerArgument },
        .{ .argv = &.{ "rule", "set", "id", "*", "awf" }, .expected = error.MissingRunnerArgument },
        .{ .argv = &.{ "rule", "set", "id", "*", "http", "GET" }, .expected = error.MissingRunnerArgument },
    };

    for (cases) |case| {
        const actual = parse(allocator, case.argv, case.getenv);
        try std.testing.expectError(case.expected, actual);
        try std.testing.expect(std.mem.indexOf(u8, @errorName(case.expected), "diagnostic-secret") == null);
    }
}
