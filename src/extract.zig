//! Locate a function inside a Mach-O and hand its bytes to the decoder.
const std = @import("std");
const parser = @import("macho/parser.zig");
const types = @import("macho/types.zig");

pub const Error = error{
    SymbolNotFound,
    SymbolNotInSection,
    OutOfBounds,
};

pub const Location = struct {
    name: []const u8,
    vaddr: u64,
    section: []const u8,
    code: []const u8,
};

fn zstr(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

fn readNlist(raw: []const u8, off: usize) types.Nlist64 {
    return .{
        .n_strx = std.mem.readInt(u32, raw[off..][0..4], .little),
        .n_type = raw[off + 4],
        .n_sect = raw[off + 5],
        .n_desc = std.mem.readInt(u16, raw[off + 6..][0..2], .little),
        .n_value = std.mem.readInt(u64, raw[off + 8..][0..8], .little),
    };
}

/// Locate the section containing `addr` and return its bytes from that point.
pub fn findAddress(alloc: std.mem.Allocator, parsed: *const parser.ParsedMachO, addr: u64) !Location {
    for (parsed.segments) |seg| {
        for (seg.sections) |sec| {
            if (addr < sec.addr) continue;
            if (addr >= sec.addr + sec.size) continue;
            const delta = addr - sec.addr;
            const file_off = @as(usize, sec.offset) + @as(usize, @intCast(delta));
            const total: usize = @intCast(sec.size - delta);
            if (file_off + total > parsed.raw.len) return Error.OutOfBounds;
            const label = try std.fmt.allocPrint(alloc, "{s}.{s}", .{
                zstr(&sec.segname), zstr(&sec.sectname),
            });
            return .{ .name = "", .vaddr = addr, .section = label, .code = parsed.raw[file_off .. file_off + total] };
        }
    }
    return Error.SymbolNotInSection;
}

pub fn findFunction(alloc: std.mem.Allocator, parsed: *const parser.ParsedMachO, name: []const u8) !Location {
    const st = parsed.symtab orelse return Error.SymbolNotFound;
    const raw = parsed.raw;
    const strtab_end = @as(usize, st.stroff) + @as(usize, st.strsize);
    if (strtab_end > raw.len) return Error.OutOfBounds;
    const strtab = raw[st.stroff..strtab_end];

    var vaddr: ?u64 = null;
    var i: usize = 0;
    while (i < st.nsyms) : (i += 1) {
        const off = @as(usize, st.symoff) + i * 16;
        if (off + 16 > raw.len) break;
        const nl = readNlist(raw, off);
        if (nl.n_strx >= strtab.len) continue;
        const nm = zstr(strtab[nl.n_strx..]);
        const matches = std.mem.eql(u8, nm, name) or
            (name.len + 1 == nm.len and nm[0] == '_' and std.mem.eql(u8, nm[1..], name)) or
            (nm.len + 1 == name.len and name[0] == '_' and std.mem.eql(u8, name[1..], nm));
        if (!matches) continue;
        if (nl.n_value == 0) continue;
        vaddr = nl.n_value;
        break;
    }
    const addr = vaddr orelse return Error.SymbolNotFound;

    for (parsed.segments) |seg| {
        for (seg.sections) |sec| {
            if (addr < sec.addr) continue;
            if (addr >= sec.addr + sec.size) continue;
            const delta = addr - sec.addr;
            const file_off = @as(usize, sec.offset) + @as(usize, @intCast(delta));
            const total: usize = @intCast(sec.size - delta);
            if (file_off + total > raw.len) return Error.OutOfBounds;
            const label = try std.fmt.allocPrint(alloc, "{s}.{s}", .{
                zstr(&sec.segname), zstr(&sec.sectname),
            });
            return .{
                .name = name,
                .vaddr = addr,
                .section = label,
                .code = raw[file_off .. file_off + total],
            };
        }
    }
    return Error.SymbolNotInSection;
}
