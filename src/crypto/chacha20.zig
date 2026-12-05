// Clean-sheet RFC 8439 ChaCha20 20-round block cipher CSPRNG with
// fast-key-erasure rekeying and CPUID-guarded hardware entropy seeding.
const std = @import("std");
const hal = @import("../arch/hal.zig");
const timer = @import("../drivers/timer.zig");
const spinlock = @import("../sync/spinlock.zig");

const CHACHA_CONSTANTS: [4]u32 = .{
    0x61707865, // "expa"
    0x3320646e, // "nd 3"
    0x79622d32, // "2-by"
    0x6b206574, // "te k"
};

inline fn rotl32(v: u32, n: u5) u32 {
    return std.math.rotl(u32, v, n);
}

pub fn quarterRound(s: *[16]u32, a: usize, b: usize, c: usize, d: usize) void {
    s[a] +%= s[b];
    s[d] ^= s[a];
    s[d] = rotl32(s[d], 16);

    s[c] +%= s[d];
    s[b] ^= s[c];
    s[b] = rotl32(s[b], 12);

    s[a] +%= s[b];
    s[d] ^= s[a];
    s[d] = rotl32(s[d], 8);

    s[c] +%= s[d];
    s[b] ^= s[c];
    s[b] = rotl32(s[b], 7);
}

/// RFC 8439 Section 2.3 block function producing a 64-byte keystream block.
pub fn block(key: [32]u8, counter: u32, nonce: [12]u8) [64]u8 {
    var state: [16]u32 = undefined;
    state[0] = CHACHA_CONSTANTS[0];
    state[1] = CHACHA_CONSTANTS[1];
    state[2] = CHACHA_CONSTANTS[2];
    state[3] = CHACHA_CONSTANTS[3];

    for (0..8) |i| {
        state[4 + i] = std.mem.readInt(u32, key[i * 4 ..][0..4], .little);
    }
    state[12] = counter;
    for (0..3) |i| {
        state[13 + i] = std.mem.readInt(u32, nonce[i * 4 ..][0..4], .little);
    }

    var working = state;
    var r: usize = 0;
    while (r < 10) : (r += 1) {
        quarterRound(&working, 0, 4, 8, 12);
        quarterRound(&working, 1, 5, 9, 13);
        quarterRound(&working, 2, 6, 10, 14);
        quarterRound(&working, 3, 7, 11, 15);
        quarterRound(&working, 0, 5, 10, 15);
        quarterRound(&working, 1, 6, 11, 12);
        quarterRound(&working, 2, 7, 8, 13);
        quarterRound(&working, 3, 4, 9, 14);
    }

    var out: [64]u8 = undefined;
    for (0..16) |i| {
        const word = working[i] +% state[i];
        std.mem.writeInt(u32, out[i * 4 ..][0..4], word, .little);
    }
    return out;
}

pub const Csprng = struct {
    key: [32]u8 = @splat(0),
    nonce: [12]u8 = @splat(0),
    counter: u32 = 0,
    bytes_since_rekey: usize = 0,
    seeded: bool = false,

    pub fn rekey(self: *Csprng) void {
        const next_blk = block(self.key, self.counter, self.nonce);
        self.counter +%= 1;
        @memcpy(&self.key, next_blk[0..32]);
        @memcpy(&self.nonce, next_blk[32..44]);
        self.bytes_since_rekey = 0;
        self.seeded = true;
    }

    pub fn mixBytes(self: *Csprng, entropy: []const u8) void {
        if (!self.seeded) {
            for (0..32) |i| {
                self.key[i] ^= @as(u8, @truncate((i *% 73 +% 0x5A) ^ 0xA5));
            }
            for (0..12) |i| {
                self.nonce[i] ^= @as(u8, @truncate((i *% 31 +% 0x19)));
            }
            self.seeded = true;
        }
        var idx: usize = 0;
        while (idx < entropy.len) {
            const chunk = @min(entropy.len - idx, 32);
            for (0..chunk) |j| {
                self.key[j] ^= entropy[idx + j];
            }
            for (0..@min(chunk, 12)) |j| {
                self.nonce[j] ^= entropy[idx + j] +% @as(u8, @truncate(j *% 17));
            }
            self.rekey();
            idx += chunk;
        }
        if (entropy.len == 0) self.rekey();
    }

    pub fn fillBytes(self: *Csprng, dst: []u8) void {
        if (!self.seeded) self.rekey();
        var off: usize = 0;
        while (off < dst.len) {
            const ks = block(self.key, self.counter, self.nonce);
            self.counter +%= 1;
            const take = @min(dst.len - off, 64);
            @memcpy(dst[off .. off + take], ks[0..take]);
            off += take;
            self.bytes_since_rekey += take;
            if (self.bytes_since_rekey >= 65536) {
                self.rekey();
            }
        }
        // Fast-key-erasure: immediately advance key so past outputs are unrecoverable.
        self.rekey();
    }
};

var rng_lock: spinlock.IrqSpinLock = .init(.device);
var global_rng: Csprng = .{};
var stat_bytes_generated: std.atomic.Value(u64) = .init(0);
var rng_initialized: std.atomic.Value(bool) = .init(false);

pub fn isInitialized() bool {
    return rng_initialized.load(.acquire);
}

pub fn init() void {
    var seed: [96]u8 = @splat(0);
    const t0 = hal.time.readCycles();
    const tick = timer.getTicks();
    std.mem.writeInt(u64, seed[0..8], t0, .little);
    std.mem.writeInt(u64, seed[8..16], tick, .little);
    std.mem.writeInt(u64, seed[16..24], @intFromPtr(&global_rng), .little);
    std.mem.writeInt(u64, seed[24..32], @intFromPtr(&seed), .little);
    if (hal.entropy.sampleHardwareWords()) |hw| {
        @memcpy(seed[32..96], std.mem.sliceAsBytes(&hw));
    } else {
        for (0..8) |i| {
            const j = hal.time.readCycles() ^ (t0 *% (0x9E37_79B9_7F4A_7C15 +% @as(u64, i)));
            std.mem.writeInt(u64, seed[32 + i * 8 ..][0..8], j, .little);
        }
    }

    const guard = rng_lock.acquire();
    defer guard.release();
    global_rng = .{};
    global_rng.mixBytes(&seed);
    stat_bytes_generated.store(0, .release);
    rng_initialized.store(true, .release);
}

pub fn mixBytes(entropy: []const u8) void {
    const guard = rng_lock.acquire();
    defer guard.release();
    global_rng.mixBytes(entropy);
}

pub fn fillBytes(dst: []u8) void {
    if (dst.len == 0) return;
    {
        const guard = rng_lock.acquire();
        defer guard.release();
        var jitter: [16]u8 = undefined;
        std.mem.writeInt(u64, jitter[0..8], hal.time.readCycles(), .little);
        std.mem.writeInt(u64, jitter[8..16], timer.getTicks(), .little);
        global_rng.mixBytes(&jitter);
        global_rng.fillBytes(dst);
    }
    _ = stat_bytes_generated.fetchAdd(dst.len, .monotonic);
}

pub fn getGeneratedBytes() u64 {
    return stat_bytes_generated.load(.acquire);
}
