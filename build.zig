const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Track the optional TLS source so adding or removing it invalidates the build configuration.
    const tls_path = "src/infrastructure/tls_context.zig";
    b.dependOnFileMetadata(b.path(tls_path));
    const openssl = if (b.root.access(b.graph.io, tls_path, .{})) |_| blk: {
        const translator = @import("translate_c").Translator.init(b.dependency("translate_c", .{}), .{
            .name = "openssl",
            .c_source_file = b.path("src/infrastructure/openssl.h"),
            .target = target,
            .optimize = optimize,
            .link_system_libs = &.{ .{ .name = "ssl" }, .{ .name = "crypto" } },
        });
        break :blk translator.mod;
    } else |_| null;

    const amqp_int = b.option(bool, "amqp-integration", "Run AMQP integration tests against a real broker") orelse false;
    const redis_int = b.option(bool, "redis-integration", "Run Redis integration tests against a real broker") orelse false;

    // Single source of truth for the version: build.zig.zon. `src/version.zig`
    // re-exports `build_options.version`, so every consumer (CLI, telemetry,
    // OpenAPI spec) sees the ZON value.
    const zon = @import("build.zig.zon");

    const build_options = b.addOptions();
    build_options.addOption(bool, "amqp_integration", amqp_int);
    build_options.addOption(bool, "redis_integration", redis_int);
    build_options.addOption([]const u8, "version", zon.version);
    const build_options_module = build_options.createModule();

    // The SDK exposes a release switch and selects safe mode for optimized builds (ADR-0004).
    const otel_dep = b.dependency("opentelemetry", .{ .target = target, .release = optimize != .debug });
    const otel_module = otel_dep.module("sdk");

    // zig-cli dependency (sam701/zig-cli) for argument parsing, --version,
    // --help, and subcommand dispatch.
    const cli_dep = b.dependency("cli", .{ .target = target, .optimize = optimize });
    const cli_module = cli_dep.module("cli");

    // Helper to register the standard module imports on a freshly-created module.
    const ModuleDeps = struct {
        otel: *std.Build.Module,
        cli: *std.Build.Module,
        build_options: *std.Build.Module,

        fn install(self: @This(), m: *std.Build.Module) void {
            m.addImport("opentelemetry", self.otel);
            m.addImport("cli", self.cli);
            m.addImport("build_options", self.build_options);
        }
    };
    const deps = ModuleDeps{
        .otel = otel_module,
        .cli = cli_module,
        .build_options = build_options_module,
    };

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    deps.install(root_module);

    const exe = b.addExecutable(.{
        .name = "ztick",
        .root_module = root_module,
    });
    // Workaround: glibc 2.43+r22 ships .sframe with R_X86_64_PC64 relocations
    // that Zig's self-hosted linker cannot handle (ziglang/zig#31272)
    exe.use_llvm = true;
    if (openssl) |mod| exe.root_module.addImport("openssl", mod);
    b.installArtifact(exe);

    const client = b.addExecutable(.{
        .name = "ztick-cli",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const install_client = b.addInstallArtifact(client, .{});
    b.getInstallStep().dependOn(&install_client.step);
    b.step("ztick-cli", "Build and install the TCP client").dependOn(&install_client.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run ztick");
    run_step.dependOn(&run_cmd.step);

    // Per-layer test steps
    const layer_tests = [_]struct { name: []const u8, desc: []const u8, path: []const u8 }{
        .{ .name = "test-domain", .desc = "Run domain layer tests", .path = "src/domain.zig" },
        .{ .name = "test-application", .desc = "Run application layer tests", .path = "src/application.zig" },
        .{ .name = "test-infrastructure", .desc = "Run infrastructure layer tests", .path = "src/infrastructure.zig" },
        .{ .name = "test-interfaces", .desc = "Run interfaces layer tests", .path = "src/interfaces.zig" },
    };

    // "test" step: all layers + main.zig integration tests
    const test_step = b.step("test", "Run all unit tests");
    for (layer_tests) |layer| {
        const layer_module = b.createModule(.{
            .root_source_file = b.path(layer.path),
            .target = target,
            .optimize = optimize,
        });
        deps.install(layer_module);
        const layer_test = b.addTest(.{ .root_module = layer_module });
        layer_test.use_llvm = true;
        if (std.mem.eql(u8, layer.name, "test-infrastructure") or std.mem.eql(u8, layer.name, "test-interfaces")) {
            if (openssl) |mod| layer_test.root_module.addImport("openssl", mod);
        }
        const run_layer_test = b.addRunArtifact(layer_test);
        test_step.dependOn(&run_layer_test.step);
        const step = b.step(layer.name, layer.desc);
        step.dependOn(&run_layer_test.step);
    }
    // main.zig integration tests
    const main_test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    deps.install(main_test_module);
    const main_tests = b.addTest(.{ .root_module = main_test_module });
    main_tests.use_llvm = true;
    if (openssl) |mod| main_tests.root_module.addImport("openssl", mod);
    const run_main_tests = b.addRunArtifact(main_tests);
    test_step.dependOn(&run_main_tests.step);

    // Functional tests
    const functional_module = b.createModule(.{
        .root_source_file = b.path("src/functional_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    deps.install(functional_module);
    const functional_test = b.addTest(.{
        .root_module = functional_module,
    });
    functional_test.use_llvm = true;
    if (openssl) |mod| functional_test.root_module.addImport("openssl", mod);
    const run_functional = b.addRunArtifact(functional_test);
    run_functional.step.dependOn(b.getInstallStep());
    const functional_step = b.step("test-functional", "Run functional tests");
    functional_step.dependOn(&run_functional.step);

    // test-all: unit + functional
    const test_all_step = b.step("test-all", "Run all unit and functional tests");
    test_all_step.dependOn(test_step);
    test_all_step.dependOn(&run_functional.step);

    // Format check
    const fmt_paths = b.pathList(&.{ "build.zig", "build.zig.zon", "src" });
    const fmt = b.addFmt(.{ .paths = fmt_paths });
    const fmt_step = b.step("fmt", "Format source files");
    fmt_step.dependOn(&fmt.step);

    const fmt_check = b.addFmt(.{ .paths = fmt_paths, .check = true });
    const fmt_check_step = b.step("fmt-check", "Check source formatting");
    fmt_check_step.dependOn(&fmt_check.step);

    // Sanitizer test steps (safety checks + thread sanitizer)
    const sanitize_step = b.step("test-sanitize", "Run all tests with sanitizers enabled");
    for (layer_tests) |layer| {
        const san_module = b.createModule(.{
            .root_source_file = b.path(layer.path),
            .target = target,
            .optimize = .debug,
            .sanitize_c = .full,
            .sanitize_thread = true,
        });
        deps.install(san_module);
        san_module.addEmbedPath(b.path("."));
        const san_test = b.addTest(.{ .root_module = san_module });
        san_test.use_llvm = true;
        if (std.mem.eql(u8, layer.name, "test-infrastructure") or std.mem.eql(u8, layer.name, "test-interfaces")) {
            if (openssl) |mod| san_test.root_module.addImport("openssl", mod);
        }
        const run_san_test = b.addRunArtifact(san_test);
        sanitize_step.dependOn(&run_san_test.step);
    }
    // main.zig sanitizer tests
    const san_main_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .debug,
        .sanitize_c = .full,
        .sanitize_thread = true,
    });
    deps.install(san_main_module);
    const san_main_tests = b.addTest(.{ .root_module = san_main_module });
    san_main_tests.use_llvm = true;
    if (openssl) |mod| san_main_tests.root_module.addImport("openssl", mod);
    sanitize_step.dependOn(&b.addRunArtifact(san_main_tests).step);
    // functional sanitizer tests
    const san_func_module = b.createModule(.{
        .root_source_file = b.path("src/functional_tests.zig"),
        .target = target,
        .optimize = .debug,
        .sanitize_c = .full,
        .sanitize_thread = true,
    });
    deps.install(san_func_module);
    const san_func_test = b.addTest(.{ .root_module = san_func_module });
    san_func_test.use_llvm = true;
    if (openssl) |mod| san_func_test.root_module.addImport("openssl", mod);
    const run_san_func = b.addRunArtifact(san_func_test);
    run_san_func.step.dependOn(b.getInstallStep());
    sanitize_step.dependOn(&run_san_func.step);
}
