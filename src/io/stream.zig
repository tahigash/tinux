// Explicit caller-buffered ByteReader and ByteWriter abstractions inspired by Zig std.Io.
const std = @import("std");
const Errno = @import("../uapi/errno.zig").Errno;

pub const StreamError = Errno || error{
    EndOfStream,
    ShortWrite,
};

pub const ByteReader = struct {
    buf: []u8,
    seek: usize = 0,
    end: usize = 0,
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, dst: []u8) Errno!usize,

    pub fn init(
        buf: []u8,
        ctx: *anyopaque,
        readFn: *const fn (ctx: *anyopaque, dst: []u8) Errno!usize,
    ) ByteReader {
        return .{
            .buf = buf,
            .seek = 0,
            .end = 0,
            .ctx = ctx,
            .readFn = readFn,
        };
    }

    pub fn buffered(self: *const ByteReader) []const u8 {
        return self.buf[self.seek..self.end];
    }

    pub fn fill(self: *ByteReader) StreamError!usize {
        if (self.buf.len == 0) return 0;
        if (self.seek > 0) {
            const rem = self.end - self.seek;
            if (rem > 0) {
                std.mem.copyForwards(u8, self.buf[0..rem], self.buf[self.seek..self.end]);
            }
            self.seek = 0;
            self.end = rem;
        }
        if (self.end >= self.buf.len) return 0;
        const n = try self.readFn(self.ctx, self.buf[self.end..]);
        std.debug.assert(n <= self.buf.len - self.end);
        self.end += n;
        return n;
    }

    pub fn readSlice(self: *ByteReader, dst: []u8) StreamError!usize {
        if (dst.len == 0) return 0;

        if (self.seek < self.end) {
            const avail = self.end - self.seek;
            const take = @min(avail, dst.len);
            @memcpy(dst[0..take], self.buf[self.seek .. self.seek + take]);
            self.seek += take;
            return take;
        }

        self.seek = 0;
        self.end = 0;

        // Bypass staging buffer when destination is at least as large as internal buffer.
        if (dst.len >= self.buf.len or self.buf.len == 0) {
            return self.readFn(self.ctx, dst);
        }

        const n = try self.readFn(self.ctx, self.buf);
        if (n == 0) return 0;
        self.end = n;
        const take = @min(n, dst.len);
        @memcpy(dst[0..take], self.buf[0..take]);
        self.seek = take;
        return take;
    }

    pub fn takeByte(self: *ByteReader) StreamError!u8 {
        if (self.seek >= self.end) {
            self.seek = 0;
            self.end = 0;
            if (self.buf.len == 0) {
                var single: [1]u8 = undefined;
                const n = try self.readFn(self.ctx, &single);
                if (n == 0) return error.EndOfStream;
                return single[0];
            }
            const n = try self.fill();
            if (n == 0 and self.seek >= self.end) {
                return error.EndOfStream;
            }
        }
        const b = self.buf[self.seek];
        self.seek += 1;
        return b;
    }

    pub fn readAll(self: *ByteReader, dst: []u8) StreamError!usize {
        var total: usize = 0;
        while (total < dst.len) {
            const n = try self.readSlice(dst[total..]);
            if (n == 0) break;
            total += n;
        }
        return total;
    }

    pub fn discard(self: *ByteReader, count: usize) StreamError!usize {
        var remaining = count;
        var discarded: usize = 0;

        if (self.seek < self.end) {
            const buffered_len = self.end - self.seek;
            const drop = @min(buffered_len, remaining);
            self.seek += drop;
            remaining -= drop;
            discarded += drop;
        }

        var scratch: [256]u8 = undefined;
        while (remaining > 0) {
            if (self.buf.len > 0) {
                self.seek = 0;
                self.end = 0;
                const filled = try self.fill();
                if (filled == 0) break;
                const drop = @min(filled, remaining);
                self.seek += drop;
                remaining -= drop;
                discarded += drop;
            } else {
                const chunk = @min(remaining, scratch.len);
                const n = try self.readFn(self.ctx, scratch[0..chunk]);
                if (n == 0) break;
                remaining -= n;
                discarded += n;
            }
        }
        return discarded;
    }
};

pub const ByteWriter = struct {
    buf: []u8,
    end: usize = 0,
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, src: []const u8) Errno!usize,

    pub fn init(
        buf: []u8,
        ctx: *anyopaque,
        writeFn: *const fn (ctx: *anyopaque, src: []const u8) Errno!usize,
    ) ByteWriter {
        return .{
            .buf = buf,
            .end = 0,
            .ctx = ctx,
            .writeFn = writeFn,
        };
    }

    pub fn unusedCapacitySlice(self: *ByteWriter) []u8 {
        return self.buf[self.end..];
    }

    pub fn flush(self: *ByteWriter) StreamError!void {
        var off: usize = 0;
        while (off < self.end) {
            const n = try self.writeFn(self.ctx, self.buf[off..self.end]);
            if (n == 0) {
                const rem = self.end - off;
                if (off > 0 and rem > 0) {
                    std.mem.copyForwards(u8, self.buf[0..rem], self.buf[off..self.end]);
                }
                self.end = rem;
                return error.ShortWrite;
            }
            off += n;
        }
        self.end = 0;
    }

    pub fn writeAll(self: *ByteWriter, bytes: []const u8) StreamError!void {
        var off: usize = 0;
        while (off < bytes.len) {
            if (self.buf.len == 0 or (self.end == 0 and bytes.len - off >= self.buf.len)) {
                const n = try self.writeFn(self.ctx, bytes[off..]);
                if (n == 0) return error.ShortWrite;
                off += n;
                continue;
            }

            const space = self.unusedCapacitySlice();
            if (space.len == 0) {
                try self.flush();
                continue;
            }

            const copy_len = @min(space.len, bytes.len - off);
            @memcpy(space[0..copy_len], bytes[off .. off + copy_len]);
            self.end += copy_len;
            off += copy_len;

            if (self.end == self.buf.len) {
                try self.flush();
            }
        }
    }

    pub fn writeByte(self: *ByteWriter, byte: u8) StreamError!void {
        const single = [1]u8{byte};
        try self.writeAll(&single);
    }
};
