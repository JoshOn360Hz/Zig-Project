const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Protocol modules do not execute on their own; they are imported by the server or main module.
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

    const main = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    main.addImport("http", http);
    main.addImport("socket", socket);
    main.addImport("websocket", websocket);
    main.addImport("server", server);

    const exe = b.addExecutable(.{ .name = "zig-ws", .root_module = main });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the WebSocket program");
    run_step.dependOn(&run.step);

    const test_step = b.step("test", "Run protocol tests");
    for ([_]*std.Build.Module{ http, websocket, server }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        const test_run = b.addRunArtifact(tests);
        test_step.dependOn(&test_run.step);
    }
}
