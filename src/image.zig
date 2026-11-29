//! Image layout and relocation.
//!
//! An iOS executable maps `__TEXT` at 0x100000000. wasm32 addresses at most
//! 4 GiB, so the image must be rebased to a low address and every absolute
//! pointer rewritten. `adrp`/`adr`/`add` need no patching: they are PC-relative,
//! so a uniform slide keeps them correct as long as the code is translated with
//! its new address.
//!
//! Two pointer-fixup schemes are supported, because the linker here emits
//! whichever it prefers per artifact:
//!   - `LC_DYLD_CHAINED_FIXUPS` (modern, PTR_64 / PTR_64_OFFSET)
//!   - `LC_DYLD_INFO` rebase opcodes (classic)
const std = @import("std");
const parser = @import("macho/parser.zig");
const types = @import("macho/types.zig");

pub const new_base: u64 = 0x1000; // leaves a null guard page
pub const stack_bytes: u64 = 64 * 1024;
/// x0..x30 plus sp: 32 slots of 8 bytes. Lives between the image and the stack
/// so translated functions can share a register file across calls.
pub const regfile_bytes: u64 = 32 * 8;

pub const BindSlot = struct { addr: u64, ordinal: u32 };

pub const Seg = struct {
    name: []const u8,
    orig_addr: u64,
    new_addr: u64,
    vmsize: u64,
    filesize: u64,
    fileoff: u64,
    bss_only: bool,
};

pub const Layout = struct {
    alloc: std.mem.Allocator,
    mem: []u8, // indexed by new virtual address
    orig_base: u64,
    stack_top: u64,
    regfile_base: u64,
    segments: []Seg,
    chained_fixups: usize,
    classic_rebases: usize,
    bounds_zeroed: usize,
    /// Bound pointers seen while walking fixups: where they live and which
    /// import ordinal they carry. Binds.zig turns these into symbol names.
    bind_slots: []BindSlot,
    /// Pointers rewritten by fixups that landed inside __TEXT. Many are function
    /// addresses stored in tables; the program builder keeps those that match a
    /// symbol. Strings also live in __TEXT, hence the filtering.
    text_roots: []u64,
    ptr_format: u16,
    addr_overflow: bool,

    pub fn deinit(self: *Layout) void {
        self.alloc.free(self.mem);
        self.alloc.free(self.segments);
    }

    pub fn pages(self: *const Layout) u32 {
        const p = (self.mem.len + 0xFFFF) / 0x10000;
        if (p == 0) return 1;
        return @intCast(p);
    }

    pub fn fixups(self: *const Layout) usize {
        return self.chained_fixups + self.classic_rebases;
    }
};

fn readU32(d: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, d[o..][0..4], .little);
}
fn readU16(d: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, d[o..][0..2], .little);
}
fn readU64(d: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, d[o..][0..8], .little);
}

pub const LoadError = error{
    NoSegments,
    ImageTooLarge,
    FixupOutOfBounds,
    UnsupportedPointerFormat,
    BoundPointerUnsupported,
    MultiStartUnsupported,
    AddressOverflow,
};

const DYLD_CHAINED_PTR_64: u16 = 2;
const DYLD_CHAINED_PTR_64_OFFSET: u16 = 3;

pub fn load(alloc: std.mem.Allocator, parsed: *const parser.ParsedMachO, relocate: bool) !Layout {
    // 1. original base = lowest vmaddr of a mapped segment
    var orig_base: u64 = std.math.maxInt(u64);
    var end: u64 = 0;
    for (parsed.segments) |seg| {
        const s = seg.cmd;
        if (s.vmsize == 0) continue;
        if (s.initprot == types.VM_PROT_NONE) continue; // __PAGEZERO guard
        if (s.vmaddr < orig_base) orig_base = s.vmaddr;
        if (s.vmaddr + s.vmsize > end) end = s.vmaddr + s.vmsize;
    }
    if (orig_base == std.math.maxInt(u64) or end <= orig_base) return LoadError.NoSegments;

    if (end - orig_base > 256 * 1024 * 1024) return LoadError.ImageTooLarge;
    const span: usize = @intCast(end - orig_base);
    const regfile_base = std.mem.alignForward(u64, new_base + span, 16);
    const stack_top = std.mem.alignForward(u64, regfile_base + regfile_bytes, 16) + stack_bytes;
    const mem_len: usize = @intCast(stack_top);

    const mem = try alloc.alloc(u8, mem_len);
    errdefer alloc.free(mem);
    @memset(mem, 0);

    var segs = try alloc.alloc(Seg, parsed.segments.len);
    errdefer alloc.free(segs);
    var nseg: usize = 0;
    var overflow = false;

    // 2. copy file-backed segments to their slid address.
    //    BSS-only segments (filesize == 0, vmsize > 0) still occupy address
    //    space; they are already zero because the buffer starts zeroed.
    for (parsed.segments) |seg| {
        const s = seg.cmd;
        if (s.vmsize == 0) continue;
        if (s.initprot == types.VM_PROT_NONE) continue;
        const new_addr = new_base + (s.vmaddr - orig_base);
        const dst: usize = @intCast(new_addr);
        if (dst + @as(usize, @intCast(s.vmsize)) > mem.len) overflow = true;

        if (s.filesize > 0) {
            const flen: usize = @intCast(s.filesize);
            const src: usize = @intCast(s.fileoff);
            if (src + flen > parsed.raw.len) return LoadError.FixupOutOfBounds;
            if (dst + flen > mem.len) {
                overflow = true;
            } else {
                @memcpy(mem[dst .. dst + flen], parsed.raw[src .. src + flen]);
            }
        }
        segs[nseg] = .{
            .name = seg.name,
            .orig_addr = s.vmaddr,
            .new_addr = new_addr,
            .vmsize = s.vmsize,
            .filesize = s.filesize,
            .fileoff = s.fileoff,
            .bss_only = s.filesize == 0,
        };
        nseg += 1;
    }

    var chained: usize = 0;
    var classic: usize = 0;
    var bounds: usize = 0;
    var slots: std.ArrayList(BindSlot) = .empty;
    defer slots.deinit(alloc);
    var roots: std.ArrayList(u64) = .empty;
    defer roots.deinit(alloc);

    var text_lo: u64 = 0;
    var text_hi: u64 = 0;
    for (segs[0..nseg]) |sg| {
        if (std.mem.eql(u8, sg.name, "__TEXT")) {
            text_lo = sg.new_addr;
            text_hi = sg.new_addr + sg.vmsize;
        }
    }
    var fmt: u16 = 0;

    // 3a. chained fixups
    if (relocate and parsed.chained_fixups != null) {
        const cf = parsed.chained_fixups.?;
        const blob_off: usize = @intCast(cf.dataoff);
        const blob_len: usize = @intCast(cf.datasize);
        if (blob_off + blob_len > parsed.raw.len) return LoadError.FixupOutOfBounds;
        const blob = parsed.raw[blob_off .. blob_off + blob_len];

        const starts_off: usize = @intCast(readU32(blob, 4));
        const seg_count = readU32(blob, @intCast(starts_off));
        const so = @as(usize, @intCast(starts_off)) + 4;

        var i: u32 = 0;
        while (i < seg_count) : (i += 1) {
            const info_rel = readU32(blob, so + i * 4);
            if (info_rel == 0) continue;
            const info = @as(usize, @intCast(starts_off)) + @as(usize, info_rel);
            const page_size: u64 = readU16(blob, info + 4);
            const pointer_format = readU16(blob, info + 6);
            const segment_offset = readU64(blob, info + 8);
            const page_count = readU16(blob, info + 20);
            fmt = pointer_format;

            if (pointer_format != DYLD_CHAINED_PTR_64 and pointer_format != DYLD_CHAINED_PTR_64_OFFSET) {
                return LoadError.UnsupportedPointerFormat;
            }
            if (page_size == 0) continue;

            var p: u16 = 0;
            while (p < page_count) : (p += 1) {
                const start = readU16(blob, info + 22 + p * 2);
                if (start == 0xFFFF) continue;
                if ((start & 0x8000) != 0) return LoadError.MultiStartUnsupported;

                var off_in_image: u64 = segment_offset + @as(u64, p) * page_size + start;
                while (true) {
                    const a: usize = @intCast(new_base + off_in_image);
                    if (a + 8 > mem.len) return LoadError.FixupOutOfBounds;

                    const raw = readU64(mem, a);
                    const next: u64 = (raw >> 51) & 0xFFF;
                    const bind: u1 = @intCast((raw >> 63) & 1);
                    if (bind == 1) {
                        // Imported symbol (bind). Not resolvable yet: zero it so any
                        // use faults loudly instead of reading a plausible garbage
                        // pointer. Counted, never hidden.
                        std.mem.writeInt(u64, mem[a..][0..8], 0, .little);
                        slots.append(alloc, .{ .addr = @intCast(new_base + off_in_image), .ordinal = @intCast(raw & 0xFFFFFF) }) catch {};
                        bounds += 1;
                        if (next == 0) break;
                        off_in_image += next * 4;
                        continue;
                    }

                    const target: u64 = raw & 0xFFFF_FFFFF; // bits 0..35
                    const high8: u64 = (raw >> 36) & 0xFF;
                    const slid = if (high8 != 0)
                        (high8 << 56) | target
                    else if (pointer_format == DYLD_CHAINED_PTR_64_OFFSET)
                        new_base + target
                    else
                        new_base + (target -% orig_base);

                    std.mem.writeInt(u64, mem[a..][0..8], slid, .little);
                    if (slid >= text_lo and slid < text_hi and text_hi > text_lo) {
                        roots.append(alloc, slid - new_base + orig_base) catch {};
                    }
                    chained += 1;
                    if (next == 0) break;
                    off_in_image += next * 4;
                }
            }
        }
    }

    // 3b. classic rebase opcodes (LC_DYLD_INFO)
    if (relocate and parsed.dyld_info != null) {
        const di = parsed.dyld_info.?;
        if (di.rebase_size > 0) {
            const bo: usize = @intCast(di.rebase_off);
            const bl: usize = @intCast(di.rebase_size);
            if (bo + bl > parsed.raw.len) return LoadError.FixupOutOfBounds;
            classic = try applyClassicRebase(
                mem,
                parsed.raw[bo .. bo + bl],
                parsed.segments,
                new_base,
                orig_base,
            );
        }
    }

    return .{
        .alloc = alloc,
        .mem = mem,
        .orig_base = orig_base,
        .stack_top = stack_top,
        .regfile_base = regfile_base,
        .segments = segs[0..nseg],
        .chained_fixups = chained,
        .classic_rebases = classic,
        .bounds_zeroed = bounds,
        .bind_slots = slots.toOwnedSlice(alloc) catch &.{},
        .text_roots = roots.toOwnedSlice(alloc) catch &.{},
        .ptr_format = fmt,
        .addr_overflow = overflow,
    };
}

/// dyld rebase opcode interpreter (dyld3 `RebaseOpcodes`).
fn applyClassicRebase(
    mem: []u8,
    ops: []const u8,
    segments: []const parser.ParsedSegment,
    slide_to: u64,
    slide_from: u64,
) !usize {
    const OP_MASK: u8 = 0xF0;
    const IMM: u8 = 0x0F;
    const OP_DONE: u8 = 0x00;
    const OP_SET_TYPE_IMM: u8 = 0x10;
    const OP_SET_SEGMENT_AND_OFFSET_ULEB: u8 = 0x20;
    const OP_ADD_ADDR_ULEB: u8 = 0x30;
    const OP_ADD_ADDR_IMM_SCALED: u8 = 0x40;
    const OP_DO_REBASE_IMM_TIMES: u8 = 0x50;
    const OP_DO_REBASE_ULEB_TIMES: u8 = 0x60;
    const OP_DO_REBASE_ADD_ADDR_ULEB: u8 = 0x70;
    const OP_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB: u8 = 0x80;

    const Reader = struct {
        b: []const u8,
        i: usize = 0,
        fn byte(self: *@This()) !u8 {
            if (self.i >= self.b.len) return LoadError.FixupOutOfBounds;
            const c = self.b[self.i];
            self.i += 1;
            return c;
        }
        fn uleb(self: *@This()) !u64 {
            var v: u64 = 0;
            var shift: u6 = 0;
            while (true) {
                const c = try self.byte();
                v |= @as(u64, c & 0x7F) << shift;
                if ((c & 0x80) == 0) break;
                if (shift >= 57) return LoadError.FixupOutOfBounds;
                shift += 7;
            }
            return v;
        }
        fn sleb(self: *@This()) !i64 {
            var v: i64 = 0;
            var shift: u6 = 0;
            var c: u8 = 0;
            while (true) {
                c = try self.byte();
                v |= @as(i64, @intCast(c & 0x7F)) << shift;
                shift += 7;
                if ((c & 0x80) == 0) break;
                if (shift >= 57) return LoadError.FixupOutOfBounds;
            }
            if (shift < 64 and (c & 0x40) != 0) v |= @as(i64, -1) << shift;
            return v;
        }
    };

    var r = Reader{ .b = ops };
    var seg_index: usize = 0;
    var seg_offset: u64 = 0;
    var count: usize = 0;

    const rebaseAt = struct {
        fn f(mm: []u8, segs: []const parser.ParsedSegment, si: usize, off: u64, from: u64, to: u64) !void {
            if (si >= segs.len) return LoadError.FixupOutOfBounds;
            const seg = segs[si].cmd;
            if (off + 8 > seg.vmsize) return LoadError.FixupOutOfBounds;
            const orig_addr = seg.vmaddr + off;
            const new_addr = to + (orig_addr - from);
            const a: usize = @intCast(new_addr);
            if (a + 8 > mm.len) return LoadError.FixupOutOfBounds;
            const v = readU64(mm, a);
            std.mem.writeInt(u64, mm[a..][0..8], v +% (to -% from), .little);
        }
    }.f;

    while (true) {
        const op = try r.byte();
        switch (op & OP_MASK) {
            OP_DONE => break,
            OP_SET_TYPE_IMM => {},
            OP_SET_SEGMENT_AND_OFFSET_ULEB => {
                seg_index = op & IMM;
                seg_offset = try r.uleb();
            },
            OP_ADD_ADDR_ULEB => seg_offset +%= try r.uleb(),
            OP_ADD_ADDR_IMM_SCALED => seg_offset +%= @as(u64, op & IMM) * 8,
            OP_DO_REBASE_IMM_TIMES => {
                var k: u8 = 0;
                const n = op & IMM;
                while (k < n) : (k += 1) {
                    try rebaseAt(mem, segments, seg_index, seg_offset, slide_from, slide_to);
                    count += 1;
                    seg_offset += 8;
                }
            },
            OP_DO_REBASE_ULEB_TIMES => {
                var n = try r.uleb();
                while (n > 0) : (n -= 1) {
                    try rebaseAt(mem, segments, seg_index, seg_offset, slide_from, slide_to);
                    count += 1;
                    seg_offset += 8;
                }
            },
            OP_DO_REBASE_ADD_ADDR_ULEB => {
                try rebaseAt(mem, segments, seg_index, seg_offset, slide_from, slide_to);
                count += 1;
                seg_offset +%= try r.uleb() + 8;
            },
            OP_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB => {
                var n = try r.uleb();
                const skip = try r.uleb();
                while (n > 0) : (n -= 1) {
                    try rebaseAt(mem, segments, seg_index, seg_offset, slide_from, slide_to);
                    count += 1;
                    seg_offset +%= skip + 8;
                }
            },
            else => {
                _ = try r.sleb();
            },
        }
    }
    return count;
}
