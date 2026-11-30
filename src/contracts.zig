//! Contratos de invocación declarados.
//!
//! Un nombre manglado NO es un contrato ABI. Sólo las entradas listadas aquí
//! pueden invocarse desde la PWA, y cada una lleva su evidencia al lado.
//! Añadir una entrada es afirmar que la firma se conoce y que existe una
//! referencia con la que contrastar.
const std = @import("std");

pub const abi_version: u32 = 1;

pub const Status = enum { supported, undetermined };

pub const Contract = struct {
    symbol: []const u8,
    params: []const []const u8,
    ret: []const u8,
    /// Cómo se obtuvo la firma y con qué se contrasta.
    evidence: []const u8,
};

pub const known = [_]Contract{
    .{
        .symbol = "ip2pwa_probe",
        .params = &.{ "i64", "i64", "i64" },
        .ret = "i64",
        .evidence = "swiftc -O of the same source on Linux; 6 vectors agree with interp and wasm",
    },
    .{
        .symbol = "ip2pwa_fold",
        .params = &.{ "i64", "i64" },
        .ret = "i64",
        .evidence = "swiftc -O of the same source on Linux; 4 vectors agree with interp and wasm",
    },
};

pub fn find(symbol_in: []const u8) ?Contract {
    // The symbol table carries the C name with a leading underscore
    // (`_ip2pwa_probe`); the contract is written without it.
    const symbol = if (symbol_in.len > 1 and symbol_in[0] == '_') symbol_in[1..] else symbol_in;
    for (known) |c| {
        if (std.mem.eql(u8, c.symbol, symbol)) return c;
    }
    return null;
}

test "only declared symbols are contracts" {
    try std.testing.expect(find("_ip2pwa_probe") != null);
    try std.testing.expect(find("ip2pwa_probe") != null);
    try std.testing.expect(find("ip2pwa_fold") != null);
    try std.testing.expect(find("_$s13ISyWebKitCore12PageMetadataV") == null);
}
