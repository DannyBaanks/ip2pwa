//! iOS-specific Mach-O load commands that the vendored WINS-MachO parser does
//! not model (it targets macOS). Kept in a separate file so the vendored
//! parser stays byte-identical to `WINS:wins-macho/src/macho/parser.zig`.
const std = @import("std");
const types = @import("types.zig");

pub const LC_ENCRYPTION_INFO: u32 = 0x21;
pub const LC_VERSION_MIN_IPHONEOS: u32 = 0x25;
pub const LC_ENCRYPTION_INFO_64: u32 = 0x2C;
pub const LC_BUILD_VERSION: u32 = 0x32;
pub const LC_VERSION_MIN_MACOSX: u32 = 0x24;
pub const LC_VERSION_MIN_TVOS: u32 = 0x2F;
pub const LC_VERSION_MIN_WATCHOS: u32 = 0x30;
pub const LC_UUID: u32 = 0x1B;
pub const LC_MAIN: u32 = 0x80000028;
pub const LC_CODE_SIGNATURE: u32 = 0x1D;

pub const Platform = enum(u32) {
    unknown = 0,
    macos = 1,
    ios = 2,
    tvos = 3,
    watchos = 4,
    bridgeos = 5,
    mac_catalyst = 6,
    ios_simulator = 7,
    tvos_simulator = 8,
    watchos_simulator = 9,
    driverkit = 10,
    visionos = 11,
    visionos_simulator = 12,
    _,

    pub fn name(self: Platform) []const u8 {
        return switch (self) {
            .unknown => "UNKNOWN",
            .macos => "MACOS",
            .ios => "IOS",
            .tvos => "TVOS",
            .watchos => "WATCHOS",
            .bridgeos => "BRIDGEOS",
            .mac_catalyst => "MACCATALYST",
            .ios_simulator => "IOSSIMULATOR",
            .tvos_simulator => "TVOSSIMULATOR",
            .watchos_simulator => "WATCHOSSIMULATOR",
            .driverkit => "DRIVERKIT",
            .visionos => "VISIONOS",
            .visionos_simulator => "VISIONOSSIMULATOR",
            else => "UNKNOWN",
        };
    }
};

pub const BuildVersion = struct {
    platform: u32,
    minos: u32,
    sdk: u32,
    ntools: u32,
};

pub const Encryption = struct {
    cmd: u32,
    cryptoff: u32,
    cryptsize: u32,
    cryptid: u32,
};

pub const VersionMin = struct {
    cmd: u32,
    version: u32,
    sdk: u32,
};

pub const LoadCmdCount = struct {
    cmd: u32,
    count: u32,
};

pub const Extras = struct {
    build_version: ?BuildVersion = null,
    version_min: ?VersionMin = null,
    encryption: ?Encryption = null,
    uuid: ?[16]u8 = null,
    has_dyld_info: bool = false,
    has_chained_fixups: bool = false,
    has_exports_trie: bool = false,
    has_code_signature: bool = false,
    stack_size: u64 = 0,
    cmd_counts: [96]LoadCmdCount = undefined,
    cmd_count_len: usize = 0,

    pub fn countOf(self: *const Extras, cmd: u32) u32 {
        for (self.cmd_counts[0..self.cmd_count_len]) |e| {
            if (e.cmd == cmd) return e.count;
        }
        return 0;
    }

    fn bump(self: *Extras, cmd: u32) void {
        for (self.cmd_counts[0..self.cmd_count_len]) |*e| {
            if (e.cmd == cmd) {
                e.count += 1;
                return;
            }
        }
        if (self.cmd_count_len < self.cmd_counts.len) {
            self.cmd_counts[self.cmd_count_len] = .{ .cmd = cmd, .count = 1 };
            self.cmd_count_len += 1;
        }
    }
};

/// Human-readable packed version (xxxx.yy.zz) as used by LC_BUILD_VERSION.
pub fn unpackVersion(v: u32) [3]u32 {
    return .{ v >> 16, (v >> 8) & 0xFF, v & 0xFF };
}

pub fn versionString(buf: []u8, v: u32) ![]const u8 {
    const p = unpackVersion(v);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{ p[0], p[1], p[2] });
}

fn readU32(raw: []const u8, off: usize) !u32 {
    if (off + 4 > raw.len) return error.OutOfBounds;
    return std.mem.readInt(u32, raw[off..][0..4], .little);
}

/// Walk the load commands. Independent of the vendored parser on purpose:
/// the vendored parser does not retain the raw command list, and iOS-only
/// commands are what phase 0 is about.
pub fn scan(raw: []const u8, header: types.MachHeader64) !Extras {
    var out: Extras = .{};
    var off: usize = @sizeOf(types.MachHeader64);
    var i: u32 = 0;
    while (i < header.ncmds) : (i += 1) {
        if (off + 8 > raw.len) return error.OutOfBounds;
        const cmd = try readU32(raw, off);
        const cmdsize = try readU32(raw, off + 4);
        if (cmdsize < 8) return error.BadCommandSize;
        if (off + cmdsize > raw.len) return error.OutOfBounds;

        out.bump(cmd);
        switch (cmd) {
            LC_BUILD_VERSION => {
                if (cmdsize >= 24) {
                    out.build_version = .{
                        .platform = try readU32(raw, off + 8),
                        .minos = try readU32(raw, off + 12),
                        .sdk = try readU32(raw, off + 16),
                        .ntools = try readU32(raw, off + 20),
                    };
                }
            },
            LC_VERSION_MIN_IPHONEOS, LC_VERSION_MIN_MACOSX, LC_VERSION_MIN_TVOS, LC_VERSION_MIN_WATCHOS => {
                if (cmdsize >= 16) {
                    out.version_min = .{
                        .cmd = cmd,
                        .version = try readU32(raw, off + 8),
                        .sdk = try readU32(raw, off + 12),
                    };
                }
            },
            LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64 => {
                if (cmdsize >= 20) {
                    out.encryption = .{
                        .cmd = cmd,
                        .cryptoff = try readU32(raw, off + 8),
                        .cryptsize = try readU32(raw, off + 12),
                        .cryptid = try readU32(raw, off + 16),
                    };
                }
            },
            LC_UUID => {
                if (cmdsize >= 24) {
                    var u: [16]u8 = undefined;
                    @memcpy(&u, raw[off + 8 .. off + 24]);
                    out.uuid = u;
                }
            },
            LC_MAIN => {
                if (cmdsize >= 24) {
                    const entryoff = std.mem.readInt(u64, raw[off + 8 ..][0..8], .little);
                    out.stack_size = std.mem.readInt(u64, raw[off + 16 ..][0..8], .little);
                    _ = entryoff;
                }
            },
            0x22, 0x80000022 => out.has_dyld_info = true,
            0x34, 0x80000034 => out.has_chained_fixups = true,
            0x80000033 => out.has_exports_trie = true,
            LC_CODE_SIGNATURE => out.has_code_signature = true,
            else => {},
        }
        off += cmdsize;
    }
    return out;
}

/// LC_MAIN entry offset (file offset of the true entry point).
pub fn mainEntryOffset(raw: []const u8, header: types.MachHeader64) ?u64 {
    var off: usize = @sizeOf(types.MachHeader64);
    var i: u32 = 0;
    while (i < header.ncmds) : (i += 1) {
        if (off + 8 > raw.len) return null;
        const cmd = readU32(raw, off) catch return null;
        const cmdsize = readU32(raw, off + 4) catch return null;
        if (cmdsize < 8 or off + cmdsize > raw.len) return null;
        if (cmd == LC_MAIN and cmdsize >= 24) {
            return std.mem.readInt(u64, raw[off + 8 ..][0..8], .little);
        }
        off += cmdsize;
    }
    return null;
}
