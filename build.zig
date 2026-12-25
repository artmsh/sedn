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

    // End to end: the installed binary against scratch files.
    for ([_][]const u8{ "test/e2e.sh", "test/hook.sh", "test/files.sh" }) |script| {
        const e2e = b.addSystemCommand(&.{"bash"});
        e2e.addFileArg(b.path(script));
        e2e.addFileInput(b.path("test/lib.bash"));
        e2e.addFileArg(exe.getEmittedBin());
        test_step.dependOn(&e2e.step);
    }
}
