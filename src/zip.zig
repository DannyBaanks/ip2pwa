//! Minimal ZIP reader with explicit extraction guards.
//!
//! Rationale: `std.zip.Iterator` does not expose entry names before extraction,
//! so path-traversal validation would have to happen after the fact. Phase 0
//! requires the guards to be part of the contract, so the reader is explicit.
//! Only `store` and `deflate` are supported; everything else is rejected, not
//! guessed.
const std = @import("std");

pub const Guards = struct {
    max_entries: usize = 8192,
    max_name_len: usize = 512,
    max_entry_uncompressed: u64 = 256 * 1024 * 1024,
    max_total_uncompressed: u64 = 1024 * 1024 * 1024,
    max_comment_scan: usize = 64 * 1024,
};

pub const Entry = struct {
    name: []const u8,
    method: u16,
    flags: u16,
    comp_size: u64,
    uncomp_size: u64,
    local_off: u64,
};

pub const Error = error{
    NotAZip,
    ZipTruncated,
    ZipTooManyEntries,
    ZipNameTooLong,
    ZipUnsafePath,
    ZipEntryTooLarge,
    ZipTotalTooLarge,
    ZipBadMethod,
    ZipBadOffset,
    ZipNameMismatch,
    ZipInflateFailed,
    ZipSizeMismatch,
};

fn u16at(d: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, d[o..][0..2], .little);
}
fn u32at(d: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, d[o..][0..4], .little);
}

/// Rejects absolute paths, backslashes and `..` components. An IPA entry name is
/// always relative and POSIX-style.
pub fn safeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 512) return false;
    if (name[0] == '/' or name[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

pub const Zip = struct {
    alloc: std.mem.Allocator,
    data: []const u8,
    entries: []Entry,

    pub fn open(alloc: std.mem.Allocator, data: []const u8, guards: Guards) !Zip {
        if (data.len < 22) return Error.NotAZip;

        // Locate EOCD by scanning backwards (comment can be up to 64 KiB).
        const scan_start = if (data.len > guards.max_comment_scan + 22) data.len - guards.max_comment_scan - 22 else 0;
        var eocd: ?usize = null;
        var i: usize = data.len - 22;
        while (true) {
            if (u32at(data, i) == 0x06054b50) {
                eocd = i;
                break;
            }
            if (i == scan_start) break;
            i -= 1;
        }
        const e = eocd orelse return Error.NotAZip;

        const count = u16at(data, e + 10);
        const cd_off: u64 = u32at(data, e + 16);
        if (count > guards.max_entries) return Error.ZipTooManyEntries;
        if (cd_off >= data.len) return Error.ZipTruncated;

        var entries = try alloc.alloc(Entry, count);
        errdefer alloc.free(entries);

        var total: u64 = 0;
        var off: usize = @intCast(cd_off);
        var n: usize = 0;
        while (n < count) : (n += 1) {
            if (off + 46 > data.len) return Error.ZipTruncated;
            if (u32at(data, off) != 0x02014b50) return Error.NotAZip;
            const method = u16at(data, off + 10);
            const flags = u16at(data, off + 8);
            const comp = u32at(data, off + 20);
            const uncomp = u32at(data, off + 24);
            const nlen: usize = u16at(data, off + 28);
            const elen: usize = u16at(data, off + 30);
            const clen: usize = u16at(data, off + 32);
            const local_off: u64 = u32at(data, off + 42);
            if (off + 46 + nlen > data.len) return Error.ZipTruncated;
            if (nlen > guards.max_name_len) return Error.ZipNameTooLong;
            const name = data[off + 46 .. off + 46 + nlen];
            if (!safeName(name)) return Error.ZipUnsafePath;
            if (uncomp > guards.max_entry_uncompressed) return Error.ZipEntryTooLarge;
            total += uncomp;
            if (total > guards.max_total_uncompressed) return Error.ZipTotalTooLarge;
            if (method != 0 and method != 8) return Error.ZipBadMethod;

            entries[n] = .{
                .name = name,
                .method = method,
                .flags = flags,
                .comp_size = comp,
                .uncomp_size = uncomp,
                .local_off = local_off,
            };
            off += 46 + nlen + elen + clen;
        }

        return .{ .alloc = alloc, .data = data, .entries = entries };
    }

    pub fn deinit(self: *Zip) void {
        self.alloc.free(self.entries);
    }

    pub fn find(self: *const Zip, name: []const u8) ?Entry {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    /// Decompress one entry. Caller owns the returned buffer.
    pub fn read(self: *const Zip, alloc: std.mem.Allocator, entry: Entry) ![]u8 {
        const lo: usize = @intCast(entry.local_off);
        if (lo + 30 > self.data.len) return Error.ZipBadOffset;
        if (u32at(self.data, lo) != 0x04034b50) return Error.ZipBadOffset;
        const nlen: usize = u16at(self.data, lo + 26);
        const elen: usize = u16at(self.data, lo + 28);
        const data_off = lo + 30 + nlen + elen;
        if (data_off > self.data.len) return Error.ZipBadOffset;
        const comp_end = data_off + @as(usize, @intCast(entry.comp_size));
        if (comp_end > self.data.len) return Error.ZipBadOffset;
        // Local header name must match the central directory (anti-confusion).
        if (lo + 30 + nlen <= self.data.len) {
            if (!std.mem.eql(u8, self.data[lo + 30 .. lo + 30 + nlen], entry.name)) {
                return Error.ZipNameMismatch;
            }
        }

        const raw = self.data[data_off..comp_end];
        if (entry.uncomp_size > std.math.maxInt(usize)) return Error.ZipEntryTooLarge;
        const dest = try alloc.alloc(u8, @intCast(entry.uncomp_size));
        errdefer alloc.free(dest);

        switch (entry.method) {
            0 => {
                if (raw.len != dest.len) return Error.ZipSizeMismatch;
                @memcpy(dest, raw);
            },
            8 => {
                var flate_buf: [64 * 1024]u8 = undefined;
                var src = std.Io.Reader.fixed(raw);
                var d = std.compress.flate.Decompress.init(&src, .raw, &flate_buf);
                d.reader.readSliceAll(dest) catch return Error.ZipInflateFailed;
            },
            else => return Error.ZipBadMethod,
        }
        return dest;
    }
};

test "safeName rejects traversal" {
    try std.testing.expect(safeName("Payload/App.app/App"));
    try std.testing.expect(!safeName("../etc/passwd"));
    try std.testing.expect(!safeName("Payload/../../x"));
    try std.testing.expect(!safeName("/abs"));
    try std.testing.expect(!safeName("a\\b"));
}
