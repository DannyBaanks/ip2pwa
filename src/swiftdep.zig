//! Clasificación de símbolos Swift externos.
//!
//! `_$s10Foundation3URLVMa` es, en orden: prefijo, módulo (`10Foundation`),
//! tipo (`3URL`), letra de kind (`V`) y sufijo del accessor (`Ma`). Saber eso
//! convierte "necesita un símbolo" en "necesita Foundation.URL".
const std = @import("std");

pub const Kind = enum {
    /// `...VMa`: accessor de metadata de un tipo.
    type_accessor,
    /// Otro símbolo de Swift (runtime, función de módulo, witness...).
    swift_other,
    /// Símbolo C (`_memcpy`, `_objc_msgSend`...).
    c_symbol,

    pub fn name(self: Kind) []const u8 {
        return @tagName(self);
    }
};

pub const Dep = struct {
    symbol: []const u8,
    module: []const u8 = "",
    type_name: []const u8 = "",
    kind: Kind,
};

fn readLen(s: []const u8, p: *usize) ?usize {
    var n: usize = 0;
    var digits: usize = 0;
    while (p.* < s.len and s[p.*] >= '0' and s[p.*] <= '9' and digits < 3) {
        n = n * 10 + (s[p.*] - '0');
        p.* += 1;
        digits += 1;
    }
    if (digits == 0 or n == 0) return null;
    return n;
}

pub fn classify(sym: []const u8) Dep {
    var dep = Dep{ .symbol = sym, .kind = .c_symbol };

    var p: usize = 0;
    if (p < sym.len and sym[p] == '_') p += 1;
    if (p + 2 > sym.len or sym[p] != '$' or (sym[p + 1] != 's' and sym[p + 1] != 'S')) return dep;
    p += 2;

    dep.kind = .swift_other;

    const mod_len = readLen(sym, &p) orelse return dep;
    if (p + mod_len > sym.len) return dep;
    dep.module = sym[p .. p + mod_len];
    p += mod_len;

    // Some symbols are not nominal types (runtime functions, protocol
    // witnesses). A following digit means another identifier we cannot name.
    const type_len = readLen(sym, &p) orelse return dep;
    if (p + type_len > sym.len) return dep;

    const rest = sym[p + type_len ..];
    // nominal type: <name><V|C|O>Ma
    if (rest.len >= 3) {
        const kc = rest[0];
        if ((kc == 'V' or kc == 'C' or kc == 'O') and std.mem.startsWith(u8, rest[1..], "Ma")) {
            dep.type_name = sym[p .. p + type_len];
            dep.kind = .type_accessor;
        }
    }
    return dep;
}

test "classify a type accessor" {
    const d = classify("_$s10Foundation3URLVMa");
    try std.testing.expectEqual(Kind.type_accessor, d.kind);
    try std.testing.expectEqualStrings("Foundation", d.module);
    try std.testing.expectEqualStrings("URL", d.type_name);
}

test "classify a plain C symbol" {
    const d = classify("_memcpy");
    try std.testing.expectEqual(Kind.c_symbol, d.kind);
    try std.testing.expectEqualStrings("", d.module);
}

test "classify a Swift runtime symbol" {
    const d = classify("_swift_retain");
    try std.testing.expectEqual(Kind.c_symbol, d.kind);
    const e = classify("_$s13ISyWebKitCore12PageMetadataV7videoIDSSSgvM");
    try std.testing.expectEqual(Kind.swift_other, e.kind);
    try std.testing.expectEqualStrings("ISyWebKitCore", e.module);
}
