const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Add near-sdk-zig dependency
    const near_sdk_dep = b.dependency("near_sdk_zig", .{
        .target = target,
        .optimize = optimize,
    });
    
    const near_sdk_module = near_sdk_dep.module("near_sdk_zig");

    // Check if building for WASM
    const is_wasm = target.result.cpu.arch == .wasm32;

    // Add WASM build step (this is the main build target for NEAR contracts)
    const wasm_step = b.step("wasm", "Build WASM contract");

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        // NEAR VM only supports MVP WASM
        // Explicitly disable bulk_memory and sign_ext features
        .cpu_features_sub = std.Target.wasm.featureSet(&.{
            .bulk_memory,
            .sign_ext,
            .mutable_globals,
            .multivalue,
            .reference_types,
        }),
    });

    const wasm = b.addExecutable(.{
        .name = "contract",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .imports = &.{
                .{ .name = "near_sdk_zig", .module = near_sdk_module },
            },
        }),
    });

    // WASM-specific settings for NEAR contracts
    wasm.root_module.export_symbol_names = &.{
        // Export contract entry points from the fungible token example
        "new",
        "ft_transfer",
        "ft_balance_of",
        "ft_total_supply",
        "ft_metadata",
    };
    wasm.entry = .disabled; // No _start entry point
    wasm.root_module.red_zone = false; // Disable red zone for WASM

    const wasm_install = b.addInstallArtifact(wasm, .{
        .dest_dir = .{ .override = .{ .custom = "lib" } },
    });
    
    wasm_step.dependOn(&wasm_install.step);

    // Also add a test build (only for native targets)
    if (!is_wasm) {
        const run_mod_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = b.graph.host,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "near_sdk_zig", .module = near_sdk_module },
                },
            }),
        });

        const test_step = b.step("test", "Run tests");
        test_step.dependOn(&b.addRunArtifact(run_mod_tests).step);
    }
}
