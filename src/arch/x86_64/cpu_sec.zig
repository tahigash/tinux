// CPU hardware protection enforcement (CR0.WP, IA32_EFER.NXE, CR4.SMEP, CR4.SMAP),
// Ring 0 negative fault self-tests, and /proc/security telemetry.
const std = @import("std");
const builtin = @import("builtin");
const percpu = @import("percpu.zig");
const extable = @import("extable.zig");

pub const CR0_WP: u64 = 1 << 16;
pub const CR4_SMEP: u64 = 1 << 20;
pub const CR4_SMAP: u64 = 1 << 21;
pub const EFER_NXE: u64 = 1 << 11;
pub const RFLAGS_AC: u64 = 1 << 18;
pub const MSR_IA32_EFER: u32 = 0xC000_0080;

pub const CpuSecCaps = struct {
    nx_supported: bool = false,
    smep_supported: bool = false,
    smap_supported: bool = false,
};

pub const SelfTestResults = struct {
    ran: bool = false,
    wp_ro_blocked: bool = false,
    smap_blocked: bool = false,
    smep_blocked: bool = false,
    kstack_guard_blocked: bool = false,
    uaccess_efault_recovered: bool = false,
    kernel_wx_violations: usize = 0,
};

var detected_caps: CpuSecCaps = .{};
var wp_active: bool = false;
var nxe_active: bool = false;
var smep_active: bool = false;
var smap_active: bool = false;
var hardened_cpus: std.atomic.Value(u32) = .init(0);
var selftests: SelfTestResults = .{};

const RO_PROBE_SENTINEL: [1]u64 align(8) linksection(".rodata") = .{0x5449_4E55_5852_4F21};

const asm_probes = if (builtin.os.tag == .freestanding) struct {
    extern fn uaccessCopyRaw(dst: [*]u8, src: [*]const u8, len: usize, use_smap: u8) callconv(.c) usize;
    extern fn uaccessProbeUserByte(addr: usize, use_smap: u8) callconv(.c) isize;
    extern fn uaccessProbeRawNoStac(addr: usize) callconv(.c) isize;
    extern fn kernelWriteRoProbe(addr: usize, val: u64) callconv(.c) isize;
    extern fn kernelExecUserProbe(user_addr: usize, fixup_slot: *usize) callconv(.c) isize;
} else struct {};

pub fn decodeCpuidFeatures(ext_edx: u32, leaf7_ebx: u32) CpuSecCaps {
    return .{
        .nx_supported = (ext_edx & (@as(u32, 1) << 20)) != 0,
        .smep_supported = (leaf7_ebx & (@as(u32, 1) << 7)) != 0,
        .smap_supported = (leaf7_ebx & (@as(u32, 1) << 20)) != 0,
    };
}

fn cpuid(leaf: u32, subleaf: u32) struct { eax: u32, ebx: u32, ecx: u32, edx: u32 } {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [in_eax] "{eax}" (leaf),
          [in_ecx] "{ecx}" (subleaf),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

inline fn readCr0() u64 {
    return asm volatile ("mov %%cr0, %[ret]"
        : [ret] "=r" (-> u64),
    );
}

inline fn writeCr0(val: u64) void {
    asm volatile ("mov %[val], %%cr0"
        :
        : [val] "r" (val),
        : .{ .memory = true }
    );
}

inline fn readCr4() u64 {
    return asm volatile ("mov %%cr4, %[ret]"
        : [ret] "=r" (-> u64),
    );
}

inline fn writeCr4(val: u64) void {
    asm volatile ("mov %[val], %%cr4"
        :
        : [val] "r" (val),
        : .{ .memory = true }
    );
}

inline fn rdmsrLocal(msr: u32) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdmsr"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [msr] "{ecx}" (msr),
    );
    return (@as(u64, high) << 32) | @as(u64, low);
}

inline fn wrmsrLocal(msr: u32, val: u64) void {
    const low: u32 = @truncate(val);
    const high: u32 = @truncate(val >> 32);
    asm volatile ("wrmsr"
        :
        : [msr] "{ecx}" (msr),
          [low] "{eax}" (low),
          [high] "{edx}" (high),
        : .{ .memory = true }
    );
}

pub fn enableHardwareProtectionsForCpu() void {
    if (comptime builtin.os.tag != .freestanding) return;

    const max_std = cpuid(0, 0).eax;
    const max_ext = cpuid(0x8000_0000, 0).eax;
    const ext_edx: u32 = if (max_ext >= 0x8000_0001) cpuid(0x8000_0001, 0).edx else 0;
    const leaf7_ebx: u32 = if (max_std >= 7) cpuid(7, 0).ebx else 0;
    const caps = decodeCpuidFeatures(ext_edx, leaf7_ebx);
    detected_caps = caps;

    var cr0 = readCr0();
    cr0 |= CR0_WP;
    writeCr0(cr0);

    var efer = rdmsrLocal(MSR_IA32_EFER);
    if (caps.nx_supported) {
        efer |= EFER_NXE;
        wrmsrLocal(MSR_IA32_EFER, efer);
    }

    var cr4 = readCr4();
    if (caps.smep_supported) cr4 |= CR4_SMEP;
    if (caps.smap_supported) cr4 |= CR4_SMAP;
    writeCr4(cr4);

    // Clear RFLAGS.AC if SMAP was enabled.
    if (caps.smap_supported) {
        asm volatile ("clac" ::: .{ .memory = true });
    }

    const live_cr0 = readCr0();
    const live_cr4 = readCr4();
    const live_efer = rdmsrLocal(MSR_IA32_EFER);

    @atomicStore(bool, &wp_active, (live_cr0 & CR0_WP) != 0, .release);
    @atomicStore(bool, &nxe_active, (live_efer & EFER_NXE) != 0, .release);
    @atomicStore(bool, &smep_active, (live_cr4 & CR4_SMEP) != 0, .release);
    @atomicStore(bool, &smap_active, (live_cr4 & CR4_SMAP) != 0, .release);
    _ = hardened_cpus.fetchAdd(1, .acq_rel);
}

pub inline fn isWpEnabled() bool {
    return @atomicLoad(bool, &wp_active, .acquire);
}

pub inline fn isNxeEnabled() bool {
    return @atomicLoad(bool, &nxe_active, .acquire);
}

pub inline fn isSmepEnabled() bool {
    return @atomicLoad(bool, &smep_active, .acquire);
}

pub inline fn isSmapEnabled() bool {
    return @atomicLoad(bool, &smap_active, .acquire);
}

pub fn hardenedCpuCount() u32 {
    return hardened_cpus.load(.acquire);
}

pub fn getSelfTestResults() SelfTestResults {
    return selftests;
}

pub fn runKernelSecuritySelfTests() void {
    if (comptime builtin.os.tag != .freestanding) return;

    const pmm = @import("../../mm/pmm.zig");
    const vmm = @import("../../mm/vmm.zig");
    const kstack = @import("../../mm/kstack.zig");

    var res: SelfTestResults = .{ .ran = true };

    // 1. Verify CR0.WP blocks Ring 0 write to read-only .rodata sentinel via extable recovery.
    const ro_ptr = @intFromPtr(&RO_PROBE_SENTINEL);
    const wp_rc = asm_probes.kernelWriteRoProbe(ro_ptr, 0xDEAD_BEEF_CAFE_BABE);
    const intact = @as(*const volatile u64, &RO_PROBE_SENTINEL[0]).* == 0x5449_4E55_5852_4F21;
    res.wp_ro_blocked = (wp_rc == -14) and intact;

    // 2. Verify guarded kernel stack bottom guard page is unmapped and faults safely.
    if (kstack.alloc()) |gs| {
        const kpml4 = vmm.getKernelPml4Phys();
        const is_unmapped = vmm.translate(kpml4, gs.guard_bottom) == null;
        const guard_rc = asm_probes.uaccessProbeRawNoStac(gs.guard_bottom);
        res.kstack_guard_blocked = is_unmapped and (guard_rc == -14);
        kstack.free(gs.top);
    }

    // 3. Verify uaccessCopyRaw recovers cleanly from unmapped user read.
    var scratch: [16]u8 = @splat(0);
    const smap_flag: u8 = if (isSmapEnabled()) 1 else 0;
    const rem = asm_probes.uaccessCopyRaw(&scratch, @ptrFromInt(0x0000_0000_5000_0000), scratch.len, smap_flag);
    res.uaccess_efault_recovered = (rem == scratch.len);

    // 4 & 5. Temporary user PML4 with a mapped user code byte (0xC3 = ret) at 0x0040_0000
    // to prove SMAP blocks unbracketed Ring 0 reads (while stac/clac succeeds) and SMEP blocks execution.
    const kpml4 = vmm.getKernelPml4Phys();
    if (vmm.createFreshUserPml4()) |tmp_pml4| {
        if (pmm.allocZeroedPage()) |user_phys| {
            const page_bytes = @as([*]u8, @ptrFromInt(vmm.physToKernelVirt(user_phys)))[0..vmm.PAGE_SIZE];
            page_bytes[0] = 0xC3; // ret

            const test_vaddr: usize = 0x0040_0000;
            if (vmm.mapPage(tmp_pml4, test_vaddr, user_phys, vmm.PTE_PRESENT | vmm.PTE_USER)) {
                vmm.loadCr3(tmp_pml4);

                if (isSmapEnabled()) {
                    const smap_rc = asm_probes.uaccessProbeRawNoStac(test_vaddr);
                    const stac_rc = asm_probes.uaccessProbeUserByte(test_vaddr, 1);
                    res.smap_blocked = (smap_rc == -14) and (stac_rc == 0xC3);
                } else {
                    res.smap_blocked = false;
                }

                if (isSmepEnabled()) {
                    const slot = &percpu.current().smep_probe_fixup;
                    const smep_rc = asm_probes.kernelExecUserProbe(test_vaddr, slot);
                    res.smep_blocked = (smep_rc == -14) and (slot.* == 0);
                } else {
                    res.smep_blocked = false;
                }

                vmm.loadCr3(kpml4);
            } else {
                pmm.decRef(user_phys);
            }
        }
        vmm.destroyUserPml4(tmp_pml4);
    }

    res.kernel_wx_violations = vmm.auditKernelWx();
    selftests = res;
}

pub fn formatProcSecurity(out: []u8) []const u8 {
    const kstack = @import("../../mm/kstack.zig");
    const st = getSelfTestResults();
    return std.fmt.bufPrint(
        out,
        "cr0_wp: {d}\n" ++
            "efer_nxe: {d}\n" ++
            "cr4_smep: {d}\n" ++
            "cr4_smap: {d}\n" ++
            "ap_hardened_cpus: {d}\n" ++
            "extable_entries: {d}\n" ++
            "extable_recoveries: {d}\n" ++
            "kstack_guard_pages: {d}\n" ++
            "kernel_wx_violations: {d}\n" ++
            "selftest_ran: {d}\n" ++
            "selftest_wp_ro_blocked: {d}\n" ++
            "selftest_smap_blocked: {d}\n" ++
            "selftest_smep_blocked: {d}\n" ++
            "selftest_kstack_guard_blocked: {d}\n" ++
            "selftest_uaccess_efault_recovered: {d}\n",
        .{
            @intFromBool(isWpEnabled()),
            @intFromBool(isNxeEnabled()),
            @intFromBool(isSmepEnabled()),
            @intFromBool(isSmapEnabled()),
            hardenedCpuCount(),
            extable.entryCount(),
            extable.getRecoveryCount(),
            kstack.activeGuardPageCount(),
            st.kernel_wx_violations,
            @intFromBool(st.ran),
            @intFromBool(st.wp_ro_blocked),
            @intFromBool(st.smap_blocked),
            @intFromBool(st.smep_blocked),
            @intFromBool(st.kstack_guard_blocked),
            @intFromBool(st.uaccess_efault_recovered),
        },
    ) catch out[0..0];
}
