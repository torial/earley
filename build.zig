const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── Library module (what consumers import) ────────────────────────────────
    const earley_mod = b.addModule("earley", .{
        .root_source_file = b.path("src/root.zig"),
    });

    // ── Tests ─────────────────────────────────────────────────────────────────

    // Unit tests embedded in every source file (run via `zig build test`)
    const unit_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{
        .name = "unit",
        .root_module = unit_mod,
    });

    // Integration tests in test/
    const integ_mod = b.createModule(.{
        .root_source_file = b.path("test/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    integ_mod.addImport("earley", earley_mod);
    const integration_tests = b.addTest(.{
        .name = "integration",
        .root_module = integ_mod,
    });

    const run_unit = b.addRunArtifact(unit_tests);
    const run_integration = b.addRunArtifact(integration_tests);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&run_integration.step);

    // ── Examples ──────────────────────────────────────────────────────────────

    const examples = .{
        .{ "arithmetic", "Classic expression grammar — getting started" },
        .{ "json", "JSON grammar — real-world terminals" },
        .{ "ambiguous", "Ambiguous grammar — SPPF forest and detection" },
        .{ "repl", "Parser reuse across multiple inputs" },
    };

    inline for (examples) |ex| {
        const name = ex[0];
        const ex_mod = b.createModule(.{
            .root_source_file = b.path("examples/" ++ name ++ "/main.zig"),
            .target = target,
            .optimize = optimize,
        });
        ex_mod.addImport("earley", earley_mod);
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = ex_mod,
        });
        b.installArtifact(exe);

        const run = b.addRunArtifact(exe);
        const run_step = b.step(
            "example-" ++ name,
            "Run the '" ++ name ++ "' example: " ++ ex[1],
        );
        run_step.dependOn(&run.step);
    }
}
