const std = @import("std");

/// Configure the executable, named modules, and run and test build steps.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const http = b.addModule("http", .{
        .root_source_file = b.path("src/http.zig"),
        .target = target,
        .optimize = optimize,
    });
    const socket = b.addModule("socket", .{
        .root_source_file = b.path("src/socket.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const websocket = b.addModule("websocket", .{
        .root_source_file = b.path("src/websocket.zig"),
        .target = target,
        .optimize = optimize,
    });
    websocket.addImport("socket", socket);
    const server = b.addModule("server", .{
        .root_source_file = b.path("src/server.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    server.addImport("http", http);
    server.addImport("socket", socket);
    server.addImport("websocket", websocket);

    const exe = b.addExecutable(.{
        .name = "zig-ws",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("http", http);
    exe.root_module.addImport("socket", socket);
    exe.root_module.addImport("websocket", websocket);
    exe.root_module.addImport("server", server);
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the WebSocket program");
    run_step.dependOn(&run.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    tests.root_module.addImport("http", http);
    tests.root_module.addImport("socket", socket);
    tests.root_module.addImport("websocket", websocket);
    tests.root_module.addImport("server", server);
    const test_run = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run protocol tests");
    test_step.dependOn(&test_run.step);
}
