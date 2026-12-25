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

    // End to end: the installed binary against scratch files.
    for ([_][]const u8{ "test/e2e.sh", "test/hook.sh", "test/files.sh", "test/edn.sh", "test/large.sh", "test/docs.sh" }) |script| {
        const e2e = b.addSystemCommand(&.{"bash"});
        e2e.addFileArg(b.path(script));
        for ([_][]const u8{ "test/lib.bash", "test/edn-table.txt", "README.md", "docs/GUIDE.md" }) |read| e2e.addFileInput(b.path(read));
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
