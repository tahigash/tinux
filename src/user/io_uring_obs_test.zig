// Copyright (c) 2026 Tinux Project Developers
// Dual-licensed under MIT or Apache-2.0
// Clean-sheet Ring 3 TASK-036 verifier: io_uring setup/mmap/batch file R/W,
// IOSQE_IO_LINK -ECANCELED propagation, fixed buffers/files, async POLL_ADD,
// epoll integration, per-CPU syscall profiler & stack unwinder telemetry.

const std = @import("std");

const SYS_READ: usize = 0;
const SYS_WRITE: usize = 1;
const SYS_CLOSE: usize = 3;
const SYS_MMAP: usize = 9;
const SYS_MUNMAP: usize = 11;
const SYS_NANOSLEEP: usize = 35;
const SYS_GETPID: usize = 39;
const SYS_FORK: usize = 57;
const SYS_WAIT4: usize = 61;
const SYS_MKDIR: usize = 83;
const SYS_SCHED_SETAFFINITY: usize = 203;
const SYS_EXIT_GROUP: usize = 231;
const SYS_EPOLL_WAIT: usize = 232;
const SYS_EPOLL_CTL: usize = 233;
const SYS_OPENAT: usize = 257;
const SYS_EPOLL_CREATE1: usize = 291;
const SYS_PIPE2: usize = 293;
const SYS_IO_URING_SETUP: usize = 425;
const SYS_IO_URING_ENTER: usize = 426;
const SYS_IO_URING_REGISTER: usize = 427;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;
const O_RDWR: usize = 2;
const O_CREAT: usize = 0o100;
const O_TRUNC: usize = 0o1000;

const PROT_READ: usize = 0x1;
const PROT_WRITE: usize = 0x2;
const MAP_SHARED: usize = 0x01;

const POLLIN: u32 = 0x0001;
const EPOLLIN: u32 = 0x0001;
const EPOLL_CTL_ADD: usize = 1;

const EBADF: i32 = -9;
const EINVAL: i32 = -22;
const ECANCELED: i32 = -125;
const EEXIST: isize = -17;

const IORING_OFF_SQ_RING: usize = 0;
const IORING_OFF_SQES: usize = 0x1000_0000;
const IORING_FEAT_SINGLE_MMAP: u32 = 1 << 0;
const IORING_ENTER_GETEVENTS: u32 = 1 << 0;
const IORING_REGISTER_BUFFERS: usize = 0;
const IORING_UNREGISTER_BUFFERS: usize = 1;
const IORING_REGISTER_FILES: usize = 2;
const IORING_UNREGISTER_FILES: usize = 3;

const IOSQE_FIXED_FILE: u8 = 1 << 0;
const IOSQE_IO_LINK: u8 = 1 << 2;

const IORING_OP_NOP: u8 = 0;
const IORING_OP_FSYNC: u8 = 3;
const IORING_OP_READ_FIXED: u8 = 4;
const IORING_OP_WRITE_FIXED: u8 = 5;
const IORING_OP_POLL_ADD: u8 = 6;
const IORING_OP_READ: u8 = 22;
const IORING_OP_WRITE: u8 = 23;

const IoSqringOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    ring_mask: u32 = 0,
    ring_entries: u32 = 0,
    flags: u32 = 0,
    dropped: u32 = 0,
    array: u32 = 0,
    resv1: u32 = 0,
    user_addr: u64 = 0,
};

const IoCqringOffsets = extern struct {
    head: u32 = 0,
    tail: u32 = 0,
    ring_mask: u32 = 0,
    ring_entries: u32 = 0,
    overflow: u32 = 0,
    cqes: u32 = 0,
    flags: u32 = 0,
    resv1: u32 = 0,
    user_addr: u64 = 0,
};

const IoUringParams = extern struct {
    sq_entries: u32 = 0,
    cq_entries: u32 = 0,
    flags: u32 = 0,
    sq_thread_cpu: u32 = 0,
    sq_thread_idle: u32 = 0,
    features: u32 = 0,
    wq_fd: u32 = 0,
    resv: [3]u32 = @splat(0),
    sq_off: IoSqringOffsets = .{},
    cq_off: IoCqringOffsets = .{},
};

const IoUringSqe = extern struct {
    opcode: u8 = 0,
    flags: u8 = 0,
    ioprio: u16 = 0,
    fd: i32 = -1,
    off: u64 = 0,
    addr: u64 = 0,
    len: u32 = 0,
    op_flags: u32 = 0,
    user_data: u64 = 0,
    buf_index: u16 = 0,
    personality: u16 = 0,
    splice_fd_in: i32 = 0,
    addr3: u64 = 0,
    __pad2: u64 = 0,
};

const IoUringCqe = extern struct {
    user_data: u64 = 0,
    res: i32 = 0,
    flags: u32 = 0,
};

const Iovec = extern struct {
    iov_base: usize = 0,
    iov_len: usize = 0,
};

const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,
};

const EpollEvent = extern struct {
    events: u32 = 0,
    data: u64 align(4) = 0,
};

var params: IoUringParams = .{};
var wr_buf: [64]u8 = @splat(0);
var rd_buf: [64]u8 = @splat(0);
var fixed0: [64]u8 = @splat(0);
var fixed1: [64]u8 = @splat(0);
var proc_buf: [2048]u8 = undefined;
var ep_events: [4]EpollEvent = @splat(.{});
var pipe_fds: [2]i32 = .{ -1, -1 };
var reg_fds: [2]i32 = .{ -1, -1 };
var reg_iovs: [2]Iovec = @splat(.{});
var aff_mask: u64 = 0;
var wait_status: i32 = 0;

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ andq $-16, %rsp
        \\ call ioUringObsTestMain
    );
}

inline fn sys0(num: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys1(num: usize, a1: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys2(num: usize, a1: usize, a2: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys3(num: usize, a1: usize, a2: usize, a3: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys4(num: usize, a1: usize, a2: usize, a3: usize, a4: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

inline fn sys6(num: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize, a6: usize) isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [num] "{rax}" (num),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
          [a6] "{r9}" (a6),
        : .{ .rcx = true, .r11 = true, .memory = true }
    );
}

fn writeStdout(msg: []const u8) void {
    _ = sys3(SYS_WRITE, 1, @intFromPtr(msg.ptr), msg.len);
}

fn fail(code: usize, msg: []const u8) noreturn {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[TINUX_URING_TEST] FAIL code={d}: {s}\n", .{ code, msg }) catch "[TINUX_URING_TEST] FAIL\n";
    writeStdout(line);
    _ = sys1(SYS_EXIT_GROUP, code);
    unreachable;
}

fn check(cond: bool, code: usize, msg: []const u8) void {
    if (!cond) fail(code, msg);
}

fn mkdirOk(path: [*:0]const u8) void {
    const r = sys2(SYS_MKDIR, @intFromPtr(path), 0o755);
    check(r == 0 or r == EEXIST, 1, "mkdir");
}

fn readProcFile(path: [*:0]const u8) []const u8 {
    const fd = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr(path), O_RDONLY, 0);
    check(fd >= 0, 90, "open proc file");
    const ufd: usize = @intCast(fd);
    const n = sys3(SYS_READ, ufd, @intFromPtr(&proc_buf), proc_buf.len);
    _ = sys1(SYS_CLOSE, ufd);
    check(n > 0, 91, "read proc file");
    return proc_buf[0..@intCast(n)];
}

const UserRing = struct {
    fd: usize,
    ring_addr: usize,
    sqes_addr: usize,
    sq_mask: u32,
    cq_mask: u32,

    fn setup(entries: u32) UserRing {
        params = .{};
        const rfd = sys2(SYS_IO_URING_SETUP, entries, @intFromPtr(&params));
        check(rfd >= 0, 10, "io_uring_setup");
        check((params.features & IORING_FEAT_SINGLE_MMAP) != 0, 11, "SINGLE_MMAP feat");
        const ring_addr_s = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, @intCast(rfd), IORING_OFF_SQ_RING);
        check(ring_addr_s > 0, 12, "mmap sq/cq ring");
        const sqes_addr_s = sys6(SYS_MMAP, 0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, @intCast(rfd), IORING_OFF_SQES);
        check(sqes_addr_s > 0, 13, "mmap sqes");
        return .{
            .fd = @intCast(rfd),
            .ring_addr = @intCast(ring_addr_s),
            .sqes_addr = @intCast(sqes_addr_s),
            .sq_mask = @as(*const u32, @ptrFromInt(@as(usize, @intCast(ring_addr_s)) + params.sq_off.ring_mask)).*,
            .cq_mask = @as(*const u32, @ptrFromInt(@as(usize, @intCast(ring_addr_s)) + params.cq_off.ring_mask)).*,
        };
    }

    fn teardown(self: UserRing) void {
        _ = sys2(SYS_MUNMAP, self.ring_addr, 4096);
        _ = sys2(SYS_MUNMAP, self.sqes_addr, 4096);
        _ = sys1(SYS_CLOSE, self.fd);
    }

    fn pushSqe(self: UserRing, sqe: IoUringSqe) void {
        const tail_ptr = @as(*u32, @ptrFromInt(self.ring_addr + params.sq_off.tail));
        const tail = @atomicLoad(u32, tail_ptr, .acquire);
        const slot = tail & self.sq_mask;
        const sqes = @as([*]IoUringSqe, @ptrFromInt(self.sqes_addr));
        sqes[slot] = sqe;
        const arr = @as([*]u32, @ptrFromInt(self.ring_addr + params.sq_off.array));
        arr[slot] = slot;
        @atomicStore(u32, tail_ptr, tail +% 1, .release);
    }

    fn popCqe(self: UserRing) IoUringCqe {
        const head_ptr = @as(*u32, @ptrFromInt(self.ring_addr + params.cq_off.head));
        const tail_ptr = @as(*u32, @ptrFromInt(self.ring_addr + params.cq_off.tail));
        const head = @atomicLoad(u32, head_ptr, .acquire);
        const tail = @atomicLoad(u32, tail_ptr, .acquire);
        check(head != tail, 20, "cqe empty");
        const cqes = @as([*]const IoUringCqe, @ptrFromInt(self.ring_addr + params.cq_off.cqes));
        const cqe = cqes[head & self.cq_mask];
        @atomicStore(u32, head_ptr, head +% 1, .release);
        return cqe;
    }
};

fn testSuite1BatchAndLink() void {
    mkdirOk("/tmp");
    const file_fd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/tmp/uring_file.txt".ptr), O_CREAT | O_RDWR | O_TRUNC, 0o644);
    check(file_fd_s >= 0, 100, "open uring_file");
    const file_fd: i32 = @intCast(file_fd_s);

    const payload = "TINUX_IO_URING_BATCH_OK";
    @memcpy(wr_buf[0..payload.len], payload);

    const ring = UserRing.setup(16);
    ring.pushSqe(.{ .opcode = IORING_OP_NOP, .flags = IOSQE_IO_LINK, .user_data = 101 });
    ring.pushSqe(.{
        .opcode = IORING_OP_WRITE,
        .flags = IOSQE_IO_LINK,
        .fd = file_fd,
        .off = 0,
        .addr = @intFromPtr(&wr_buf),
        .len = payload.len,
        .user_data = 102,
    });
    ring.pushSqe(.{ .opcode = IORING_OP_FSYNC, .flags = IOSQE_IO_LINK, .fd = file_fd, .user_data = 103 });
    ring.pushSqe(.{
        .opcode = IORING_OP_READ,
        .fd = file_fd,
        .off = 0,
        .addr = @intFromPtr(&rd_buf),
        .len = payload.len,
        .user_data = 104,
    });

    check(sys6(SYS_IO_URING_ENTER, ring.fd, 4, 4, IORING_ENTER_GETEVENTS, 0, 0) == 4, 101, "enter 4");
    const c1 = ring.popCqe();
    const c2 = ring.popCqe();
    const c3 = ring.popCqe();
    const c4 = ring.popCqe();
    check(c1.user_data == 101 and c1.res == 0, 102, "nop cqe");
    check(c2.user_data == 102 and c2.res == @as(i32, @intCast(payload.len)), 103, "write cqe");
    check(c3.user_data == 103 and c3.res == 0, 104, "fsync cqe");
    check(c4.user_data == 104 and c4.res == @as(i32, @intCast(payload.len)), 105, "read cqe");
    check(std.mem.eql(u8, rd_buf[0..payload.len], payload), 106, "batch payload match");

    // Verify IOSQE_IO_LINK cancellation (-ECANCELED) after failed link head
    ring.pushSqe(.{
        .opcode = IORING_OP_READ,
        .flags = IOSQE_IO_LINK,
        .fd = 55,
        .addr = @intFromPtr(&rd_buf),
        .len = 8,
        .user_data = 201,
    });
    ring.pushSqe(.{ .opcode = IORING_OP_NOP, .user_data = 202 });
    check(sys6(SYS_IO_URING_ENTER, ring.fd, 2, 2, IORING_ENTER_GETEVENTS, 0, 0) == 2, 107, "enter link fail");
    const f1 = ring.popCqe();
    const f2 = ring.popCqe();
    check(f1.user_data == 201 and f1.res == EBADF, 108, "bad fd cqe EBADF");
    check(f2.user_data == 202 and f2.res == ECANCELED, 109, "linked nop ECANCELED");

    ring.teardown();
    _ = sys1(SYS_CLOSE, @intCast(file_fd));
    writeStdout("[URING_S1] Setup, mmap, batch file R/W & IO_LINK OK\n");
}

fn testSuite2RegisteredResources() void {
    const file_fd_s = sys4(SYS_OPENAT, @bitCast(AT_FDCWD), @intFromPtr("/tmp/uring_fixed.txt".ptr), O_CREAT | O_RDWR | O_TRUNC, 0o644);
    check(file_fd_s >= 0, 200, "open uring_fixed");
    reg_fds = .{ @intCast(file_fd_s), -1 };

    const msg = "FIXED_BUF_AND_FILE_VERIFIED";
    @memcpy(fixed0[0..msg.len], msg);
    reg_iovs = .{
        .{ .iov_base = @intFromPtr(&fixed0), .iov_len = fixed0.len },
        .{ .iov_base = @intFromPtr(&fixed1), .iov_len = fixed1.len },
    };

    const ring = UserRing.setup(8);
    check(sys4(SYS_IO_URING_REGISTER, ring.fd, IORING_REGISTER_BUFFERS, @intFromPtr(&reg_iovs), 2) == 0, 201, "reg bufs");
    check(sys4(SYS_IO_URING_REGISTER, ring.fd, IORING_REGISTER_FILES, @intFromPtr(&reg_fds), 1) == 0, 202, "reg files");

    ring.pushSqe(.{
        .opcode = IORING_OP_WRITE_FIXED,
        .flags = IOSQE_FIXED_FILE | IOSQE_IO_LINK,
        .fd = 0, // fixed file slot 0
        .off = 0,
        .addr = @intFromPtr(&fixed0),
        .len = msg.len,
        .buf_index = 0,
        .user_data = 301,
    });
    ring.pushSqe(.{
        .opcode = IORING_OP_READ_FIXED,
        .flags = IOSQE_FIXED_FILE,
        .fd = 0,
        .off = 0,
        .addr = @intFromPtr(&fixed1),
        .len = msg.len,
        .buf_index = 1,
        .user_data = 302,
    });
    ring.pushSqe(.{
        .opcode = IORING_OP_READ_FIXED,
        .flags = IOSQE_FIXED_FILE,
        .fd = 0,
        .off = 0,
        .addr = @intFromPtr(&fixed1),
        .len = 4,
        .buf_index = 9, // invalid index -> -EINVAL
        .user_data = 303,
    });

    check(sys6(SYS_IO_URING_ENTER, ring.fd, 3, 3, IORING_ENTER_GETEVENTS, 0, 0) == 3, 203, "enter fixed");
    const c1 = ring.popCqe();
    const c2 = ring.popCqe();
    const c3 = ring.popCqe();
    check(c1.user_data == 301 and c1.res == @as(i32, @intCast(msg.len)), 204, "write_fixed");
    check(c2.user_data == 302 and c2.res == @as(i32, @intCast(msg.len)), 205, "read_fixed");
    check(c3.user_data == 303 and c3.res == EINVAL, 206, "bad fixed buf EINVAL");
    check(std.mem.eql(u8, fixed1[0..msg.len], msg), 207, "fixed payload match");

    check(sys4(SYS_IO_URING_REGISTER, ring.fd, IORING_UNREGISTER_FILES, 0, 0) == 0, 208, "unreg files");
    check(sys4(SYS_IO_URING_REGISTER, ring.fd, IORING_UNREGISTER_BUFFERS, 0, 0) == 0, 209, "unreg bufs");
    ring.teardown();
    _ = sys1(SYS_CLOSE, @intCast(file_fd_s));
    writeStdout("[URING_S2] Registered buffers & fixed files OK\n");
}

fn testSuite3AsyncPollAndEpoll() void {
    check(sys2(SYS_PIPE2, @intFromPtr(&pipe_fds), 0) == 0, 300, "pipe2");
    const msg = "URING_ASYNC_MSG";

    const pid = sys0(SYS_FORK);
    check(pid >= 0, 301, "fork async writer");
    if (pid == 0) {
        _ = sys1(SYS_CLOSE, @intCast(pipe_fds[0]));
        const ts = Timespec{ .tv_sec = 0, .tv_nsec = 40_000_000 };
        _ = sys2(SYS_NANOSLEEP, @intFromPtr(&ts), 0);
        const wr = sys3(SYS_WRITE, @intCast(pipe_fds[1]), @intFromPtr(msg.ptr), msg.len);
        check(wr == @as(isize, @intCast(msg.len)), 302, "child pipe write");
        _ = sys1(SYS_CLOSE, @intCast(pipe_fds[1]));
        _ = sys1(SYS_EXIT_GROUP, 0);
        unreachable;
    }
    _ = sys1(SYS_CLOSE, @intCast(pipe_fds[1]));

    const ring = UserRing.setup(8);
    ring.pushSqe(.{
        .opcode = IORING_OP_POLL_ADD,
        .fd = pipe_fds[0],
        .op_flags = POLLIN,
        .user_data = 401,
    });
    const ent = sys6(SYS_IO_URING_ENTER, ring.fd, 1, 1, IORING_ENTER_GETEVENTS, 0, 0);
    check(ent == 1, 303, "poll_add enter");
    const pc = ring.popCqe();
    check(pc.user_data == 401 and pc.res > 0 and (@as(u32, @intCast(pc.res)) & POLLIN) != 0, 304, "poll_add POLLIN");

    // Drain pipe via IORING_OP_READ
    rd_buf = @splat(0);
    ring.pushSqe(.{
        .opcode = IORING_OP_READ,
        .fd = pipe_fds[0],
        .addr = @intFromPtr(&rd_buf),
        .len = msg.len,
        .user_data = 402,
    });
    check(sys6(SYS_IO_URING_ENTER, ring.fd, 1, 1, IORING_ENTER_GETEVENTS, 0, 0) == 1, 305, "pipe read enter");
    const rc = ring.popCqe();
    check(rc.user_data == 402 and rc.res == @as(i32, @intCast(msg.len)), 306, "pipe read len");
    check(std.mem.eql(u8, rd_buf[0..msg.len], msg), 307, "pipe payload match");

    // Verify epoll monitoring of io_uring fd
    const epfd_s = sys1(SYS_EPOLL_CREATE1, 0);
    check(epfd_s >= 0, 308, "epoll_create1");
    const epfd: usize = @intCast(epfd_s);
    var ev = EpollEvent{ .events = EPOLLIN, .data = 999 };
    check(sys4(SYS_EPOLL_CTL, epfd, EPOLL_CTL_ADD, ring.fd, @intFromPtr(&ev)) == 0, 309, "epoll_ctl add uring");

    ring.pushSqe(.{ .opcode = IORING_OP_NOP, .user_data = 403 });
    check(sys6(SYS_IO_URING_ENTER, ring.fd, 1, 0, 0, 0, 0) == 1, 310, "submit nop");
    const ep_ready = sys4(SYS_EPOLL_WAIT, epfd, @intFromPtr(&ep_events), 4, 1000);
    check(ep_ready == 1 and ep_events[0].data == 999 and (ep_events[0].events & EPOLLIN) != 0, 311, "epoll sees uring CQE");
    _ = ring.popCqe();

    _ = sys1(SYS_CLOSE, epfd);
    ring.teardown();
    _ = sys1(SYS_CLOSE, @intCast(pipe_fds[0]));

    wait_status = 0;
    check(sys4(SYS_WAIT4, @bitCast(pid), @intFromPtr(&wait_status), 0, 0) == pid, 312, "wait child");
    writeStdout("[URING_S3] Async POLL_ADD, GETEVENTS & epoll integration OK\n");
}

fn testSuite4Observability() void {
    // Exercise syscalls explicitly on both CPU 0 and CPU 1
    aff_mask = 1;
    check(sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&aff_mask)) == 0, 400, "pin cpu0");
    for (0..4) |_| {
        _ = sys0(SYS_GETPID);
    }
    aff_mask = 2;
    check(sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&aff_mask)) == 0, 401, "pin cpu1");
    for (0..4) |_| {
        _ = sys0(SYS_GETPID);
    }
    aff_mask = 3;
    _ = sys3(SYS_SCHED_SETAFFINITY, 0, @sizeOf(u64), @intFromPtr(&aff_mask));

    const sys_txt = readProcFile("/proc/syscalls");
    check(std.mem.findPos(u8, sys_txt, 0, "io_uring_enter") != null, 402, "/proc/syscalls io_uring_enter");

    const cpu_txt = readProcFile("/proc/syscalls_cpu");
    check(std.mem.findPos(u8, cpu_txt, 0, "cpu0:") != null, 403, "/proc/syscalls_cpu cpu0");
    check(std.mem.findPos(u8, cpu_txt, 0, "cpu1:") != null, 404, "/proc/syscalls_cpu cpu1");

    const uring_txt = readProcFile("/proc/uring");
    check(std.mem.findPos(u8, uring_txt, 0, "total_completed:") != null, 405, "/proc/uring total_completed");
    check(std.mem.findPos(u8, uring_txt, 0, "poll_completed:") != null, 406, "/proc/uring poll_completed");

    const unw_txt = readProcFile("/proc/unwind");
    check(std.mem.findPos(u8, unw_txt, 0, "selftest_passed: 1") != null, 407, "/proc/unwind selftest_passed");
    check(std.mem.findPos(u8, unw_txt, 0, "eh_fdes:") != null, 408, "/proc/unwind eh_fdes");

    writeStdout("[URING_S4] Per-CPU profiler & unwinder telemetry OK\n");
}

export fn ioUringObsTestMain() noreturn {
    testSuite1BatchAndLink();
    testSuite2RegisteredResources();
    testSuite3AsyncPollAndEpoll();
    testSuite4Observability();
    writeStdout("[TINUX_URING_TEST] ALL_TESTS_PASS\n");
    _ = sys1(SYS_EXIT_GROUP, 0);
    unreachable;
}
