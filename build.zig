const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // Milestone task & architecture options
    const task_str = b.option([]const u8, "task", "Milestone task to run (default: TASK-006)") orelse "TASK-006";
    const arch_str = b.option([]const u8, "arch", "Target architecture: x86_64 or aarch64 (default: x86_64)") orelse "x86_64";
    const is_aarch64 = std.mem.eql(u8, arch_str, "aarch64");
    if (!std.mem.eql(u8, arch_str, "x86_64") and !is_aarch64) {
        @panic("Unsupported -Darch value; expected x86_64 or aarch64");
    }

    const target = if (is_aarch64)
        b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .freestanding,
            .abi = .none,
        })
    else
        b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_sub = std.Target.x86.featureSet(&.{
                .mmx,
                .sse,
                .sse2,
                .avx,
                .avx2,
                .x87,
            }),
            .cpu_features_add = std.Target.x86.featureSet(&.{
                .soft_float,
            }),
        });
    const task_opts = b.addOptions();
    task_opts.addOption([]const u8, "task", task_str);
    task_opts.addOption([]const u8, "arch", arch_str);

    // Optional external initramfs.cpio and init_test.elf inputs (LazyPath, maker-safe)
    const initramfs_opt = b.option(std.Build.LazyPath, "initramfs", "Optional path to SVR4 newc initramfs.cpio");
    const init_test_opt = b.option(std.Build.LazyPath, "init_test", "Optional path to standalone init_test.elf");

    // Generate valid fallback archives/headers inside Zig's build cache via WriteFiles
    // so the configure phase never mutates the workspace directory.
    const wf = b.addWriteFiles();
    const empty_cpio =
        "07070100000000000000000000000000000000000000010000000000000000" ++
        "00000000000000000000000000000000000000000000000b00000000TRAILER!!!\x00\x00\x00\x00";
    const dummy_elf = [_]u8{
        0x7F, 'E',  'L',  'F',
        2,    1,    1,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        2,    0,    62,   0,
        1,    0,    0,    0,
        0,    0x10, 0x40, 0,
        0,    0,    0,    0,
        64,   0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        64,   0,    56,   0,
        0,    0,    0,    0,
        0,    0,    0,    0,
    };

    const initramfs_file = initramfs_opt orelse wf.add("initramfs.cpio", empty_cpio);
    const init_test_file = init_test_opt orelse wf.add("init_test.elf", &dummy_elf);
    const initramfs_zig = wf.add("initramfs.zig", "pub const data: []const u8 = @embedFile(\"initramfs_bin\");\n");
    const init_test_zig = wf.add("init_test.zig", "pub const data: []const u8 = @embedFile(\"init_test_bin\");\n");

    const initramfs_mod = b.createModule(.{
        .root_source_file = initramfs_zig,
    });
    initramfs_mod.addAnonymousImport("initramfs_bin", .{
        .root_source_file = initramfs_file,
    });

    const init_test_mod = b.createModule(.{
        .root_source_file = init_test_zig,
    });
    init_test_mod.addAnonymousImport("init_test_bin", .{
        .root_source_file = init_test_file,
    });

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path(if (is_aarch64) "src/aarch64_main.zig" else "src/main.zig"),
        .target = target,
        .optimize = optimize,
        .code_model = if (is_aarch64) .default else .kernel,
        .red_zone = false,
        .omit_frame_pointer = false,
    });
    kernel_mod.addOptions("task_config", task_opts);
    kernel_mod.addImport("initramfs", initramfs_mod);
    kernel_mod.addImport("init_test", init_test_mod);
    if (is_aarch64) {
        kernel_mod.addAssemblyFile(b.path("src/arch/aarch64/boot.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/aarch64/vectors.S"));
    } else {
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/boot.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/syscall_entry.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/isr.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/ap_trampoline.S"));
        kernel_mod.addAssemblyFile(b.path("src/arch/x86_64/uaccess_asm.S"));
    }

    const kernel = b.addExecutable(.{
        .name = if (is_aarch64) "tinux-aarch64" else "tinux",
        .root_module = kernel_mod,
        .use_llvm = true,
        .use_lld = true,
    });
    kernel.setLinkerScript(b.path(if (is_aarch64) "linker_aarch64.ld" else "linker.ld"));
    kernel.entry = .{ .symbol_name = if (is_aarch64) "_start_el1" else "_start32" };
    b.installArtifact(kernel);

    // Host-side unit tests for architecture-independent kernel logic & ABI layouts
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/host_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const host_tests = b.addTest(.{
        .name = "tinux-host-tests",
        .root_module = test_mod,
    });
    const run_host_tests = b.addRunArtifact(host_tests);

    const test_step = b.step("test", "Run host-side kernel module unit tests");
    test_step.dependOn(&run_host_tests.step);
}
