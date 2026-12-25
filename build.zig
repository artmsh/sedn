const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const reader_dep = b.dependency("clz_reader", .{ .target = target, .optimize = optimize });
    const reader = reader_dep.module("clz_reader");

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // File and pipe I/O goes straight to libc: no std.Io instance to set up at start.
        .link_libc = true,
    });
    mod.addImport("clz_reader", reader);
    const exe = b.addExecutable(.{ .name = "sedn", .root_module = mod });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run the unit, property and end-to-end tests");

    const unit_mod = b.createModule(.{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    unit_mod.addImport("clz_reader", reader);
    // A real grammar file as a property-test corpus.
    unit_mod.addAnonymousImport("grammar.edn", .{ .root_source_file = reader_dep.path("grammar.edn") });
    unit_mod.addAnonymousImport("config.edn", .{ .root_source_file = b.path("test/config.edn") });
    const unit = b.addTest(.{ .root_module = unit_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // Laws of the code on random input (src/property_gen.zig), in a binary of their own.
    const sedn = b.createModule(.{
        .root_source_file = b.path("src/property_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sedn.addImport("clz_reader", reader);
    const property_mod = b.createModule(.{
        .root_source_file = b.path("src/property_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    property_mod.addImport("clz_reader", reader);
    property_mod.addImport("sedn", sedn);
    const property = b.addTest(.{ .name = "property", .root_module = property_mod });
    const property_run = b.addRunArtifact(property);
    // Named here, or a result cached for another seed would stand for this one.
    for ([_][]const u8{ "SEDN_PROP_SEED", "SEDN_PROP_ITERATIONS", "SEDN_PROP_STATS" }) |name| {
        if (b.graph.environ_map.get(name)) |value| property_run.setEnvironmentVariable(name, value);
    }
    test_step.dependOn(&property_run.step);
    const property_step = b.step("property", "Run the property tests alone (part of test, so not in the gate)");
    property_step.dependOn(&property_run.step);

    // End to end: every test/*.sh, with the built binary as its argument. The other files of test/ and
    // the documents are what the scripts read.
    const files = testFiles(b) catch |err| std.process.fatal("cannot list test/: {t}", .{err});
    for (files) |script| {
        if (!std.mem.endsWith(u8, script, ".sh")) continue;
        const e2e = b.addSystemCommand(&.{"bash"});
        e2e.addFileArg(b.path(script));
        for (files) |read| {
            if (!std.mem.endsWith(u8, read, ".sh")) e2e.addFileInput(b.path(read));
        }
        for ([_][]const u8{ "README.md", "docs/GUIDE.md" }) |read| e2e.addFileInput(b.path(read));
        e2e.addFileArg(exe.getEmittedBin());
        test_step.dependOn(&e2e.step);
    }

    // Random documents, programs, files and hook calls beside a model of docs/GUIDE.md, in
    // babashka. SIM_SEED, SIM_COUNT and the rest are described in test/sim/main.clj.
    const sim = b.addSystemCommand(&.{ "bb", "-cp" });
    sim.addDirectoryArg(b.path("test"));
    sim.addArgs(&.{ "-m", "sim.main" });
    sim.addFileArg(exe.getEmittedBin());
    sim.has_side_effects = true;
    sim.stdio = .inherit;
    b.step("sim", "Simulate random edits against a model of the guide (needs bb)").dependOn(&sim.step);
}

/// The files directly in test/, sorted. zig keeps the outcome of this file until a name in test/ changes.
fn testFiles(b: *std.Build) ![]const []const u8 {
    const io = b.graph.io;
    b.dependOnDirectoryContents(b.path("test"));
    var dir = try b.root.openDir(io, "test", .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try files.append(b.allocator, b.fmt("test/{s}", .{entry.name}));
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    return files.items;
}
