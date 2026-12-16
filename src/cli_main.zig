const std = @import("std");
const interfaces = @import("interfaces.zig");
const client = interfaces.client;

pub fn main(init: std.process.Init) !void {
    var out_buf: [4096]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const outcome = invoke(init, &out.interface, &err.interface) catch |failure| {
        err.interface.print("output: {s}\n", .{@errorName(failure)}) catch {};
        err.interface.flush() catch {};
        std.process.exit(@backingInt(client.ClientOutcome.output_failure));
    };
    if (outcome != .success) std.process.exit(@backingInt(outcome));
}

fn invoke(init: std.process.Init, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !client.ClientOutcome {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var parsed = interfaces.client_cli.parse_with_environment(init.gpa, argv[1..], .{
        .host = init.environ_map.get("ZTICK_HOST"),
        .port = init.environ_map.get("ZTICK_PORT"),
        .token = init.environ_map.get("ZTICK_TOKEN"),
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            if (err == error.InvalidRuleIdentifierOrPattern) {
                try stderr.writeAll("input: rule identifier and pattern must be nonempty and contain no whitespace\n");
            } else {
                try stderr.print("input: {s}\n", .{@errorName(err)});
            }
            try stderr.flush();
            return .invalid_input;
        },
    };
    defer parsed.deinit(init.gpa);
    return client.run(init.gpa, init.io, &parsed, stdout, stderr);
}
