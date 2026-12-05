const std = @import("std");
const hal = @import("../arch/hal.zig");
const serial = @import("serial.zig");
const task = @import("../proc/task.zig");
const Errno = @import("../uapi/errno.zig").Errno;
const uaccess = @import("../mm/uaccess.zig");
const linux_uapi = @import("../uapi/linux.zig");
const spinlock = @import("../sync/spinlock.zig");

pub const TTY_BUF_SIZE: usize = 4096;

pub const TCGETS: usize = 0x5401;
pub const TCSETS: usize = 0x5402;
pub const TCSETSW: usize = 0x5403;
pub const TCSETSF: usize = 0x5404;
pub const TIOCSCTTY: usize = 0x540E;
pub const TIOCGPGRP: usize = 0x540F;
pub const TIOCSPGRP: usize = 0x5410;
pub const TIOCGWINSZ: usize = 0x5413;
pub const TIOCSWINSZ: usize = 0x5414;

pub const ICRNL: u32 = 0o000400; // 0x0100
pub const ISIG: u32 = 0o000001; // 0x0001
pub const ICANON: u32 = 0o000002; // 0x0002
pub const ECHO: u32 = 0o000010; // 0x0008

pub const KernelTermios = linux_uapi.KernelTermios;
pub const LinuxTermios = KernelTermios;

pub const Winsize = linux_uapi.Winsize;
pub const LinuxWinsize = Winsize;

pub const TtyReadStatus = enum {
    bytes,
    eof,
    would_block,
};

pub const TtyReadResult = union(enum) {
    bytes: usize,
    eof: void,
    would_block: void,
};

// Rank .ipc_or_sock (50) sits strictly above .console (80) so echoing inside tty_lock obeys lock ordering.
var tty_lock: spinlock.IrqSpinLock = .init(.ipc_or_sock);

var termios: KernelTermios = .{};
var fg_pgid: i32 = 1;
var winsize: Winsize = .{};

var rx_buf: [TTY_BUF_SIZE]u8 = @splat(0);
var read_pos: usize = 0;
var write_pos: usize = 0;
var count: usize = 0;
var newline_count: usize = 0;
var eof_pending: bool = false;

pub fn init() void {
    {
        const guard = tty_lock.acquire();
        defer guard.release();
        termios = .{};
        fg_pgid = 1;
        winsize = .{};
        read_pos = 0;
        write_pos = 0;
        count = 0;
        newline_count = 0;
        eof_pending = false;
    }
    pollSerialRx();
}

const RxAction = struct {
    wake_tty: bool = false,
    sigint_pgid: ?usize = null,
};

fn onCharReceivedLocked(raw_ch: u8, act: *RxAction) void {
    var ch = raw_ch;
    if ((termios.c_iflag & ICRNL) != 0 and ch == '\r') {
        ch = '\n';
    }

    const is_sig = (termios.c_lflag & ISIG) != 0;
    const is_canon = (termios.c_lflag & ICANON) != 0;
    const is_echo = (termios.c_lflag & ECHO) != 0;

    if (ch == 0x03 and is_sig) {
        if (is_echo) {
            serial.writeString("^C\r\n");
        }
        act.sigint_pgid = @intCast(@max(fg_pgid, 1));
        return;
    }

    if (ch == 0x04 and is_canon) {
        eof_pending = true;
        act.wake_tty = true;
        return;
    }

    if ((ch == 0x08 or ch == 0x7F) and is_canon) {
        if (count > 0) {
            const prev_idx = if (write_pos == 0) TTY_BUF_SIZE - 1 else write_pos - 1;
            if (rx_buf[prev_idx] != '\n') {
                write_pos = prev_idx;
                count -= 1;
                if (is_echo) {
                    serial.writeString("\x08 \x08");
                }
            }
        }
        return;
    }

    if (count < TTY_BUF_SIZE) {
        rx_buf[write_pos] = ch;
        write_pos = (write_pos + 1) % TTY_BUF_SIZE;
        count += 1;
        if (ch == '\n') {
            newline_count += 1;
        }
        if (is_echo) {
            if (ch == '\n') {
                serial.writeString("\n");
            } else {
                serial.writeByte(ch);
            }
        }
        act.wake_tty = true;
    }
}

fn dispatchRxAction(act: RxAction) void {
    if (act.sigint_pgid) |target_pgid| {
        const signal = @import("../proc/signal.zig");
        for (task.slotsSlice()) |slot_opt| {
            const t = slot_opt orelse continue;
            if (t.state.isAlive() and t.pgid == target_pgid) {
                signal.sendSignalToTask(t, signal.SIGINT);
            }
        }
    }
    if (act.wake_tty) {
        task.wakeTtyWaiters();
        task.wakePollAndEpollWaiters();
    }
}

pub fn onCharReceived(raw_ch: u8) void {
    var act: RxAction = .{};
    {
        const guard = tty_lock.acquire();
        defer guard.release();
        onCharReceivedLocked(raw_ch, &act);
    }
    dispatchRxAction(act);
}

pub fn onRxByte(b: u8) void {
    onCharReceived(b);
}

fn pollSerialRxLocked(act: *RxAction) void {
    while (serial.readByteNonBlocking()) |b| {
        onCharReceivedLocked(b, act);
    }
}

pub fn pollSerialRx() void {
    var act: RxAction = .{};
    {
        const guard = tty_lock.acquire();
        defer guard.release();
        pollSerialRxLocked(&act);
    }
    dispatchRxAction(act);
}

pub fn onIrq4() void {
    pollSerialRx();
    if (hal.irq.isIoapicActive()) {
        hal.irq.sendEoi();
    } else {
        hal.irq.sendLegacyPicEoi(4);
    }
}

fn hasReadableDataLocked() bool {
    if (eof_pending) return true;
    if ((termios.c_lflag & ICANON) != 0) {
        return newline_count > 0 or count >= TTY_BUF_SIZE / 2;
    }
    return count > 0;
}

pub fn hasReadableData() bool {
    var act: RxAction = .{};
    const ready: bool = blk: {
        const guard = tty_lock.acquire();
        defer guard.release();
        pollSerialRxLocked(&act);
        break :blk hasReadableDataLocked();
    };
    dispatchRxAction(act);
    return ready;
}

pub fn read(dst: []u8) TtyReadResult {
    var act: RxAction = .{};
    const res: TtyReadResult = blk: {
        const guard = tty_lock.acquire();
        defer guard.release();
        pollSerialRxLocked(&act);
        if (!hasReadableDataLocked()) {
            if (count == 0 and eof_pending) {
                eof_pending = false;
                break :blk .eof;
            }
            break :blk .would_block;
        }

        if (count == 0 and eof_pending) {
            eof_pending = false;
            break :blk .eof;
        }

        const is_canon = (termios.c_lflag & ICANON) != 0;
        var n: usize = 0;
        while (n < dst.len and count > 0) {
            const b = rx_buf[read_pos];
            read_pos = (read_pos + 1) % TTY_BUF_SIZE;
            count -= 1;
            dst[n] = b;
            n += 1;
            if (b == '\n') {
                if (newline_count > 0) newline_count -= 1;
                if (is_canon) break;
            }
        }
        break :blk .{ .bytes = n };
    };
    dispatchRxAction(act);
    return res;
}

pub fn handleIoctl(req: usize, argp: usize) Errno!isize {
    switch (req) {
        TCGETS => {
            const snap = getTermios();
            uaccess.writeStruct(KernelTermios, argp, &snap) catch return error.EFAULT;
            return 0;
        },
        TCSETS, TCSETSW, TCSETSF => {
            const next = uaccess.readStruct(KernelTermios, argp) catch return error.EFAULT;
            setTermios(next);
            return 0;
        },
        TIOCSCTTY => {
            return 0;
        },
        TIOCGPGRP => {
            const pgrp = getForegroundPgrp();
            uaccess.writeStruct(i32, argp, &pgrp) catch return error.EFAULT;
            return 0;
        },
        TIOCSPGRP => {
            const next_pgrp = uaccess.readStruct(i32, argp) catch return error.EFAULT;
            setForegroundPgrp(next_pgrp);
            return 0;
        },
        TIOCGWINSZ => {
            const ws = blk: {
                const guard = tty_lock.acquire();
                defer guard.release();
                break :blk winsize;
            };
            uaccess.writeStruct(Winsize, argp, &ws) catch return error.EFAULT;
            return 0;
        },
        TIOCSWINSZ => {
            const next_ws = uaccess.readStruct(Winsize, argp) catch return error.EFAULT;
            const guard = tty_lock.acquire();
            defer guard.release();
            winsize = next_ws;
            return 0;
        },
        else => return error.ENOTTY,
    }
}

pub fn getTermios() KernelTermios {
    const guard = tty_lock.acquire();
    defer guard.release();
    return termios;
}

pub fn setTermios(t: KernelTermios) void {
    const guard = tty_lock.acquire();
    defer guard.release();
    termios = t;
}

pub fn getForegroundPgrp() i32 {
    const guard = tty_lock.acquire();
    defer guard.release();
    return fg_pgid;
}

pub fn setForegroundPgrp(p: i32) void {
    const guard = tty_lock.acquire();
    defer guard.release();
    fg_pgid = p;
}
