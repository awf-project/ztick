pub const config = @import("interfaces/config.zig");
pub const cli = @import("interfaces/cli.zig");
pub const client = @import("interfaces/client.zig");
pub const client_cli = @import("interfaces/client_cli.zig");
pub const dump = @import("interfaces/dump.zig");

test {
    _ = client;
    _ = client_cli;
}
