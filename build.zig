const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const de_mod = b.addModule("desktop_entry", .{
        .root_source_file = b.path( "lib/desktop_entry/root.zig")
,                    .target = target,
            .optimize = optimize,

    });
    const bd_mod = b.addModule("base_directory", .{
        .root_source_file = b.path("lib/base_directory/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const docs_step = b.step("docs", "Generate the documentation");

    const de_lib = b.addLibrary(.{
        .name = "desktop_entry",
        .root_module = de_mod,
    });

    const bd_lib = b.addLibrary(.{
        .name = "base_directory",
        .root_module = bd_mod,
    });

    const de_docs = b.addInstallDirectory(.{
        .source_dir = de_lib.getEmittedDocs(),
        .install_dir = .{ .custom = "docs/lib" },
        .install_subdir = "desktop_entry",
    });

    docs_step.dependOn(&de_docs.step);

    const bd_docs = b.addInstallDirectory(.{
        .source_dir = bd_lib.getEmittedDocs(),
        .install_dir = .{ .custom = "docs/lib" },
        .install_subdir = "base_directory",
    });

    docs_step.dependOn(&bd_docs.step);

    const test_step = b.step("test", "Run the test suite");

    const de_test = b.addTest(.{
        .name = "Desktop Entry",
        .root_module = de_mod,
    });

    test_step.dependOn(&b.addRunArtifact(de_test).step);

    const bd_test = b.addTest(.{
        .name = "Base Directory",
        .root_module = bd_mod,
    });

    test_step.dependOn(&b.addRunArtifact(bd_test).step);

    const de_spec_test = b.addTest(.{
        .name = "Desktop Entry Conformance",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/desktop_entry.zig"),
            .optimize = optimize,
            .target = target,
        .imports = &.{
            .{ .name = "desktop_entry", .module = de_mod }
        },
        }),
    });

    test_step.dependOn(&b.addRunArtifact(de_spec_test).step);

    const check_step = b.step("check", "Run code quality checks");

    const fmt = b.addFmt(.{
        .check = true,
        .paths = &.{"lib/"},
    });
    check_step.dependOn(&fmt.step);
}
